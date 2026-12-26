#!/bin/bash
# Fixture tests for agent_usage.py and install/uninstall — no real data, no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/agent_usage.py"
DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
failed=0
fail() { echo "FAIL: $1"; [ -n "${KEEP_GOING-}" ] || exit 1; failed=1; }  # KEEP_GOING=1 lists every failure
pass=0
ok() { pass=$((pass + 1)); }
mtime() { python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"; }

codex_line() {  # $1 primary %, $2 secondary %, $3 limit_id
  printf '{"timestamp":"2026-10-20T10:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"%s","primary":{"used_percent":%s,"window_minutes":300,"resets_at":9999999156},"secondary":{"used_percent":%s,"window_minutes":10080,"resets_at":9999999656},"plan_type":"plus"}}}\n' "${3:-codex}" "$1" "$2"
}
filler() {  # $1 = number of ~64 KiB lines without rate_limits
  python3 -c 'import sys
pad = "x" * 65536
for i in range(int(sys.argv[1])):
    print("{\"type\":\"response_item\",\"payload\":{\"output\":\"%s\"}}" % pad)' "$1"
}

capture() {  # $1 dir, $2 file, $3 rate_limits JSON
  mkdir -p "$DIR/$1"; printf '{"session_id":"%s","rate_limits":%s}\n' "$2" "$3" > "$DIR/$1/$2.json"
}
capture claude a '{"five_hour":{"used_percentage":12.4,"resets_at":9999999000},"seven_day":{"used_percentage":30.0,"resets_at":9999999100}}'
mkdir -p "$DIR/sessions/2026/10/20"
{ codex_line 10 5; codex_line 29 24; codex_line 99 99 premium; } > "$DIR/sessions/2026/10/20/rollout-a.jsonl"

T0=$(mtime "$DIR/claude/a.json")
T1=$((T0 + 90000))  # +25h: past both stale thresholds
run() { # auth, config, and quota cache point at the fixture dir so a real login cannot leak in
  env NOW_EPOCH="${NOW:-$T0}" CLAUDE_STATUS_DIR="${CSF:-$DIR/claude}" CODEX_SESSIONS_DIR="${CSD:-$DIR/sessions}" \
    AGENT_USAGE_CONFIG="${AUC:-$DIR/no-config.toml}" GROK_AUTH_FILE="${GAF:-$DIR/no-grok-auth.json}" \
    OPENCODE_AUTH_FILE="${OAF:-$DIR/no-oc-auth.json}" QUOTA_CACHE_FILE="${QCF:-$DIR/quota-cache.json}" \
    GROK_FETCH_CMD="${GFC-}" OPENCODE_GO_FETCH_CMD="${OFC-}" ZAI_FETCH_CMD="${ZFC-}" \
    ALIBABA_TOKEN_PLAN_FETCH_CMD="${AFC-}" ALIBABA_SESSION_FILE="${ASF:-$DIR/no-ali-session.json}" \
    ALIBABA_OAUTH_URL="${AOU-}" ALIBABA_AUTHORIZE_URL="${AAU-}" ALIBABA_CONSOLE_URL="${ACU-}" ALIBABA_MODELSTUDIO_URL="${AMU-}" \
    GROK_BILLING_URL="${GBU-}" OPENCODE_GO_USAGE_URL="${OGU-}" ZAI_QUOTA_URL="${ZQU-}" \
    "$SCRIPT" "$@"
}

# 1) both providers, numbers only, no timestamp; codex shows primary/secondary from the newest codex-limit line, ignores other limit_ids
out=$(run)
[ "$out" = "claude 12%/30% │ codex 29%/24%" ] || fail "default format: got '$out'"; ok

# 2) stale markers
out=$(NOW=$T1 run)
[ "$out" = "claude 12%/30%* │ codex 29%/24%*" ] || fail "stale: got '$out'"; ok

# 3) a provider without data is omitted; empty output when nothing is available
[ "$(CSF=$DIR/none run)" = "codex 29%/24%" ] || fail "claude missing"; ok
[ "$(CSD=$DIR/none run)" = "claude 12%/30%" ] || fail "codex missing"; ok
[ "$(CSF=$DIR/none CSD=$DIR/none run)" = "" ] || fail "no sources should print an empty line"; ok

# 3b) a missing 5-hour value stays '-', it is not filled from the weekly window
capture no5h a '{"seven_day":{"used_percentage":95,"resets_at":9999999999}}'
[ "$(CSF=$DIR/no5h CSD=$DIR/none run)" = "claude -/95%" ] || fail "missing 5h must stay blank"; ok

# 3c) a window whose resets_at has passed counts as 0% (data captured before the reset)
capture reset a '{"five_hour":{"used_percentage":80,"resets_at":1000},"seven_day":{"used_percentage":40,"resets_at":9999999999}}'
[ "$(CSF=$DIR/reset CSD=$DIR/none run)" = "claude 0%/40%" ] || fail "claude expired 5h window should read 0%"; ok

# 3d) concurrent sessions merge per window: the newest window wins, and inside one window the
# capture whose numbers changed last wins. An idle session and one from the previous 5h window
# must not hide the fresh session's numbers
capture merge fresh '{"five_hour":{"used_percentage":18,"resets_at":9999999000},"seven_day":{"used_percentage":6,"resets_at":9999999100}}'
capture merge idle '{"seven_day":{"used_percentage":3,"resets_at":9999999100}}'
capture merge old '{"five_hour":{"used_percentage":70,"resets_at":9999981000},"seven_day":{"used_percentage":2,"resets_at":9999999100}}'
touch -d '2 hours ago' "$DIR/merge/old.json"; touch -d '1 hour ago' "$DIR/merge/idle.json"
[ "$(CSF=$DIR/merge CSD=$DIR/none run)" = "claude 18%/6%" ] || fail "merge: got '$(CSF=$DIR/merge CSD=$DIR/none run)'"; ok
# resets_at jitter within one window still counts as the same window: the later capture wins,
# not the later resets_at
capture jitter a '{"five_hour":{"used_percentage":40,"resets_at":9999999000}}'
capture jitter b '{"five_hour":{"used_percentage":35,"resets_at":9999999030}}'
touch -d '1 hour ago' "$DIR/jitter/b.json"
[ "$(CSF=$DIR/jitter CSD=$DIR/none run)" = "claude 40%/-" ] || fail "jitter: got '$(CSF=$DIR/jitter CSD=$DIR/none run)'"; ok
# usage can drop inside one window (limits reset early, account switched): an older capture's
# higher number must not stick until the window ends
capture drop before '{"five_hour":{"used_percentage":30,"resets_at":9999999000},"seven_day":{"used_percentage":72,"resets_at":9999999100}}'
capture drop after '{"five_hour":{"used_percentage":30,"resets_at":9999999000},"seven_day":{"used_percentage":31,"resets_at":9999999100}}'
touch -d '1 hour ago' "$DIR/drop/before.json"
[ "$(CSF=$DIR/drop CSD=$DIR/none run)" = "claude 30%/31%" ] || fail "usage drop: got '$(CSF=$DIR/drop CSD=$DIR/none run)'"; ok
mkdir -p "$DIR/s6"
printf '%s\n' '{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":75.0,"window_minutes":300,"resets_at":1000},"secondary":{"used_percent":31.0,"window_minutes":10080,"resets_at":1001}}}}' > "$DIR/s6/r.jsonl"
[ "$(CSF=$DIR/none CSD=$DIR/s6 run)" = "codex 0%/0%" ] || fail "codex expired windows should read 0%"; ok

# 4) missing secondary renders as '-'
mkdir -p "$DIR/s2"
printf '%s\n' '{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":40.0},"secondary":null}}}' > "$DIR/s2/r.jsonl"
[ "$(CSF=$DIR/none CSD=$DIR/s2 run)" = "codex 40%/-" ] || fail "missing secondary"; ok

# 5) rate_limits several tail blocks back, plus a line straddling a block boundary
mkdir -p "$DIR/s3"
{ codex_line 55 44; filler 20; printf 'y%.0s' $(seq 1 1000); echo; } > "$DIR/s3/r.jsonl"
[ "$(CSF=$DIR/none CSD=$DIR/s3 run)" = "codex 55%/44%" ] || fail "rate_limits beyond first tail block"; ok

# 6) newest file has no rate_limits in range -> falls back to an older file
mkdir -p "$DIR/s4"
codex_line 7 3 > "$DIR/s4/old.jsonl"; touch -d '1 hour ago' "$DIR/s4/old.jsonl"
filler 2 > "$DIR/s4/new.jsonl"
[ "$(CSF=$DIR/none CSD=$DIR/s4 run)" = "codex 7%/3%" ] || fail "fallback to older session file"; ok

# 7) memory/time stay bounded on a huge session file (only the tail is read)
mkdir -p "$DIR/s5"
{ filler 3000; codex_line 29 24; } > "$DIR/s5/huge.jsonl"   # ~190 MiB
res=$(python3 - "$SCRIPT" "$DIR/s5" <<'PY'
import os, resource, subprocess, sys, time
env = dict(os.environ, CODEX_SESSIONS_DIR=sys.argv[2], CLAUDE_STATUS_DIR="/nonexistent",
              GROK_AUTH_FILE="/nonexistent", OPENCODE_AUTH_FILE="/nonexistent",
              AGENT_USAGE_CONFIG="/nonexistent", QUOTA_CACHE_FILE="/nonexistent",
              GROK_FETCH_CMD="", OPENCODE_GO_FETCH_CMD="", ZAI_FETCH_CMD="",
              ALIBABA_TOKEN_PLAN_FETCH_CMD="", ALIBABA_SESSION_FILE="/nonexistent",
              GROK_BILLING_URL="", OPENCODE_GO_USAGE_URL="", ZAI_QUOTA_URL="")
t = time.time()
out = subprocess.run([sys.argv[1]], env=env, capture_output=True, text=True).stdout
rss_mb = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // 1024
print(out.strip(), rss_mb < 100, time.time() - t < 1.0)
PY
)
[ "$res" = "codex 29%/24% True True" ] || fail "huge file: got '$res' (want output, rss<100MB, <1s)"; ok

# 8) installer: adds one tab-bar entry, preserves other entries, wraps statusline; idempotent
CFG="$DIR/herdr"; mkdir -p "$CFG"
cat > "$CFG/config.toml" <<'EOF'
onboarding = false

[ui]
status_indicators = "symbols"
tab_bar_right = [
  { type = "command", command = "echo hi", interval_seconds = 10, timeout_seconds = 2 },
]

[theme]
name = "catppuccin"
EOF
cp "$CFG/config.toml" "$DIR/config.orig"
printf '{\n  "model": "x",\n  "statusLine": {"type": "command", "command": "context-mode statusline"}\n}\n' > "$DIR/settings.json"
cp "$DIR/settings.json" "$DIR/settings.orig"
inst() { env HOME="$DIR/home" HERDR_CONFIG_DIR="$CFG" CLAUDE_SETTINGS="$DIR/settings.json" HERDR_BIN_PATH=false sh "$ROOT/$1" >/dev/null; }
mkdir -p "$DIR/home"
inst install.sh; inst install.sh
[ -x "$CFG/agent-usage/agent_usage.py" ] || fail "widget not installed"; ok
n=$(grep -c 'agent-usage/agent_usage.py' "$CFG/config.toml")
[ "$n" = "1" ] || fail "expected exactly one widget entry, got $n"; ok
grep -q 'command = "echo hi"' "$CFG/config.toml" || fail "foreign entry not preserved"; ok
python3 -c 'import sys, tomllib; d = tomllib.load(open(sys.argv[1], "rb")); assert len(d["ui"]["tab_bar_right"]) == 2, d' "$CFG/config.toml" || fail "config.toml invalid"; ok
cmd=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["statusLine"]["command"])' "$DIR/settings.json")
[ "$cmd" = "$CFG/agent-usage/statusline-wrapper.sh" ] || fail "statusline not wrapped: $cmd"; ok

# 9) wrapper captures stdin privately and still runs the original command
cat > "$CFG/agent-usage/statusline-original.sh" <<'EOF'
#!/bin/sh
cat >/dev/null; echo rendered
EOF
CAP="$DIR/home/.claude/.agent-usage"
out=$(echo '{"session_id":"s-1","rate_limits":{}}' | HOME="$DIR/home" "$CFG/agent-usage/statusline-wrapper.sh")
[ "$out" = "rendered" ] || fail "wrapper did not run original: '$out'"; ok
[ "$(stat -c %a "$CAP/s-1.json")" = "600" ] || fail "per-session capture file should be 0600"; ok
# each session keeps its own capture, so concurrent sessions do not overwrite each other
echo '{"session_id":"s-2","rate_limits":{}}' | HOME="$DIR/home" "$CFG/agent-usage/statusline-wrapper.sh" >/dev/null
[ -f "$CAP/s-1.json" ] && [ -f "$CAP/s-2.json" ] || fail "sessions should get separate captures"; ok
# a fresh session (/clear) renders before its first API response, without rate_limits: nothing is published
out=$(echo '{"session_id":"s-3"}' | HOME="$DIR/home" "$CFG/agent-usage/statusline-wrapper.sh")
[ "$out" = "rendered" ] || fail "wrapper did not run original without rate_limits: '$out'"; ok
[ ! -e "$CAP/s-3.json" ] || fail "capture without rate_limits should not be published"; ok
# captures untouched for over 7 days are pruned
touch -d '8 days ago' "$CAP/s-2.json"
echo '{"session_id":"s-1","rate_limits":{}}' | HOME="$DIR/home" "$CFG/agent-usage/statusline-wrapper.sh" >/dev/null
[ ! -e "$CAP/s-2.json" ] || fail "old capture not pruned"; ok
[ "$(ls -A "$CAP")" = "s-1.json" ] || fail "wrapper left extra files: $(ls -A "$CAP")"; ok

# 9a) Claude Code cancels a running statusline when a newer render starts. A render killed
# mid-flight still publishes its capture and leaves no temp file behind.
WRAP="$CFG/agent-usage/statusline-wrapper.sh"
printf '#!/bin/sh\ncat >/dev/null; sleep 1\n' > "$CFG/agent-usage/statusline-original.sh"
echo '{"session_id":"s-8","rate_limits":{}}' | HOME="$DIR/home" timeout -s KILL 0.3 "$WRAP" >/dev/null 2>&1 || true
[ -f "$CAP/s-8.json" ] || fail "killed render lost its capture"; ok
echo '{"session_id":"s-9"}' | HOME="$DIR/home" timeout -s KILL 0.3 "$WRAP" >/dev/null 2>&1 || true
[ -z "$(find "$CAP" -name '.tmp.*')" ] || fail "killed render left a temp file"; ok
# a temp file orphaned by a kill during the capture itself is pruned by a later render
rm -f "$CAP"/.tmp.*; : > "$CAP/.tmp.999"; touch -d '10 minutes ago' "$CAP/.tmp.999"
printf '#!/bin/sh\ncat >/dev/null; echo rendered\n' > "$CFG/agent-usage/statusline-original.sh"
echo '{"session_id":"s-1","rate_limits":{}}' | HOME="$DIR/home" "$WRAP" >/dev/null
[ ! -e "$CAP/.tmp.999" ] || fail "orphaned temp file not pruned"; ok
# the recursion guard renders nothing; it must not run a command that only exists on one machine
grep -q context-mode "$WRAP" && fail "wrapper hardcodes a personal statusline command"; ok
out=$(HERDR_STATUSLINE_WRAPPED=1 HOME="$DIR/home" "$WRAP" </dev/null 2>&1) || fail "re-entered wrapper failed"
[ -z "$out" ] || fail "re-entered wrapper printed: '$out'"; ok

# 9c) a capture's mtime is when its numbers last changed, which is what the widget merges on:
# an idle session that re-renders old numbers does not touch it; new numbers replace it
RL1='"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":9999999000},"seven_day":{"used_percentage":20,"resets_at":9999999100}}'
out=$(echo "{\"session_id\":\"s-7\",\"cost\":1,$RL1,\"version\":\"x\"}" | HOME="$DIR/home" "$WRAP" 2>&1)
[ "$out" = "rendered" ] || fail "a session's first render printed noise: '$out'"; ok
touch -d '1 hour ago' "$CAP/s-7.json"; before=$(mtime "$CAP/s-7.json")
out=$(echo "{\"session_id\":\"s-7\",\"cost\":2,$RL1,\"version\":\"x\"}" | HOME="$DIR/home" "$WRAP")
[ "$out" = "rendered" ] || fail "unchanged render did not run original: '$out'"; ok
[ "$(mtime "$CAP/s-7.json")" = "$before" ] || fail "re-render with unchanged rate_limits touched the capture"; ok
echo "{\"session_id\":\"s-7\",\"cost\":3,${RL1/:20,/:21,},\"version\":\"x\"}" | HOME="$DIR/home" "$WRAP" >/dev/null
grep -q '"used_percentage":21' "$CAP/s-7.json" || fail "changed rate_limits not published"; ok
[ "$(mtime "$CAP/s-7.json")" != "$before" ] || fail "changed rate_limits kept the old mtime"; ok
[ -z "$(find "$CAP" -name '.tmp.*')" ] || fail "unchanged render left a temp file"; ok

# 9b) a statusLine that already execs the wrapper must not be saved as original (fork bomb)
CFG2="$DIR/herdr2"; mkdir -p "$CFG2" "$DIR/home2"
cat > "$CFG2/config.toml" <<'EOF'
[ui]
status_indicators = "symbols"
EOF
LOOP='if [ -x "$HOME/.config/herdr/agent-usage/statusline-wrapper.sh" ]; then exec "$HOME/.config/herdr/agent-usage/statusline-wrapper.sh"; else exec context-mode statusline; fi'
python3 -c 'import json,sys; json.dump({"statusLine":{"type":"command","command":sys.argv[1]}}, open(sys.argv[2],"w"))' "$LOOP" "$DIR/settings-loop.json"
env HOME="$DIR/home2" HERDR_CONFIG_DIR="$CFG2" CLAUDE_SETTINGS="$DIR/settings-loop.json" HERDR_BIN_PATH=false sh "$ROOT/install.sh" >/dev/null
grep -q statusline-wrapper.sh "$CFG2/agent-usage/statusline-original.sh" && fail "original.sh still execs the wrapper"; ok
grep -q 'context-mode statusline' "$CFG2/agent-usage/statusline-original.sh" || fail "expected else-exec fallback as original"; ok
python3 -c 'import json,sys; c=json.load(open(sys.argv[1]))["command"]; assert "statusline-wrapper.sh" not in c, c' "$CFG2/agent-usage/statusline-original.json" || fail "original.json kept the recursive command"; ok
rc=0; timeout 2 env HOME="$DIR/home2" "$CFG2/agent-usage/statusline-wrapper.sh" </dev/null >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 124 ] || fail "wrapper timed out (fork bomb)"; ok

# 10) uninstall restores both files' content and removes the install dir, including the Alibaba login and quota cache
printf '{}' > "$CFG/agent-usage/quota-cache.json"
printf '{}' > "$CFG/agent-usage/alibaba-session.json"; : > "$CFG/agent-usage/alibaba-session.json.lock"
inst uninstall.sh
cmp -s "$CFG/config.toml" "$DIR/config.orig" || { diff "$DIR/config.orig" "$CFG/config.toml"; fail "config.toml not restored"; }; ok
python3 -c 'import json, sys; a, b = (json.load(open(p)) for p in sys.argv[1:]); assert a == b, (a, b)' "$DIR/settings.json" "$DIR/settings.orig" || fail "settings not restored"; ok
[ ! -e "$CFG/agent-usage" ] || fail "install dir left behind"; ok

# 11) install into a config with [ui] but no tab_bar_right, then uninstall leaves no empty array
cat > "$CFG/config.toml" <<'EOF'
[ui]
status_indicators = "symbols"

[theme]
name = "catppuccin"
EOF
cp "$CFG/config.toml" "$DIR/config.orig"
inst install.sh
python3 -c 'import sys, tomllib; d = tomllib.load(open(sys.argv[1], "rb")); assert len(d["ui"]["tab_bar_right"]) == 1 and d["theme"]["name"] == "catppuccin", d' "$CFG/config.toml" || fail "insert under [ui]"; ok
inst uninstall.sh
cmp -s "$CFG/config.toml" "$DIR/config.orig" || { diff "$DIR/config.orig" "$CFG/config.toml"; fail "empty array not removed on uninstall"; }; ok

# 12) a provider set false in the config is omitted even when it has data
printf 'claude = false\n' > "$DIR/providers.toml"
out=$(AUC="$DIR/providers.toml" run)
[ "$out" = "codex 29%/24%" ] || fail "disabled claude: got '$out'"; ok

# 13) grok credits are the weekly window only
printf '%s\n' '{"config":{"creditUsagePercent":50,"key":"super-secret-token"}}' > "$DIR/grok.json"
out=$(CSF=$DIR/none CSD=$DIR/none GFC="cat $DIR/grok.json" QCF="$DIR/quota-cache.json" run)
[ "$out" = "grok -/50%" ] || fail "grok: got '$out'"; ok
[ "$(stat -c %a "$DIR/quota-cache.json")" = "600" ] || fail "quota cache should be 0600"; ok
grep -q super-secret-token "$DIR/quota-cache.json" && fail "quota cache stored a token"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["grok"]; assert d["short"] is None and d["long"]==50 and "key" not in d' "$DIR/quota-cache.json" || fail "quota cache shape"; ok

# 14) a failed refresh shows the last cache; * only after 6h
python3 -c 'import json,sys; json.dump({"grok":{"short":50,"long":None,"short_resets_at":None,"long_resets_at":None,"fetched_at":float(sys.argv[1])}}, open(sys.argv[2],"w"))' "$((T0 - 7 * 3600))" "$DIR/stale-cache.json"
out=$(CSF=$DIR/none CSD=$DIR/none QCF="$DIR/stale-cache.json" GFC="" run)
[ "$out" = "grok -/50%*" ] || fail "stale grok cache: got '$out'"; ok

# 16) grok billing sends the token as a header, never in the URL or the cache
python3 - "$DIR" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
root = sys.argv[1]
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def do_GET(self):
        json.dump({
            "path": self.path,
            "authorization": self.headers.get("Authorization"),
            "xai": self.headers.get("x-xai-token-auth"),
        }, open(root + "/grok-request.json", "w"))
        body = b'{"config":{"creditUsagePercent":50}}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()
    def log_message(self, *args):
        return
server = HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.2
open(root + "/grok-port", "w").write(str(server.server_address[1]))
deadline = __import__("time").time() + 8
while __import__("time").time() < deadline and not __import__("os").path.exists(root + "/grok-request.json"):
    server.handle_request()
PY
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$DIR/grok-port" ] && break; sleep 0.05; done
sleep 0.1
python3 -c 'import json,sys; json.dump({"https://auth.x.ai::cli":{"key":"super-secret-token","expires_at":9999999999}}, open(sys.argv[1],"w"))' "$DIR/grok-auth.json"
out=$(CSF=$DIR/none CSD=$DIR/none GAF="$DIR/grok-auth.json" GBU="http://127.0.0.1:$(cat "$DIR/grok-port")/v1/billing?format=credits" QCF="$DIR/grok-http-cache.json" GFC="" run)
[ "$out" = "grok -/50%" ] || fail "grok http: got '$out'"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["authorization"]=="Bearer super-secret-token", d; assert "super-secret-token" not in d["path"]; assert d["xai"]=="xai-grok-cli"' "$DIR/grok-request.json" || fail "grok request"; ok
grep -q super-secret-token "$DIR/grok-http-cache.json" && fail "http cache stored the token"; ok

# 17) opencode go shows 5-hour/weekly and ignores the monthly window
printf '%s\n' '{"usage":{"rolling":{"usedPercent":40},"weekly":{"usedPercent":75},"monthly":{"usedPercent":99},"key":"super-secret-token"}}' > "$DIR/go.json"
out=$(CSF=$DIR/none CSD=$DIR/none OFC="cat $DIR/go.json" QCF="$DIR/go-cache.json" run)
[ "$out" = "go 40%/75%" ] || fail "opencode go: got '$out'"; ok
grep -q super-secret-token "$DIR/go-cache.json" && fail "go cache stored a token"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["opencode_go"]; assert d["short"]==40 and d["long"]==75' "$DIR/go-cache.json" || fail "go cache shape"; ok

# 18) opencode go usage call sends the key as a bearer header, not in the URL or cache
python3 - "$DIR" <<'PY' &
import json, os, time
from http.server import BaseHTTPRequestHandler, HTTPServer
root = __import__("sys").argv[1]
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def do_GET(self):
        json.dump({
            "path": self.path,
            "authorization": self.headers.get("Authorization"),
        }, open(root + "/go-request.json", "w"))
        body = b'{"usage":{"rolling":{"usedPercent":40},"weekly":{"usedPercent":75},"monthly":{"usedPercent":99}}}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()
    def log_message(self, *args):
        return
server = HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.2
open(root + "/go-port", "w").write(str(server.server_address[1]))
deadline = time.time() + 8
while time.time() < deadline and not os.path.exists(root + "/go-request.json"):
    server.handle_request()
PY
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$DIR/go-port" ] && break; sleep 0.05; done
sleep 0.1
python3 -c 'import json,sys; json.dump({"opencode-go":{"type":"api","key":"super-secret-token"}}, open(sys.argv[1],"w"))' "$DIR/go-auth.json"
out=$(CSF=$DIR/none CSD=$DIR/none OAF="$DIR/go-auth.json" OGU="http://127.0.0.1:$(cat "$DIR/go-port")/zen/go/v1/usage" QCF="$DIR/go-http-cache.json" OFC="" run)
[ "$out" = "go 40%/75%" ] || fail "go http: got '$out'"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["authorization"]=="Bearer super-secret-token", d; assert "super-secret-token" not in d["path"]' "$DIR/go-request.json" || fail "go request"; ok
grep -q super-secret-token "$DIR/go-http-cache.json" && fail "go http cache stored the token"; ok

# 22) grok falls back to the OpenCode xAI OAuth token when the Grok CLI login is absent
python3 - "$DIR" <<'PY' &
import json, os, time
from http.server import BaseHTTPRequestHandler, HTTPServer
root = __import__("sys").argv[1]
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def do_GET(self):
        json.dump({"authorization": self.headers.get("Authorization")}, open(root + "/xai-request.json", "w"))
        body = b'{"config":{"creditUsagePercent":50}}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()
    def log_message(self, *args):
        return
server = HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.2
open(root + "/xai-port", "w").write(str(server.server_address[1]))
deadline = time.time() + 8
while time.time() < deadline and not os.path.exists(root + "/xai-request.json"):
    server.handle_request()
PY
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$DIR/xai-port" ] && break; sleep 0.05; done
sleep 0.1
python3 -c 'import json,sys; json.dump({"xai":{"type":"oauth","access":"opencode-xai-token","refresh":"r","expires":9999999999000}}, open(sys.argv[1],"w"))' "$DIR/xai-auth.json"
out=$(CSF=$DIR/none CSD=$DIR/none GAF="$DIR/no-grok-auth.json" OAF="$DIR/xai-auth.json" GBU="http://127.0.0.1:$(cat "$DIR/xai-port")/v1/billing?format=credits" QCF="$DIR/xai-cache.json" GFC="" run)
[ "$out" = "grok -/50%" ] || fail "opencode xai grok: got '$out'"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["authorization"]=="Bearer opencode-xai-token", d' "$DIR/xai-request.json" || fail "opencode xai request"; ok

# 21) a disabled quota provider is not fetched
printf 'grok = false\nopencode_go = false\n' > "$DIR/off.toml"
out=$(AUC="$DIR/off.toml" GFC="touch $DIR/grok-fetched-off; echo '{\"config\":{\"creditUsagePercent\":50}}'" OFC="touch $DIR/go-fetched-off; echo '{\"usage\":{\"rolling\":{\"usedPercent\":40}}}'" run)
[ "$out" = "claude 12%/30% │ codex 29%/24%" ] || fail "disabled quota providers: got '$out'"; ok
[ ! -e "$DIR/grok-fetched-off" ] && [ ! -e "$DIR/go-fetched-off" ] || fail "disabled provider was fetched"; ok

# 19) a quota window whose reset has passed counts as 0%, same as claude and codex
printf '%s\n' '{"usage":{"rolling":{"usedPercent":40,"resetsAt":1000},"weekly":{"usedPercent":75,"resetsAt":9999999999}}}' > "$DIR/go-reset.json"
out=$(CSF=$DIR/none CSD=$DIR/none OFC="cat $DIR/go-reset.json" QCF="$DIR/go-reset-cache.json" run)
[ "$out" = "go 0%/75%" ] || fail "go expired window: got '$out'"; ok

# 20) grok, opencode go, and z.ai refresh together, so three slow calls stay inside the 5s widget timeout
printf '%s\n' '{"config":{"creditUsagePercent":50}}' > "$DIR/slow-grok.json"
printf '%s\n' '{"usage":{"rolling":{"usedPercent":40},"weekly":{"usedPercent":75}}}' > "$DIR/slow-go.json"
printf '%s\n' '{"success":true,"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":12},{"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":40}]}}' > "$DIR/slow-zai.json"
start=$(date +%s.%N)
out=$(CSF=$DIR/none CSD=$DIR/none QCF="$DIR/slow-cache.json" \
  GFC="sleep 1.5; cat $DIR/slow-grok.json" OFC="sleep 1.5; cat $DIR/slow-go.json" \
  ZFC="sleep 1.5; cat $DIR/slow-zai.json" run)
took=$(python3 -c 'import sys; print(float(sys.argv[2]) - float(sys.argv[1]))' "$start" "$(date +%s.%N)")
[ "$out" = "grok -/50% │ go 40%/75% │ zai 12%/40%" ] || fail "parallel output: got '$out'"; ok
python3 -c 'import sys; assert float(sys.argv[1]) < 2.5, sys.argv[1]' "$took" || fail "parallel took ${took}s"; ok

# 15) a cache younger than 5 minutes is shown and not refetched
python3 -c 'import json,sys; json.dump({"grok":{"short":25,"long":None,"short_resets_at":None,"long_resets_at":None,"fetched_at":float(sys.argv[1])}}, open(sys.argv[2],"w"))' "$((T0 - 60))" "$DIR/fresh-cache.json"
printf '%s\n' '{"config":{"creditUsagePercent":90}}' > "$DIR/grok-new.json"
out=$(CSF=$DIR/none CSD=$DIR/none QCF="$DIR/fresh-cache.json" GFC="touch $DIR/grok-fetched; cat $DIR/grok-new.json" run)
[ "$out" = "grok -/25%" ] || fail "fresh grok cache: got '$out'"; ok
[ ! -e "$DIR/grok-fetched" ] || fail "fresh cache must not refetch"; ok

# 23) z.ai coding plan: 5-hour/weekly from CREDIT_LIMIT windows; counts beat percentage; MCP time limit ignored
printf '%s\n' '{"success":true,"code":200,"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":99,"usage":100,"currentValue":12,"remaining":88,"nextResetTime":null,"key":"super-secret-token"},{"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":1,"usage":100,"currentValue":40,"remaining":60,"nextResetTime":9999999999000},{"type":"TIME_LIMIT","unit":5,"number":1,"percentage":90,"usage":100,"currentValue":90}]}}' > "$DIR/zai.json"
out=$(CSF=$DIR/none CSD=$DIR/none ZFC="cat $DIR/zai.json" QCF="$DIR/zai-cache.json" run)
[ "$out" = "zai 12%/40%" ] || fail "zai: got '$out'"; ok
grep -q super-secret-token "$DIR/zai-cache.json" && fail "zai cache stored a token"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["zai"]; assert d["short"]==12 and d["long"]==40 and d["short_resets_at"] is None and d["long_resets_at"]==9999999999' "$DIR/zai-cache.json" || fail "zai cache shape"; ok

# 24b) a few credits used on a large plan must not round away to 0%; z.ai reports that as 1%
printf '%s\n' '{"success":true,"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":1,"usage":28000,"currentValue":3,"remaining":27997,"nextResetTime":null},{"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":1,"usage":140000,"currentValue":3,"remaining":139997,"nextResetTime":9999999999000}]}}' > "$DIR/zai-tiny.json"
out=$(CSF=$DIR/none CSD=$DIR/none ZFC="cat $DIR/zai-tiny.json" QCF="$DIR/zai-tiny-cache.json" run)
[ "$out" = "zai 1%/1%" ] || fail "zai tiny usage: got '$out'"; ok

# 24) percentage is the fallback when usage is missing or not positive; a null reset is not expired
printf '%s\n' '{"success":true,"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":25,"usage":0,"currentValue":9,"nextResetTime":null},{"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":80}]}}' > "$DIR/zai-pct.json"
out=$(CSF=$DIR/none CSD=$DIR/none ZFC="cat $DIR/zai-pct.json" QCF="$DIR/zai-pct-cache.json" run)
[ "$out" = "zai 25%/80%" ] || fail "zai percentage fallback: got '$out'"; ok

# 25) a nextResetTime in epoch ms that has passed counts as 0%; leaving it in ms would look future
printf '%s\n' '{"success":true,"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":12,"usage":100,"currentValue":12,"nextResetTime":null},{"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":40,"usage":100,"currentValue":40,"nextResetTime":1600000000000}]}}' > "$DIR/zai-reset.json"
out=$(CSF=$DIR/none CSD=$DIR/none ZFC="cat $DIR/zai-reset.json" QCF="$DIR/zai-reset-cache.json" run)
[ "$out" = "zai 12%/0%" ] || fail "zai expired ms reset: got '$out'"; ok

# 26) TOKENS_LIMIT uses the same 5-hour/weekly windows
printf '%s\n' '{"success":true,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":50},{"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":10}]}}' > "$DIR/zai-tokens.json"
out=$(CSF=$DIR/none CSD=$DIR/none ZFC="cat $DIR/zai-tokens.json" QCF="$DIR/zai-tokens-cache.json" run)
[ "$out" = "zai 50%/10%" ] || fail "zai tokens limit: got '$out'"; ok

# 27) a failed or non-plan payload is omitted, not shown as 0%
printf '%s\n' '{"success":false,"code":500,"msg":"no plan"}' > "$DIR/zai-bad.json"
out=$(CSF=$DIR/none CSD=$DIR/none ZFC="cat $DIR/zai-bad.json" QCF="$DIR/zai-bad-cache.json" run)
[ "$out" = "" ] || fail "zai bad payload: got '$out'"; ok

# 28) z.ai quota call sends the coding-plan key as a bearer header, not in the URL or cache
python3 - "$DIR" <<'PY' &
import json, os, time
from http.server import BaseHTTPRequestHandler, HTTPServer
root = __import__("sys").argv[1]
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def do_GET(self):
        json.dump({
            "path": self.path,
            "authorization": self.headers.get("Authorization"),
        }, open(root + "/zai-request.json", "w"))
        body = b'{"success":true,"code":200,"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":12,"usage":100,"currentValue":12,"nextResetTime":null},{"type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":40,"usage":100,"currentValue":40,"nextResetTime":9999999999000}]}}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()
    def log_message(self, *args):
        return
server = HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.2
open(root + "/zai-port", "w").write(str(server.server_address[1]))
deadline = time.time() + 8
while time.time() < deadline and not os.path.exists(root + "/zai-request.json"):
    server.handle_request()
PY
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$DIR/zai-port" ] && break; sleep 0.05; done
sleep 0.1
python3 -c 'import json,sys; json.dump({"zai-coding-plan":{"type":"api","key":"super-secret-token"}}, open(sys.argv[1],"w"))' "$DIR/zai-auth.json"
out=$(CSF=$DIR/none CSD=$DIR/none OAF="$DIR/zai-auth.json" ZQU="http://127.0.0.1:$(cat "$DIR/zai-port")/api/monitor/usage/quota/limit" QCF="$DIR/zai-http-cache.json" ZFC="" run)
[ "$out" = "zai 12%/40%" ] || fail "zai http: got '$out'"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["authorization"]=="Bearer super-secret-token", d; assert "super-secret-token" not in d["path"]' "$DIR/zai-request.json" || fail "zai request"; ok
grep -q super-secret-token "$DIR/zai-http-cache.json" && fail "zai http cache stored the token"; ok

# 29) a disabled z.ai provider is not fetched
printf 'zai = false\n' > "$DIR/zai-off.toml"
out=$(AUC="$DIR/zai-off.toml" CSF=$DIR/none CSD=$DIR/none QCF="$DIR/zai-off-cache.json" ZFC="touch $DIR/zai-fetched-off; echo '{\"success\":true,\"data\":{\"limits\":[{\"type\":\"CREDIT_LIMIT\",\"unit\":3,\"number\":5,\"percentage\":12}]}}'" run)
[ "$out" = "" ] || fail "disabled zai: got '$out'"; ok
[ ! -e "$DIR/zai-fetched-off" ] || fail "disabled zai was fetched"; ok

# 30) alibaba token plan: the Bailian CLI reports ratios, so 0.12/0.40 are 12%/40%
printf '%s\n' '{"per5HourPercentage":0.12,"per5HourResetTime":9999999999000,"per1WeekPercentage":0.4,"per1WeekResetTime":9999999999000,"per1MonthPercentage":0.6,"per1MonthResetTime":9999999999000,"hasQuotaData":true}' > "$DIR/ali.json"
out=$(CSF=$DIR/none CSD=$DIR/none AFC="cat $DIR/ali.json" QCF="$DIR/ali-cache.json" run)
[ "$out" = "ali 12%/40%" ] || fail "alibaba: got '$out'"; ok
python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["alibaba"]; assert d["short"]==12 and d["long"]==40 and d["short_resets_at"]==9999999999 and d["long_resets_at"]==9999999999' "$DIR/ali-cache.json" || fail "alibaba cache shape"; ok

# 31) weekly missing falls back to the monthly window in the long slot
printf '%s\n' '{"per5HourPercentage":0.12,"per1MonthPercentage":0.6,"per1MonthResetTime":9999999999000}' > "$DIR/ali-month.json"
out=$(CSF=$DIR/none CSD=$DIR/none AFC="cat $DIR/ali-month.json" QCF="$DIR/ali-month-cache.json" run)
[ "$out" = "ali 12%/60%" ] || fail "alibaba monthly fallback: got '$out'"; ok
printf '%s\n' '{"per1MonthPercentage":0.6}' > "$DIR/ali-only-month.json"
out=$(CSF=$DIR/none CSD=$DIR/none AFC="cat $DIR/ali-only-month.json" QCF="$DIR/ali-only-month-cache.json" run)
[ "$out" = "ali -/60%" ] || fail "alibaba month-only: got '$out'"; ok

# 32) an epoch-ms reset already in the past counts as 0%
printf '%s\n' '{"per5HourPercentage":0.8,"per5HourResetTime":1600000000000,"per1WeekPercentage":0.4,"per1WeekResetTime":9999999999000}' > "$DIR/ali-reset.json"
out=$(CSF=$DIR/none CSD=$DIR/none AFC="cat $DIR/ali-reset.json" QCF="$DIR/ali-reset-cache.json" run)
[ "$out" = "ali 0%/40%" ] || fail "alibaba expired reset: got '$out'"; ok

# 33) no login session and no payload omits the segment
out=$(CSF=$DIR/none CSD=$DIR/none QCF="$DIR/ali-none-cache.json" run)
[ "$out" = "" ] || fail "alibaba without session: got '$out'"; ok

# 34) a disabled alibaba provider is not fetched
printf 'alibaba = false\n' > "$DIR/ali-off.toml"
out=$(AUC="$DIR/ali-off.toml" CSF=$DIR/none CSD=$DIR/none QCF="$DIR/ali-off-cache.json" AFC="touch $DIR/ali-fetched-off; cat $DIR/ali.json" run)
[ "$out" = "" ] || fail "disabled alibaba: got '$out'"; ok
[ ! -e "$DIR/ali-fetched-off" ] || fail "disabled alibaba was fetched"; ok

# 41) a provider whose response makes the parser raise is omitted; the others still render
printf '%s\n' '{"success":true,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":[],"number":5}]}}' > "$DIR/zai-hostile.json"
out=$(ZFC="cat $DIR/zai-hostile.json" QCF="$DIR/hostile-cache.json" run 2>/dev/null || true)
[ "$out" = "claude 12%/30% │ codex 29%/24%" ] || fail "raising provider blanked the bar: got '$out'"; ok

# 42) a cache that cannot be written does not hide a segment that was just fetched
out=$(CSF=$DIR/none CSD=$DIR/none GFC="cat $DIR/grok.json" QCF="/proc/nope/quota.json" run 2>/dev/null || true)
[ "$out" = "grok -/50%" ] || fail "unwritable cache: got '$out'"; ok

# 43) a failed quota call is not retried for 5 minutes, then is; a later success shows
GFAIL="echo x >> $DIR/grok-calls; exit 1"
for n in 0 60; do NOW=$((T0 + n)) CSF=$DIR/none CSD=$DIR/none GFC="$GFAIL" QCF="$DIR/backoff-cache.json" run >/dev/null; done
[ "$(wc -l < "$DIR/grok-calls")" = "1" ] || fail "failed call retried inside the back-off"; ok
NOW=$((T0 + 400)) CSF=$DIR/none CSD=$DIR/none GFC="$GFAIL" QCF="$DIR/backoff-cache.json" run >/dev/null
[ "$(wc -l < "$DIR/grok-calls")" = "2" ] || fail "failed call not retried after the back-off"; ok
out=$(NOW=$((T0 + 800)) CSF=$DIR/none CSD=$DIR/none GFC="cat $DIR/grok.json" QCF="$DIR/backoff-cache.json" run)
[ "$out" = "grok -/50%" ] || fail "recovery after back-off: got '$out'"; ok

# 44) a provider still running at the tick budget falls back to its cache; the rest print on time
python3 -c 'import json,sys; json.dump({"grok":{"short":None,"long":25,"short_resets_at":None,"long_resets_at":None,"fetched_at":float(sys.argv[1])}}, open(sys.argv[2],"w"))' "$((T0 - 7 * 3600))" "$DIR/late-cache.json"
start=$(date +%s.%N)
out=$(AGENT_USAGE_BUDGET_SECS=0.6 GFC="sleep 1.5; cat $DIR/grok.json" QCF="$DIR/late-cache.json" run)
took=$(python3 -c 'import sys; print(float(sys.argv[2]) - float(sys.argv[1]))' "$start" "$(date +%s.%N)")
[ "$out" = "claude 12%/30% │ codex 29%/24% │ grok -/25%*" ] || fail "tick budget: got '$out'"; ok
python3 -c 'import sys; assert float(sys.argv[1]) < 1.2, sys.argv[1]' "$took" || fail "tick budget took ${took}s"; ok

# Fake Alibaba endpoints on one loopback port: console gateway, OAuth (/v1/token, /v1/exchange),
# and ModelStudio GenerateCLIAccessToken. The server recomputes the ACS3 signature with the STS
# secret, so a signing bug fails the test. It records requests and exits when $DIR/ali-stop exists.
ali_server() {
python3 - "$DIR" <<'PY' &
import base64, hashlib, hmac, json, os, sys, time, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
root = sys.argv[1]
PAYLOAD = {"per5HourPercentage": 0.12, "per5HourResetTime": 9999999999000,
           "per1WeekPercentage": 0.4, "per1WeekResetTime": 9999999999000}
def log(entry):
    with open(root + "/ali-requests.jsonl", "a") as f:
        f.write(json.dumps(entry) + "\n")
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def reply(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        path = urllib.parse.urlsplit(self.path).path
        auth = self.headers.get("Authorization", "")
        if path == "/cli/api.json":
            query = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
            form = dict(urllib.parse.parse_qsl(raw))
            log({"kind": "console", "auth": auth, "query": query, "params": json.loads(form["params"]), "region": form.get("region")})
            if auth in ("Bearer good-console", "Bearer new-console"):
                return self.reply({"code": "200", "data": {"success": True, "DataV2": {"data": {"success": True, "data": PAYLOAD}}}})
            return self.reply({"code": "200", "data": {"success": False, "errorCode": "BailianGateway.Login.NotLogined"}})
        if path == "/v1/token":
            form = dict(urllib.parse.parse_qsl(raw))
            log({"kind": "token", "form": form})
            if form.get("grant_type") == "refresh_token" and form.get("refresh_token") == "rt-1":
                return self.reply({"access_token": "at-2", "refresh_token": "rt-2", "expires_in": 3600})
            if form.get("grant_type") == "authorization_code" and form.get("code") == "code-xyz":
                return self.reply({"access_token": "at-login", "refresh_token": "rt-login", "expires_in": 3600, "scope": "openid /internal/bailian/cli"})
            return self.reply({"error": "invalid_grant"}, 400)
        if path == "/v1/exchange":
            log({"kind": "exchange", "auth": auth})
            if auth in ("Bearer at-2", "Bearer at-login"):
                return self.reply({"AccessKeyId": "STS.AK", "AccessKeySecret": "sts-secret", "SecurityToken": "sts-token", "Expiration": "2099-01-01T00:00:00Z"})
            return self.reply({"error": "invalid_token"}, 401)
        if path == "/modelstudio/cli/generateAccessToken":
            h = {k.lower(): v for k, v in self.headers.items()}
            signed = h.get("authorization", "").split("SignedHeaders=")[-1].split(",")[0].split(";")
            canonical = "\n".join(["POST", path, "", "".join(f"{k}:{h.get(k, '')}\n" for k in signed), ";".join(signed), hashlib.sha256(raw.encode()).hexdigest()])
            to_sign = "ACS3-HMAC-SHA256\n" + hashlib.sha256(canonical.encode()).hexdigest()
            want = hmac.new(b"sts-secret", to_sign.encode(), hashlib.sha256).hexdigest()
            sig_ok = h.get("authorization", "").endswith("Signature=" + want) and "Credential=STS.AK," in h.get("authorization", "")
            log({"kind": "mint", "sig_ok": sig_ok, "action": h.get("x-acs-action"), "version": h.get("x-acs-version"),
                 "security_token": h.get("x-acs-security-token"), "signed": signed})
            if sig_ok:
                return self.reply({"requestId": "r1", "data": {"cliAccessToken": "new-console"}})
            return self.reply({"Code": "SignatureDoesNotMatch"}, 400)
        self.reply({}, 404)
    def log_message(self, *args):
        return
server = HTTPServer(("127.0.0.1", 0), Handler)
server.timeout = 0.2
open(root + "/ali-port", "w").write(str(server.server_address[1]))
deadline = time.time() + 30
while time.time() < deadline and not os.path.exists(root + "/ali-stop"):
    server.handle_request()
PY
for _ in $(seq 40); do [ -f "$DIR/ali-port" ] && break; sleep 0.05; done
ALI="http://127.0.0.1:$(cat "$DIR/ali-port")"
}
ali_session() {  # $1 file, $2 console token, $3 access expiry epoch
  python3 -c 'import json,sys; json.dump({"site":"international","access_token":"at-1","access_expires_at":int(sys.argv[3]),"refresh_token":"rt-1","console_token":sys.argv[2]}, open(sys.argv[1],"w"))' "$1" "$2" "$3"
  chmod 600 "$1"
}
ali_run() { CSF=$DIR/none CSD=$DIR/none AFC="" AOU="$ALI" AAU="$ALI/auth" ACU="$ALI" AMU="$ALI" run "$@"; }
ali_req() { python3 -c 'import json,sys; print(json.dumps([json.loads(l) for l in open(sys.argv[1])]))' "$DIR/ali-requests.jsonl"; }
ali_server

# 35) native fetch: the stored console token goes to the gateway as a bearer; the payload parses as before
ali_session "$DIR/ali-s1.json" good-console 0
out=$(ASF="$DIR/ali-s1.json" QCF="$DIR/ali-n1-cache.json" ali_run)
[ "$out" = "ali 12%/40%" ] || fail "alibaba native: got '$out'"; ok
python3 - "$(ali_req)" <<'PY' || fail "alibaba native request shape"
import json, sys
reqs = json.loads(sys.argv[1]); c = reqs[-1]
assert c["kind"] == "console" and c["auth"] == "Bearer good-console", c
assert c["query"] == {"action": "IntlBroadScopeAspnGateway", "product": "sfm_bailian", "api": "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage"}, c
assert c["params"]["Api"] == c["query"]["api"] and c["params"]["Data"]["cornerstoneParam"]["productCode"] == "p_efm", c
assert c["region"] == "ap-southeast-1", c
assert not any(r["kind"] != "console" for r in reqs), "no refresh when the console token works"
PY
ok
grep -q -E 'good-console|rt-1|at-1' "$DIR/ali-n1-cache.json" && fail "alibaba cache stored a token"; ok
: > "$DIR/ali-requests.jsonl"

# 36) a rejected console token refreshes OAuth, exchanges STS, mints a signed console token, retries, and saves
ali_session "$DIR/ali-s2.json" old-console 0
out=$(ASF="$DIR/ali-s2.json" QCF="$DIR/ali-n2-cache.json" ali_run)
[ "$out" = "ali 12%/40%" ] || fail "alibaba refresh: got '$out'"; ok
python3 - "$(ali_req)" "$DIR/ali-s2.json" <<'PY' || fail "alibaba refresh chain"
import json, os, stat, sys
kinds = [r["kind"] for r in json.loads(sys.argv[1])]
assert kinds == ["console", "token", "exchange", "mint", "console"], kinds
reqs = json.loads(sys.argv[1])
assert reqs[1]["form"] == {"grant_type": "refresh_token", "client_id": "4102369295402391842", "refresh_token": "rt-1"}, reqs[1]
assert reqs[2]["auth"] == "Bearer at-2", reqs[2]
m = reqs[3]
assert m["sig_ok"] and m["action"] == "GenerateCLIAccessToken" and m["version"] == "2026-02-10" and m["security_token"] == "sts-token", m
assert {"host", "content-type", "x-acs-date", "x-acs-security-token"} <= set(m["signed"]), m
assert reqs[4]["auth"] == "Bearer new-console", reqs[4]
s = json.load(open(sys.argv[2]))
assert (s["console_token"], s["access_token"], s["refresh_token"]) == ("new-console", "at-2", "rt-2"), s
assert stat.S_IMODE(os.stat(sys.argv[2]).st_mode) == 0o600
PY
ok
: > "$DIR/ali-requests.jsonl"

# 37) an unexpired access token skips the OAuth refresh and goes straight to STS + mint
ali_session "$DIR/ali-s3.json" old-console 9999999999
python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); s["access_token"]="at-2"; json.dump(s, open(p,"w"))' "$DIR/ali-s3.json"
out=$(ASF="$DIR/ali-s3.json" QCF="$DIR/ali-n3-cache.json" ali_run)
[ "$out" = "ali 12%/40%" ] || fail "alibaba valid access: got '$out'"; ok
[ "$(python3 -c 'import json,sys; print(",".join(json.loads(l)["kind"] for l in open(sys.argv[1])))' "$DIR/ali-requests.jsonl")" = "console,exchange,mint,console" ] || fail "alibaba valid access skipped refresh"; ok
: > "$DIR/ali-requests.jsonl"

# 38) a refresh token the OAuth server rejects shows "ali !" (run alibaba-login) and leaves the session as it was
python3 -c 'import json,sys; json.dump({"site":"international","access_token":"at-x","access_expires_at":0,"refresh_token":"rt-dead","console_token":"old-console"}, open(sys.argv[1],"w"))' "$DIR/ali-s4.json"
before=$(cat "$DIR/ali-s4.json")
out=$(ASF="$DIR/ali-s4.json" QCF="$DIR/ali-n4-cache.json" ali_run)
[ "$out" = "ali !" ] || fail "alibaba dead refresh: got '$out'"; ok
[ "$(cat "$DIR/ali-s4.json")" = "$before" ] || fail "alibaba dead refresh rewrote the session"; ok
: > "$DIR/ali-requests.jsonl"
# the marker is remembered: the next tick shows it without calling Alibaba again
out=$(ASF="$DIR/ali-s4.json" QCF="$DIR/ali-n4-cache.json" ali_run)
[ "$out" = "ali !" ] || fail "alibaba login marker not cached: got '$out'"; ok
[ ! -s "$DIR/ali-requests.jsonl" ] || fail "alibaba retried inside the back-off"; ok
# an OAuth server that cannot be reached is an outage, not a lost login: no marker
ali_session "$DIR/ali-s5.json" old-console 0
out=$(CSF=$DIR/none CSD=$DIR/none AFC="" AOU="http://127.0.0.1:1" AAU="$ALI/auth" ACU="$ALI" AMU="$ALI" ASF="$DIR/ali-s5.json" QCF="$DIR/ali-n5-cache.json" run)
[ "$out" = "" ] || fail "alibaba unreachable oauth: got '$out'"; ok
: > "$DIR/ali-requests.jsonl"

# 39) alibaba-import-bl copies an existing Bailian CLI login into the session file (0600), printing no token
mkdir -p "$DIR/home4/.bailian/oauth"
printf '%s' '{"aliyun_oauth":{"client_id":"4102369295402391842","console_site":"international","session_ref":"abc-123"}}' > "$DIR/home4/.bailian/config.json"
printf '%s' '{"reference":"abc-123","session":{"accessToken":"bl-at","refreshToken":"bl-rt","accessTokenExpiresAt":1700000000000,"consoleTokens":{"k":{"token":"bl-console"}}}}' > "$DIR/home4/.bailian/oauth/abc-123.json"
msg=$(HOME="$DIR/home4" ASF="$DIR/ali-imported.json" run alibaba-import-bl 2>&1) || fail "alibaba-import-bl failed: $msg"
echo "$msg" | grep -q -E 'bl-at|bl-rt|bl-console' && fail "alibaba-import-bl printed a token"; ok
python3 - "$DIR/ali-imported.json" <<'PY' || fail "alibaba-import-bl session"
import json, os, stat, sys
s = json.load(open(sys.argv[1]))
assert (s["access_token"], s["refresh_token"], s["console_token"], s["access_expires_at"]) == ("bl-at", "bl-rt", "bl-console", 1700000000), s
assert stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == 0o600
PY
ok
printf '%s' '{"aliyun_oauth":{"client_id":"4001958595402383681","console_site":"domestic","session_ref":"abc-123"}}' > "$DIR/home4/.bailian/config.json"
HOME="$DIR/home4" ASF="$DIR/ali-imported-cn.json" run alibaba-import-bl >/dev/null 2>&1 && fail "alibaba-import-bl accepted a domestic login"; ok
[ ! -e "$DIR/ali-imported-cn.json" ] || fail "alibaba-import-bl wrote a domestic session"; ok

# 40) alibaba-login: PKCE over a loopback callback, then mints the console token; a wrong state is refused
python3 - "$SCRIPT" "$DIR" "$ALI" <<'PY' || fail "alibaba-login"
import base64, hashlib, json, os, re, stat, subprocess, sys, time, urllib.parse, urllib.request
script, root, ali = sys.argv[1:4]
def login(session, mutate_state=False):
    env = dict(os.environ, ALIBABA_SESSION_FILE=session, ALIBABA_OAUTH_URL=ali, ALIBABA_AUTHORIZE_URL=ali + "/auth",
               ALIBABA_CONSOLE_URL=ali, ALIBABA_MODELSTUDIO_URL=ali)
    proc = subprocess.Popen([script, "alibaba-login", "--no-open"], env=env, stderr=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    url = None
    deadline = time.time() + 10
    while url is None and time.time() < deadline:
        line = proc.stderr.readline()
        found = re.search(r"(http://127\.0\.0\.1:\d+/auth\?\S+)", line)
        url = found.group(1) if found else None
    assert url, "no login URL printed"
    q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(url).query))
    assert q["client_id"] == "4102369295402391842" and q["response_type"] == "code" and q["scope"] == "openid /internal/bailian/cli", q
    assert q["code_challenge_method"] == "S256" and re.fullmatch(r"http://127\.0\.0\.1:\d+/oauth/callback", q["redirect_uri"]), q
    state = q["state"] + ("x" if mutate_state else "")
    try:
        urllib.request.urlopen(q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": "code-xyz", "state": state}), timeout=5).read()
    except Exception:
        pass
    out, err = proc.communicate(timeout=15)
    return proc.returncode, q, out + err
rc, q, out = login(root + "/ali-login.json")
assert rc == 0, out
reqs = [json.loads(l) for l in open(root + "/ali-requests.jsonl")]
tok = [r for r in reqs if r["kind"] == "token"][-1]["form"]
assert tok["grant_type"] == "authorization_code" and tok["code"] == "code-xyz" and tok["redirect_uri"] == q["redirect_uri"], tok
want = base64.urlsafe_b64encode(hashlib.sha256(tok["code_verifier"].encode()).digest()).rstrip(b"=").decode()
assert want == q["code_challenge"], "verifier does not match challenge"
s = json.load(open(root + "/ali-login.json"))
assert (s["access_token"], s["refresh_token"], s["console_token"]) == ("at-login", "rt-login", "new-console"), s
assert stat.S_IMODE(os.stat(root + "/ali-login.json").st_mode) == 0o600
assert "rt-login" not in out and "new-console" not in out, "login printed a token"
rc, _, out = login(root + "/ali-login-bad.json", mutate_state=True)
assert rc != 0 and not os.path.exists(root + "/ali-login-bad.json"), (rc, out)
PY
ok
touch "$DIR/ali-stop"

[ "$failed" = 0 ] || { echo "FAILED"; exit 1; }
echo "PASS ($pass/$pass)"
