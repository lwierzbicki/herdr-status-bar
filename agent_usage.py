#!/usr/bin/env python3
"""herdr tab-bar widget: Claude Code / Codex / Grok / OpenCode Go / z.ai / Alibaba Token Plan usage.

Output: "claude 12%/30% │ codex 29%/24% │ grok -/50% │ go 40%/75% │ zai 12%/40% │ ali 5%/22%"
        (5-hour/weekly used %; grok credits are the weekly window only)
- claude:  per-session statusline captures (~/.claude/.agent-usage/<session>.json) written by
           statusline-wrapper.sh, merged per window across concurrent sessions (the capture
           whose numbers changed last wins)
- codex:   last rate_limits event in the newest ~/.codex/sessions/**/*.jsonl; only the
           file tail is read, so multi-hundred-MB session logs stay cheap
- grok:    CLI billing call. Token from ~/.grok/auth.json, else OpenCode's xai OAuth entry
- go:      OpenCode Go usage call with the opencode-go key; 5-hour/weekly
- zai:     z.ai Coding Plan quota call with the zai-coding-plan key; 5-hour/weekly
- alibaba: Alibaba Token Plan usage from the Bailian console gateway (international site).
           It needs a console login, which the model key cannot supply; `agent_usage.py
           alibaba-login` does the OAuth login natively (or `alibaba-import-bl` copies an
           existing Bailian CLI login). The console token is re-minted on expiry.
Quota calls are cached 5 minutes (percents only, 0600) and refresh in parallel; a failed
call is not retried for 5 minutes. Missing, unparsable, or raising segments are omitted
silently; '*' marks stale data (claude 6h, codex 24h, quota cache 6h); "ali !" means the
Alibaba login was rejected (run alibaba-login). A provider still running at the tick budget
(4.7 s, under herdr's 5 s kill) is shown from its cache so the others print on time.
Providers are toggled in ~/.config/herdr/agent-usage.toml (missing key = on).
Test overrides: CLAUDE_STATUS_DIR, CODEX_SESSIONS_DIR, NOW_EPOCH, AGENT_USAGE_CONFIG,
                AGENT_USAGE_BUDGET_SECS,
                GROK_AUTH_FILE, OPENCODE_AUTH_FILE, QUOTA_CACHE_FILE,
                GROK_FETCH_CMD, OPENCODE_GO_FETCH_CMD, ZAI_FETCH_CMD,
                ALIBABA_TOKEN_PLAN_FETCH_CMD, ALIBABA_SESSION_FILE,
                GROK_BILLING_URL, OPENCODE_GO_USAGE_URL, ZAI_QUOTA_URL,
                ALIBABA_OAUTH_URL, ALIBABA_AUTHORIZE_URL, ALIBABA_CONSOLE_URL, ALIBABA_MODELSTUDIO_URL
"""
from __future__ import annotations

import base64
import fcntl
import hashlib
import hmac
import http.client
import json
import os
import re
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
from datetime import datetime, timezone
from pathlib import Path

CLAUDE_STALE_SECS = 6 * 3600
CLAUDE_SAME_WINDOW_SECS = 3600  # resets_at values this close belong to the same limit window
CODEX_STALE_SECS = 24 * 3600
CODEX_SCAN_LIMIT = 5  # give up after this many newest session files without rate_limits
CODEX_TAIL_BLOCK = 256 * 1024
CODEX_TAIL_MAX = 8 * 1024 * 1024  # never read more than this from the end of one file
CODEX_LIMIT_IDS = (None, "codex")  # skip other limit families (e.g. "premium")
PROVIDERS = ("claude", "codex", "grok", "opencode_go", "zai", "alibaba")
QUOTA_FRESH_SECS = 5 * 60
QUOTA_RETRY_SECS = 5 * 60  # a failed call is not repeated sooner than this
QUOTA_STALE_SECS = 6 * 3600
QUOTA_TIMEOUT_SECS = 2
TICK_BUDGET_SECS = 4.7  # herdr kills a tick at 5 s; print what is ready before that
TICK_NET_MARGIN_SECS = 0.3  # network calls stop this long before the budget, so progress is saved
_START = time.monotonic()
_deadline: float | None = None  # monotonic end of network time; None outside a widget tick (login)
QUOTA_MAX_BYTES = 64 * 1024
ALIBABA_TIMEOUT_SECS = 4
_CACHE_LOCK = threading.Lock()
GROK_BILLING_URL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
OPENCODE_GO_USAGE_URL = "https://opencode.ai/zen/go/v1/usage"
ZAI_QUOTA_URL = "https://api.z.ai/api/monitor/usage/quota/limit"


class NoCredentials(Exception):
    """No login for this provider. Nothing was called, so there is nothing to back off from."""


class LoginNeeded(Exception):
    """The provider rejected the stored login; only the user signing in again fixes it."""


def remaining(cap: float) -> float:
    """A network timeout: `cap`, cut to what is left of the tick."""
    if _deadline is None:
        return cap
    return max(0.1, min(cap, _deadline - time.monotonic()))


def now() -> float:
    override = os.environ.get("NOW_EPOCH")
    return float(override) if override else time.time()


def number(value) -> float | None:
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def pct(value) -> str:
    return "-" if value is None else f"{round(min(100, max(0, value)))}%"


def used(window, key: str) -> float | None:
    """Used percent of one limit window; 0 once its resets_at has passed (captured pre-reset)."""
    if not isinstance(window, dict):
        return None
    value = number(window.get(key))
    resets_at = number(window.get("resets_at"))
    if value is not None and resets_at is not None and now() >= resets_at:
        return 0
    return value


def enabled() -> dict[str, bool]:
    """Missing file or key means on. Only an explicit false hides a provider."""
    flags = {name: True for name in PROVIDERS}
    path = Path(os.environ.get("AGENT_USAGE_CONFIG") or Path.home() / ".config/herdr/agent-usage.toml")
    try:
        lines = path.read_text().splitlines()
    except OSError:
        return flags
    for raw in lines:
        line = raw.split("#", 1)[0].strip()
        if "=" not in line:
            continue
        key, value = (part.strip() for part in line.split("=", 1))
        if key in flags and value in ("true", "false"):
            flags[key] = value == "true"
    return flags


def segment(label: str, short, long, stale: bool) -> str | None:
    """Numbers only. A 4-cell gauge made five providers longer than the tab row, and herdr cuts the end."""
    if short is None and long is None:
        return None
    return f"{label} {pct(short)}/{pct(long)}{'*' if stale else ''}"


# ---------- claude ----------

def latest_window(windows) -> dict | None:
    """Merge one window across sessions, from (window, capture mtime) pairs: the newest window
    wins; within one window (resets_at within CLAUDE_SAME_WINDOW_SECS) the capture written last
    wins. Not the highest: usage can drop inside a window (limits reset early, account switched),
    and a maximum would then stick until the window ends. The wrapper rewrites a capture only
    when its numbers change, so mtime is the age of the data, not of the last render."""
    seen = []
    for window, mtime in windows:
        if not isinstance(window, dict):
            continue
        value, resets_at = number(window.get("used_percentage")), number(window.get("resets_at"))
        if value is not None and resets_at is not None:
            seen.append((resets_at, mtime, value))
    if not seen:
        return None
    newest_reset = max(resets_at for resets_at, _, _ in seen)
    _, value, resets_at = max((mtime, value, resets_at) for resets_at, mtime, value in seen
                              if newest_reset - resets_at <= CLAUDE_SAME_WINDOW_SECS)
    return {"used_percentage": value, "resets_at": resets_at}


def claude_segment() -> str | None:
    """Every Claude session writes its own capture; an idle session's numbers lag, so merge them all."""
    root = Path(os.environ.get("CLAUDE_STATUS_DIR") or Path.home() / ".claude/.agent-usage")
    captures, newest = [], 0.0
    for path in root.glob("*.json"):
        try:
            data = json.loads(path.read_text())
            mtime = path.stat().st_mtime
        except (OSError, ValueError):
            continue
        limits = data.get("rate_limits") if isinstance(data, dict) else None
        if isinstance(limits, dict):
            captures.append((limits, mtime))
            newest = max(newest, mtime)
    if not captures:
        return None
    five_hour = used(latest_window((c.get("five_hour"), m) for c, m in captures), "used_percentage")
    seven_day = used(latest_window((c.get("seven_day"), m) for c, m in captures), "used_percentage")
    return segment("claude", five_hour, seven_day, now() - newest > CLAUDE_STALE_SECS)


# ---------- codex ----------

def find_rate_limits(node):
    """Depth-first search for a rate_limits object with a primary window."""
    if isinstance(node, dict):
        limits = node.get("rate_limits")
        if isinstance(limits, dict) and isinstance(limits.get("primary"), dict) \
                and limits.get("limit_id") in CODEX_LIMIT_IDS:
            return limits
        children = node.values()
    elif isinstance(node, list):
        children = node
    else:
        return None
    for child in children:
        found = find_rate_limits(child)
        if found is not None:
            return found
    return None


def reversed_lines(path: Path):
    """Yield complete lines from the end of the file, newest first, within CODEX_TAIL_MAX."""
    with path.open("rb") as stream:
        end = stream.seek(0, os.SEEK_END)
        pos, carry = end, b""
        while pos > 0 and end - pos < CODEX_TAIL_MAX:
            step = min(CODEX_TAIL_BLOCK, pos)
            pos -= step
            stream.seek(pos)
            lines = (stream.read(step) + carry).split(b"\n")
            carry = lines.pop(0) if pos > 0 else b""  # may be cut mid-line; finish it next round
            yield from reversed(lines)


def codex_limits(path: Path):
    for line in reversed_lines(path):
        if b'"rate_limits"' not in line:
            continue
        try:
            limits = find_rate_limits(json.loads(line))
        except (ValueError, RecursionError):
            continue
        if limits is not None:
            return limits
    return None


def codex_segment() -> str | None:
    root = Path(os.environ.get("CODEX_SESSIONS_DIR") or Path.home() / ".codex/sessions")
    try:
        files = sorted(((p.stat().st_mtime, p) for p in root.rglob("*.jsonl")), reverse=True)
    except OSError:
        return None
    for mtime, path in files[:CODEX_SCAN_LIMIT]:
        try:
            limits = codex_limits(path)
        except OSError:
            continue
        if limits is None:
            continue
        primary = used(limits.get("primary"), "used_percent")
        secondary = used(limits.get("secondary"), "used_percent")
        return segment("codex", primary, secondary, now() - mtime > CODEX_STALE_SECS)
    return None


# ---------- grok ----------

def fetch_cmd(name: str):
    override = os.environ.get(name)
    if not override:
        return None
    try:
        proc = subprocess.run(["bash", "-c", override], capture_output=True, text=True, timeout=remaining(2))
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def grok_percent(billing) -> float | None:
    if not isinstance(billing, dict):
        return None
    for scope in (billing.get("config"), billing):
        if not isinstance(scope, dict):
            continue
        used_pct = number(scope.get("creditUsagePercent"))
        if used_pct is not None:
            return used_pct
        demand = scope.get("onDemandUsed") if isinstance(scope.get("onDemandUsed"), dict) else {}
        cap = scope.get("onDemandCap") if isinstance(scope.get("onDemandCap"), dict) else {}
        used_val, cap_val = number(demand.get("val")), number(cap.get("val"))
        if used_val is not None and cap_val is not None and cap_val > 0:
            return used_val / cap_val * 100
    return None


def quota_cache_path() -> Path:
    return Path(os.environ.get("QUOTA_CACHE_FILE") or Path.home() / ".config/herdr/agent-usage/quota-cache.json")


def update_quota(name: str, **fields) -> None:
    """Merge fields into one provider's cache entry. Percents, reset times, and timestamps
    only; never the token or the raw response. A cache that cannot be written is not an error."""
    path = quota_cache_path()
    with _CACHE_LOCK:
        try:
            current = json.loads(path.read_text())
        except (OSError, ValueError):
            current = {}
        if not isinstance(current, dict):
            current = {}
        entry = current.get(name) if isinstance(current.get(name), dict) else {}
        current[name] = {**entry, **fields}
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_name(path.name + ".tmp")
            tmp.write_text(json.dumps(current))
            os.chmod(tmp, 0o600)
            tmp.replace(path)
        except OSError:
            pass


def read_quota(name: str) -> dict | None:
    path = quota_cache_path()
    with _CACHE_LOCK:
        try:
            data = json.loads(path.read_text())
        except (OSError, ValueError):
            return None
    entry = data.get(name) if isinstance(data, dict) else None
    return entry if isinstance(entry, dict) else None


def parse_time(value) -> float | None:
    epoch = number(value)
    if epoch is not None:
        return epoch
    if not isinstance(value, str) or not value:
        return None
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.timestamp()


def window_resets_at(window) -> float | None:
    if not isinstance(window, dict):
        return None
    for key in ("resetsAt", "resetAt", "resets_at", "reset_at", "nextReset", "next_reset"):
        parsed = parse_time(window.get(key))
        if parsed is not None:
            return parsed
    return None


def cached_segment(label: str, entry: dict | None) -> str | None:
    if entry is None:
        return None
    if entry.get("needs_login") is True:
        return f"{label} !"
    fetched = number(entry.get("fetched_at"))
    stale = fetched is None or now() - fetched > QUOTA_STALE_SECS
    short = used({"used_percentage": entry.get("short"), "resets_at": entry.get("short_resets_at")}, "used_percentage")
    long = used({"used_percentage": entry.get("long"), "resets_at": entry.get("long_resets_at")}, "used_percentage")
    return segment(label, short, long, stale)


def quota_fallback(name: str, label: str, fix=None) -> str | None:
    entry = read_quota(name)
    return cached_segment(label, fix(entry) if fix else entry)


def quota_segment(name: str, label: str, windows, fix=None) -> str | None:
    """One cached quota provider. `windows()` fetches and returns (short, long, short_resets_at,
    long_resets_at) in percent and epoch seconds, or None when the call or its payload failed.
    `fix` adapts a cache entry written by an older version."""
    entry = read_quota(name) or {}
    current = now()
    fetched, failed = number(entry.get("fetched_at")), number(entry.get("failed_at"))
    if (fetched is not None and current - fetched < QUOTA_FRESH_SECS) \
            or (failed is not None and abs(current - failed) < QUOTA_RETRY_SECS):
        return quota_fallback(name, label, fix)
    try:
        parsed = windows()
    except NoCredentials:
        return None if entry.get("needs_login") is True else quota_fallback(name, label, fix)
    except LoginNeeded:
        update_quota(name, failed_at=current, needs_login=True)
        return f"{label} !"
    except Exception:  # a payload shape nobody planned for must not take the other segments down
        parsed = None
    if parsed is None:
        update_quota(name, failed_at=current)
        return quota_fallback(name, label, fix)
    short, long, short_resets, long_resets = parsed
    update_quota(name, short=short, long=long, short_resets_at=short_resets, long_resets_at=long_resets,
                 fetched_at=current, failed_at=None, needs_login=False)
    shown_short = used({"used_percentage": short, "resets_at": short_resets}, "used_percentage")
    shown_long = used({"used_percentage": long, "resets_at": long_resets}, "used_percentage")
    return segment(label, shown_short, shown_long, False)


def http_get(url: str, headers: dict) -> dict | None:
    return http_request("GET", url, headers)


def http_request(method: str, url: str, headers: dict, body: str | None = None,
                 timeout: float | None = None, status: list | None = None) -> dict | None:
    """A JSON object from a 200 response, else None. Plain HTTP is allowed only on loopback (tests).
    `status` receives the HTTP status, so a caller can tell a rejection from an outage."""
    if timeout is None:
        timeout = remaining(QUOTA_TIMEOUT_SECS)
    parsed = urllib.parse.urlsplit(url)
    host = parsed.hostname
    if parsed.scheme == "https" and host:
        connection = http.client.HTTPSConnection(host, parsed.port or 443, timeout=timeout)
    elif parsed.scheme == "http" and host in ("127.0.0.1", "localhost"):
        connection = http.client.HTTPConnection(host, parsed.port or 80, timeout=timeout)
    else:
        return None
    path = parsed.path or "/"
    if parsed.query:
        path += "?" + parsed.query
    try:
        connection.request(method, path, body=body.encode() if body is not None else None, headers=headers)
        response = connection.getresponse()
        if status is not None:
            status.append(response.status)
        if response.status != 200:
            response.read(QUOTA_MAX_BYTES)
            return None
        raw = response.read(QUOTA_MAX_BYTES + 1)
        if len(raw) > QUOTA_MAX_BYTES:
            return None
        data = json.loads(raw)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError, http.client.HTTPException):
        return None
    finally:
        connection.close()


def token_expired(expires) -> bool:
    value = number(expires)
    if value is None:
        return False
    if value > 10**12:  # OpenCode stores xAI expiry in milliseconds
        value /= 1000
    return now() >= value


def grok_cli_token() -> str | None:
    path = Path(os.environ.get("GROK_AUTH_FILE") or Path.home() / ".grok/auth.json")
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    preferred = [data[key] for key in data if isinstance(key, str) and key.startswith("https://auth.x.ai::")]
    for entry in preferred or data.values():
        if not isinstance(entry, dict):
            continue
        token = entry.get("key")
        if isinstance(token, str) and token and not token_expired(entry.get("expires_at")):
            return token
    return None


def opencode_auth() -> dict | None:
    default = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "opencode/auth.json"
    path = Path(os.environ.get("OPENCODE_AUTH_FILE") or default)
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def opencode_xai_token() -> str | None:
    """xAI subscription used through OpenCode, not the Grok CLI login."""
    entry = (opencode_auth() or {}).get("xai")
    if not isinstance(entry, dict) or token_expired(entry.get("expires")):
        return None
    token = entry.get("access") or entry.get("key")
    return token if isinstance(token, str) and token else None


def grok_token() -> str | None:
    return grok_cli_token() or opencode_xai_token()


def grok_fetch():
    if os.environ.get("GROK_FETCH_CMD"):
        return fetch_cmd("GROK_FETCH_CMD")
    token = grok_token()
    if not token:
        raise NoCredentials
    return http_get(os.environ.get("GROK_BILLING_URL") or GROK_BILLING_URL, {
        "Authorization": f"Bearer {token}",
        "x-xai-token-auth": "xai-grok-cli",
        "Accept": "application/json",
    })


def grok_weekly(entry: dict | None) -> dict | None:
    if not isinstance(entry, dict) or entry.get("long") is not None or entry.get("short") is None:
        return entry
    moved = dict(entry)
    moved["long"] = moved["short"]
    moved["long_resets_at"] = moved.get("short_resets_at")
    moved["short"] = None
    moved["short_resets_at"] = None
    return moved


def grok_windows():
    percent = grok_percent(grok_fetch())
    return None if percent is None else (None, percent, None, None)


# ---------- opencode go ----------

PERCENT_KEYS = (
    "usagePercent", "usedPercent", "percentUsed", "percent",
    "usage_percent", "used_percent", "utilization", "utilizationPercent", "utilization_percent",
)
USED_KEYS = ("used", "usage", "consumed", "count", "usedTokens")
LIMIT_KEYS = ("limit", "total", "quota", "max", "cap", "tokenLimit")


def window_percent(window) -> float | None:
    if not isinstance(window, dict):
        return None
    for key in PERCENT_KEYS:
        value = number(window.get(key))
        if value is not None:
            return value
    used = next((number(window.get(key)) for key in USED_KEYS if number(window.get(key)) is not None), None)
    limit = next((number(window.get(key)) for key in LIMIT_KEYS if number(window.get(key)) is not None), None)
    if used is not None and limit is not None and limit > 0:
        return used / limit * 100
    return None


def opencode_go_token() -> str | None:
    entry = (opencode_auth() or {}).get("opencode-go")
    token = entry.get("key") if isinstance(entry, dict) else None
    return token if isinstance(token, str) and token else None


def opencode_go_fetch():
    if os.environ.get("OPENCODE_GO_FETCH_CMD"):
        return fetch_cmd("OPENCODE_GO_FETCH_CMD")
    token = opencode_go_token()
    if not token:
        raise NoCredentials
    return http_get(os.environ.get("OPENCODE_GO_USAGE_URL") or OPENCODE_GO_USAGE_URL, {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    })


def opencode_go_windows():
    payload = opencode_go_fetch()
    usage = payload.get("usage") if isinstance(payload, dict) else None
    rolling = usage.get("rolling") if isinstance(usage, dict) else None
    weekly = usage.get("weekly") if isinstance(usage, dict) else None
    short, long = window_percent(rolling), window_percent(weekly)
    if short is None and long is None:
        return None
    return short, long, window_resets_at(rolling), window_resets_at(weekly)


# ---------- z.ai ----------

def zai_token() -> str | None:
    entry = (opencode_auth() or {}).get("zai-coding-plan")
    token = entry.get("key") if isinstance(entry, dict) else None
    return token if isinstance(token, str) and token else None


def zai_percent(limit) -> float | None:
    usage = number(limit.get("usage"))
    current = number(limit.get("currentValue"))
    reported = number(limit.get("percentage"))
    if usage is not None and usage > 0 and current is not None:
        computed = current / usage * 100
        if computed > 0 and round(min(100, computed)) == 0:
            return reported if reported is not None and reported > 0 else 1
        return computed
    return reported


def zai_reset(limit) -> float | None:
    value = number(limit.get("nextResetTime"))
    if value is None:
        return None
    if value > 10**12:
        value /= 1000
    return value


def zai_windows(payload):
    if not isinstance(payload, dict) or payload.get("success") is not True:
        return None
    data = payload.get("data")
    limits = data.get("limits") if isinstance(data, dict) else None
    if not isinstance(limits, list):
        return None
    short = long = short_resets = long_resets = None
    for raw in limits:
        if not isinstance(raw, dict) or raw.get("type") not in ("CREDIT_LIMIT", "TOKENS_LIMIT"):
            continue
        slot = {(3, 5): "short", (6, 1): "long"}.get((raw.get("unit"), raw.get("number")))
        percent = zai_percent(raw)
        if slot == "short" and short is None and percent is not None:
            short, short_resets = percent, zai_reset(raw)
        elif slot == "long" and long is None and percent is not None:
            long, long_resets = percent, zai_reset(raw)
    if short is None and long is None:
        return None
    return short, long, short_resets, long_resets


def zai_fetch():
    if os.environ.get("ZAI_FETCH_CMD"):
        return fetch_cmd("ZAI_FETCH_CMD")
    token = zai_token()
    if not token:
        raise NoCredentials
    return http_get(os.environ.get("ZAI_QUOTA_URL") or ZAI_QUOTA_URL, {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    })


# ---------- alibaba token plan ----------

# Token Plan usage sits behind the Bailian console gateway. The chain mirrors the Bailian CLI
# (`bl`), international site only:
#   console token --Bearer--> gateway usage API
#   on NotLogined: OAuth refresh_token -> /v1/exchange (STS keys) -> ACS3-signed
#   GenerateCLIAccessToken -> new console token, then one retry.
# The OAuth client is the Bailian CLI's public PKCE client; there is no client secret.
ALIBABA_CLIENT_ID = "4102369295402391842"
ALIBABA_SCOPE = "openid /internal/bailian/cli"
ALIBABA_REGION = "ap-southeast-1"
ALIBABA_CONSOLE_ACTION = "IntlBroadScopeAspnGateway"
ALIBABA_USAGE_API = "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage"
ALIBABA_MINT_PATH = "/modelstudio/cli/generateAccessToken"
ALIBABA_CALLBACK_PATH = "/oauth/callback"
ALIBABA_MANUAL_REDIRECT = "http://127.0.0.1:12345" + ALIBABA_CALLBACK_PATH
ALIBABA_LOGIN_TIMEOUT_SECS = 300
ALIBABA_ENDPOINTS = {
    "AUTHORIZE_URL": "https://signin.alibabacloud.com/oauth2/v1/auth",
    "OAUTH_URL": "https://oauth.alibabacloud.com",
    "CONSOLE_URL": "https://bailian-singapore-cs.alibabacloud.com",
    "MODELSTUDIO_URL": "https://modelstudio.ap-southeast-1.aliyuncs.com",
}


def alibaba_timeout() -> float:
    """A console-token refresh is four sequential calls to Singapore, about 4 s measured. One cut
    off by the tick deadline has saved its progress and finishes on the next tick."""
    return remaining(ALIBABA_TIMEOUT_SECS)


def alibaba_endpoint(name: str) -> str:
    return (os.environ.get(f"ALIBABA_{name}") or ALIBABA_ENDPOINTS[name]).rstrip("/")


def alibaba_session_path() -> Path:
    return Path(os.environ.get("ALIBABA_SESSION_FILE") or Path.home() / ".config/herdr/agent-usage/alibaba-session.json")


def alibaba_load_session() -> dict | None:
    try:
        data = json.loads(alibaba_session_path().read_text())
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) and isinstance(data.get("refresh_token"), str) else None


def alibaba_save_session(session: dict) -> None:
    path = alibaba_session_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as handle:
        json.dump(session, handle)
    os.chmod(tmp, 0o600)
    tmp.replace(path)


def find_key(node, key: str):
    if isinstance(node, dict):
        if key in node:
            return node[key]
        node = list(node.values())
    if isinstance(node, list):
        for item in node:
            found = find_key(item, key)
            if found is not None:
                return found
    return None


def alibaba_console_call(token: str) -> dict | None:
    params = json.dumps({"Api": ALIBABA_USAGE_API, "V": "1.0", "Data": {"cornerstoneParam": {
        "protocol": "V2", "console": "ONE_CONSOLE", "productCode": "p_efm",
        "switchUserType": 3, "consoleSite": "BAILIAN_ALIYUN"}}})
    query = urllib.parse.urlencode({"action": ALIBABA_CONSOLE_ACTION, "product": "sfm_bailian", "api": ALIBABA_USAGE_API})
    return http_request("POST", f"{alibaba_endpoint('CONSOLE_URL')}/cli/api.json?{query}",
                        {"Authorization": f"Bearer {token}", "Accept": "*/*",
                         "Content-Type": "application/x-www-form-urlencoded"},
                        urllib.parse.urlencode({"params": params, "region": ALIBABA_REGION}),
                        alibaba_timeout())


def alibaba_usage_payload(response) -> tuple[dict | None, bool]:
    """(payload, needs_login). The gateway answers HTTP 200 with success=false on an expired login."""
    outer = response.get("data") if isinstance(response, dict) else None
    if not isinstance(outer, dict):
        return None, False
    inner = outer.get("DataV2", {}).get("data") if isinstance(outer.get("DataV2"), dict) else None
    for layer in (outer, inner):
        if isinstance(layer, dict) and layer.get("success") is False:
            code = str(layer.get("errorCode") or layer.get("code") or "")
            return None, code.endswith("NotLogined")
    payload = inner.get("data") if isinstance(inner, dict) else None  # data.DataV2.data.data
    return (payload, False) if isinstance(payload, dict) else (None, False)


def alibaba_oauth(path: str, form: dict | None = None, bearer: str | None = None,
                  status: list | None = None) -> dict | None:
    headers = {"Accept": "application/json"}
    body = None
    if form is not None:
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        body = urllib.parse.urlencode(form)
    if bearer:
        headers["Authorization"] = f"Bearer {bearer}"
        headers["Content-Type"] = "application/json"
    return http_request("POST", alibaba_endpoint("OAUTH_URL") + path, headers, body, alibaba_timeout(), status)


def alibaba_tokens(data, session: dict) -> dict | None:
    """Merge an OAuth token response into the session; a response without a new refresh token keeps the old one."""
    if not isinstance(data, dict):
        return None
    access, expires_in = data.get("access_token"), number(data.get("expires_in"))
    refresh = data.get("refresh_token") if isinstance(data.get("refresh_token"), str) else session.get("refresh_token")
    if not isinstance(access, str) or not access or not expires_in or expires_in <= 0 or not refresh:
        return None
    return {**session, "access_token": access, "refresh_token": refresh, "access_expires_at": now() + expires_in}


def acs3_headers(url: str, action: str, version: str, key_id: str, secret: str, token: str, body: str = "") -> dict:
    """Alibaba Cloud ACS3-HMAC-SHA256 request signature (POST, no query string)."""
    parsed = urllib.parse.urlsplit(url)
    hashed = hashlib.sha256(body.encode()).hexdigest()
    headers = {
        "host": parsed.netloc,
        "x-acs-action": action,
        "x-acs-version": version,
        "x-acs-date": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "x-acs-signature-nonce": uuid.uuid4().hex,
        "x-acs-content-sha256": hashed,
        "content-type": "application/json",
        "x-acs-security-token": token,
    }
    signed = sorted(headers)
    canonical = "\n".join(["POST", parsed.path, "", "".join(f"{k}:{headers[k]}\n" for k in signed), ";".join(signed), hashed])
    to_sign = "ACS3-HMAC-SHA256\n" + hashlib.sha256(canonical.encode()).hexdigest()
    signature = hmac.new(secret.encode(), to_sign.encode(), hashlib.sha256).hexdigest()
    headers["authorization"] = f"ACS3-HMAC-SHA256 Credential={key_id},SignedHeaders={';'.join(signed)},Signature={signature}"
    return headers


def alibaba_mint_console(access: str) -> str | None:
    """Access token -> STS keys -> a fresh console token."""
    sts = alibaba_oauth("/v1/exchange", bearer=access)
    if not isinstance(sts, dict):
        return None
    creds = [sts.get(k) or sts.get(k[0].lower() + k[1:]) for k in ("AccessKeyId", "AccessKeySecret", "SecurityToken")]
    if not all(isinstance(v, str) and v for v in creds):
        return None
    url = alibaba_endpoint("MODELSTUDIO_URL") + ALIBABA_MINT_PATH
    headers = acs3_headers(url, "GenerateCLIAccessToken", "2026-02-10", *creds)
    token = find_key(http_request("POST", url, headers, None, alibaba_timeout()), "cliAccessToken")
    return token.strip() if isinstance(token, str) and token.strip() else None


def alibaba_refresh(rejected: str | None) -> dict | None:
    """Re-mint the console token under a lock, so concurrent renders do not spend the refresh token twice.
    Raises LoginNeeded when the OAuth server rejects the refresh token (HTTP 400/401)."""
    lock_path = alibaba_session_path().with_name(alibaba_session_path().name + ".lock")
    try:
        lock = open(lock_path, "a")
    except OSError:
        return None
    with lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        session = alibaba_load_session()
        if session is None:
            return None
        if session.get("console_token") and session.get("console_token") != rejected:
            return session  # another process already refreshed
        if not session.get("access_token") or (number(session.get("access_expires_at")) or 0) <= now() + 60:
            status: list = []
            refreshed = alibaba_tokens(alibaba_oauth("/v1/token", form={
                "grant_type": "refresh_token", "client_id": ALIBABA_CLIENT_ID,
                "refresh_token": session["refresh_token"]}, status=status), session)
            if refreshed is None:
                if status and status[0] in (400, 401):
                    raise LoginNeeded
                return None
            session = refreshed
            alibaba_save_session(session)  # a rotated refresh token must survive a failed mint
        console = alibaba_mint_console(session["access_token"])
        if console is None:
            return None
        session = {**session, "console_token": console}
        alibaba_save_session(session)
        return session


def alibaba_fetch():
    if os.environ.get("ALIBABA_TOKEN_PLAN_FETCH_CMD"):
        return fetch_cmd("ALIBABA_TOKEN_PLAN_FETCH_CMD")
    session = alibaba_load_session()
    if session is None:
        raise NoCredentials
    token = session.get("console_token") if isinstance(session.get("console_token"), str) else None
    if token:
        payload, needs_login = alibaba_usage_payload(alibaba_console_call(token))
        if payload is not None or not needs_login:
            return payload
    session = alibaba_refresh(token)
    if session is None or (_deadline is not None and _deadline - time.monotonic() < 0.3):
        return None  # the saved token is used next tick
    payload, _ = alibaba_usage_payload(alibaba_console_call(session["console_token"]))
    return payload


def b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def alibaba_callback_code(url: str, state: str) -> str | None:
    query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
    if query.get("state") != [state] or "error" in query:
        return None
    codes = query.get("code", [])
    return codes[0] if len(codes) == 1 and codes[0].strip() else None


def alibaba_login(args: list[str]) -> int:
    """OAuth PKCE login. Default: loopback callback on a random port. --manual: paste the callback URL
    (for a machine whose browser cannot reach this one). --no-open: print the URL, do not open a browser."""
    from http.server import BaseHTTPRequestHandler, HTTPServer
    manual, no_open = "--manual" in args, "--no-open" in args
    verifier, state = b64url(secrets.token_bytes(32)), b64url(secrets.token_bytes(32))
    challenge = b64url(hashlib.sha256(verifier.encode()).digest())
    received: dict[str, str] = {}
    server = None
    if manual:
        redirect = ALIBABA_MANUAL_REDIRECT
    else:
        class Callback(BaseHTTPRequestHandler):
            def do_GET(self):
                if urllib.parse.urlsplit(self.path).path != ALIBABA_CALLBACK_PATH:
                    self.send_response(404)
                    self.end_headers()
                    return
                received["url"] = "http://127.0.0.1" + self.path
                body = b"Authorization received. You can close this page and return to the terminal.\n"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                return
        server = HTTPServer(("127.0.0.1", 0), Callback)
        server.timeout = 0.5
        redirect = f"http://127.0.0.1:{server.server_address[1]}{ALIBABA_CALLBACK_PATH}"
    url = alibaba_endpoint("AUTHORIZE_URL") + "?" + urllib.parse.urlencode({
        "response_type": "code", "client_id": ALIBABA_CLIENT_ID, "scope": ALIBABA_SCOPE,
        "redirect_uri": redirect, "state": state, "code_challenge": challenge, "code_challenge_method": "S256"})
    print(f"Sign in to Alibaba Cloud (international) in a browser:\n{url}", file=sys.stderr, flush=True)
    if manual:
        print("The browser then fails to load a 127.0.0.1:12345 page; paste that page's full URL here:",
              file=sys.stderr, flush=True)
        received["url"] = sys.stdin.readline().strip()
    else:
        if not no_open:
            try:
                import webbrowser
                webbrowser.open(url)
            except Exception:
                pass
        deadline = time.time() + ALIBABA_LOGIN_TIMEOUT_SECS
        while "url" not in received and time.time() < deadline:
            server.handle_request()
        server.server_close()
    code = alibaba_callback_code(received.get("url", ""), state)
    if code is None:
        print("alibaba-login: no valid authorization (timed out, denied, or state mismatch)", file=sys.stderr)
        return 1
    session = alibaba_tokens(alibaba_oauth("/v1/token", form={
        "grant_type": "authorization_code", "client_id": ALIBABA_CLIENT_ID, "code": code,
        "redirect_uri": redirect, "code_verifier": verifier}), {"site": "international"})
    if session is None:
        print("alibaba-login: the OAuth token exchange failed", file=sys.stderr)
        return 1
    console = alibaba_mint_console(session["access_token"])
    if console is None:
        print("alibaba-login: signed in, but minting the console token failed", file=sys.stderr)
        return 1
    alibaba_save_session({**session, "console_token": console})
    update_quota("alibaba", failed_at=None, needs_login=False)  # fetch on the next tick
    print(f"alibaba-login: saved {alibaba_session_path()}", file=sys.stderr)
    return 0


def alibaba_import_bl() -> int:
    """Copy an existing Bailian CLI (`bl auth login`) session, so `bl` can be uninstalled without a new login."""
    base = Path.home() / ".bailian"
    try:
        profile = json.loads((base / "config.json").read_text())["aliyun_oauth"]
        ref = profile["session_ref"]
        if not re.fullmatch(r"[A-Za-z0-9_-]+", ref):
            raise ValueError("bad session_ref")
        stored = json.loads((base / "oauth" / f"{ref}.json").read_text())["session"]
    except (OSError, ValueError, KeyError, TypeError):
        print("alibaba-import-bl: no readable Bailian CLI login in ~/.bailian", file=sys.stderr)
        return 1
    if profile.get("console_site") != "international" or profile.get("client_id") != ALIBABA_CLIENT_ID:
        print("alibaba-import-bl: only an international-site login is supported", file=sys.stderr)
        return 1
    tokens = stored.get("consoleTokens") if isinstance(stored.get("consoleTokens"), dict) else {}
    console = next((v.get("token") for v in tokens.values() if isinstance(v, dict) and isinstance(v.get("token"), str)), None)
    expires = number(stored.get("accessTokenExpiresAt")) or 0
    if not isinstance(stored.get("refreshToken"), str):
        print("alibaba-import-bl: the Bailian CLI session has no refresh token", file=sys.stderr)
        return 1
    alibaba_save_session({
        "site": "international",
        "access_token": stored.get("accessToken"),
        "access_expires_at": expires / 1000 if expires > 10**12 else expires,
        "refresh_token": stored["refreshToken"],
        "console_token": console,
    })
    update_quota("alibaba", failed_at=None, needs_login=False)  # fetch on the next tick
    print(f"alibaba-import-bl: saved {alibaba_session_path()}", file=sys.stderr)
    return 0


def alibaba_percent(payload: dict, key: str) -> float | None:
    """The CLI reports per-window share as a ratio (0.12 = 12%), so scale to percent."""
    value = number(payload.get(f"{key}Percentage"))
    return None if value is None else value * 100


def alibaba_reset(payload: dict, key: str) -> float | None:
    value = number(payload.get(f"{key}ResetTime"))
    if value is None:
        return None
    return value / 1000 if value > 10**12 else value  # CLI reset times are epoch ms


def alibaba_windows(payload):
    if not isinstance(payload, dict):
        return None
    short = alibaba_percent(payload, "per5Hour")
    long = alibaba_percent(payload, "per1Week")
    long_key = "per1Week"
    if long is None:
        long, long_key = alibaba_percent(payload, "per1Month"), "per1Month"
    if short is None and long is None:
        return None
    return short, long, alibaba_reset(payload, "per5Hour"), alibaba_reset(payload, long_key)


QUOTA_PROVIDERS = (  # config key, label, windows(), fix for old cache entries
    ("grok", "grok", grok_windows, grok_weekly),
    ("opencode_go", "go", opencode_go_windows, None),
    ("zai", "zai", lambda: zai_windows(zai_fetch()), None),
    ("alibaba", "ali", lambda: alibaba_windows(alibaba_fetch()), None),
)
_PENDING = object()


def main() -> None:
    """Every segment runs in its own daemon thread. One that raises is omitted; one still
    running at the tick budget is abandoned and shown from its cache."""
    global _deadline
    budget = float(os.environ.get("AGENT_USAGE_BUDGET_SECS") or TICK_BUDGET_SECS)
    _deadline = _START + budget - TICK_NET_MARGIN_SECS
    flags = enabled()
    jobs = []  # (segment function, what to show if it is not done in time)
    if flags["claude"]:
        jobs.append((claude_segment, None))
    if flags["codex"]:
        jobs.append((codex_segment, None))
    for name, label, windows, fix in QUOTA_PROVIDERS:
        if flags[name]:
            jobs.append((lambda a=(name, label, windows, fix): quota_segment(*a),
                         lambda a=(name, label, fix): quota_fallback(*a)))
    results = [_PENDING] * len(jobs)

    def work(index: int, fn) -> None:
        try:
            results[index] = fn()
        except Exception:
            results[index] = None

    threads = [threading.Thread(target=work, args=(i, fn), daemon=True) for i, (fn, _) in enumerate(jobs)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(max(0.0, _START + budget - time.monotonic()))
    parts = []
    for (_, late), result in zip(jobs, list(results)):
        if result is _PENDING:
            try:
                result = late() if late else None
            except Exception:
                result = None
        parts.append(result)
    print(" │ ".join(text for text in parts if text), flush=True)
    if any(thread.is_alive() for thread in threads):
        os._exit(0)  # do not wait on, or get tripped up by, an abandoned call


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else None
    if command == "alibaba-login":
        sys.exit(alibaba_login(sys.argv[2:]))
    if command == "alibaba-import-bl":
        sys.exit(alibaba_import_bl())
    main()
