#!/bin/sh
# herdr-status-bar installer
# 1) copy agent_usage.py to ~/.config/herdr/agent-usage/
# 2) add one entry to [ui].tab_bar_right in config.toml (idempotent, backed up)
# 3) wrap the Claude Code statusline so its stdin (incl. rate_limits) is captured
# 4) herdr server reload-config
# Overrides: HERDR_CONFIG_DIR, CLAUDE_SETTINGS, HERDR_BIN_PATH
set -eu

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_DIR="${HERDR_CONFIG_DIR:-$HOME/.config/herdr}"
CLAUDE_SETTINGS="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
DEST_DIR="$CONFIG_DIR/agent-usage"
STAMP="$(date +%Y%m%d%H%M%S)"

err() { printf 'error: %s\n' "$1" >&2; exit 1; }
note() { printf '%s\n' "$1"; }

command -v python3 >/dev/null 2>&1 || err "python3 not found (>= 3.9 required)"
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || err "python3 >= 3.9 required"
[ -d "$CONFIG_DIR" ] || err "herdr config dir not found: $CONFIG_DIR (is herdr installed?)"

mkdir -p "$DEST_DIR"
cp "$SRC_DIR/agent_usage.py" "$DEST_DIR/agent_usage.py"
chmod +x "$DEST_DIR/agent_usage.py"
note "installed: $DEST_DIR/agent_usage.py"

python3 -I "$SRC_DIR/tabbar.py" add "$CONFIG_DIR/config.toml"

# --- Claude statusline capture wrapper (only when a statusline is configured) ---
if [ ! -f "$CLAUDE_SETTINGS" ]; then
    note "claude capture: $CLAUDE_SETTINGS not found; the claude segment will be omitted"
else
    CLAUDE_SETTINGS="$CLAUDE_SETTINGS" DEST_DIR="$DEST_DIR" STAMP="$STAMP" python3 -I - <<'PY'
import json, os, re, shlex, shutil

settings_path = os.environ["CLAUDE_SETTINGS"]
dest = os.environ["DEST_DIR"]

try:
    with open(settings_path) as f:
        settings = json.load(f)
except ValueError:
    print("claude capture: settings.json is not valid JSON; skipped (fix it and re-run install.sh)")
    raise SystemExit(0)

status = settings.get("statusLine") or {}
original = status.get("command")
wrapper = os.path.join(dest, "statusline-wrapper.sh")
orig_sh = os.path.join(dest, "statusline-original.sh")


def write_wrapper():
    # One capture per session: concurrent sessions would otherwise overwrite each other, and
    # an idle one carries stale numbers. A new session (/clear) renders before its first API
    # response, without rate_limits; that is not published. Captures idle >7 days are pruned.
    # Claude Code kills a running statusline when a newer render starts, so the capture is
    # published before the original runs and the temp file is unlinked before the exec (the
    # original reads it through fd 3). A kill during the capture itself can still orphan a
    # temp file; those are pruned after 5 minutes.
    # A capture is rewritten only when its rate_limits differ from the published ones, so its
    # mtime is when the numbers last changed. The widget merges sessions on that: an idle
    # session re-rendering old numbers must not look fresh.
    with open(wrapper, "w") as f:
        f.write(
            "#!/bin/sh\n"
            "# agent-usage: capture statusline stdin per session, then exec the original statusline\n"
            'if [ -n "$HERDR_STATUSLINE_WRAPPED" ]; then\n'
            "  exit 0  # the original statusline runs this wrapper again: render nothing, do not loop\n"
            "fi\n"
            "HERDR_STATUSLINE_WRAPPED=1\n"
            "export HERDR_STATUSLINE_WRAPPED\n"
            "umask 077\n"
            'd="$HOME/.claude/.agent-usage"\n'
            'mkdir -p "$d"\n'
            'tmp="$d/.tmp.$$"\n'
            "trap 'rm -f \"$tmp\"' EXIT\n"
            "trap 'exit 143' HUP INT TERM\n"
            'cat > "$tmp"\n'
            'id=$(grep -o \'"session_id": *"[A-Za-z0-9_-]*"\' "$tmp" | head -n 1 | sed \'s/.*"\\([A-Za-z0-9_-]*\\)"$/\\1/\')\n'
            "rl() { tr -d '\\n' 2>/dev/null < \"$1\" | sed -n "
            r"""'s/.*\("rate_limits": *{\("[a-z_]*": *{[^}]*},\{0,1\} *\)*}\).*/\1/p'; }"""
            "\n"
            'new=$(rl "$tmp")\n'
            'if [ -n "$id" ] && [ -n "$new" ] && [ "$new" = "$(rl "$d/$id.json")" ]; then\n'
            '  exec 3< "$tmp"\n'
            '  rm -f "$tmp"\n'
            'elif [ -n "$id" ] && grep -q \'"rate_limits": *{\' "$tmp"; then\n'
            '  mv -f "$tmp" "$d/$id.json" && exec 3< "$d/$id.json"\n'
            "else\n"
            '  exec 3< "$tmp"\n'
            '  rm -f "$tmp"\n'
            "fi\n"
            'find "$d" -maxdepth 1 \\( -name \'*.json\' -mtime +7 -o -name \'.tmp.*\' -mmin +5 \\) -delete 2>/dev/null\n'
            f"exec {shlex.quote(orig_sh)} <&3 3<&-\n"
        )
    os.chmod(wrapper, 0o700)


def unwrap_original(cmd):
    if not isinstance(cmd, str) or "statusline-wrapper.sh" not in cmd:
        return cmd
    if cmd == wrapper:
        return None
    m = re.search(r"else\s+exec\s+(.+?);?\s*fi\s*$", cmd)
    return m.group(1).strip() if m else None


def write_original(cmd):
    with open(os.path.join(dest, "statusline-original.json"), "w") as f:
        json.dump({"command": cmd}, f, ensure_ascii=False)
    with open(orig_sh, "w") as f:
        f.write("#!/bin/sh\n" + cmd + "\n")
    os.chmod(orig_sh, 0o700)


if isinstance(original, str) and original == wrapper:
    write_wrapper()
    print("claude capture: wrapper already installed; refreshed")
elif not original:
    print("claude capture: no statusLine configured; the claude segment will be omitted")
    print("  (configure any Claude Code statusline first, then re-run install.sh)")
else:
    saved = unwrap_original(original)
    if saved is None:
        print("claude capture: statusLine already execs the wrapper; skipped (wrapping it would fork)")
        raise SystemExit(0)

    write_original(saved)
    write_wrapper()

    shutil.copy2(settings_path, f"{settings_path}.bak-agent-usage-{os.environ['STAMP']}")
    new_settings = {**settings, "statusLine": {**status, "command": wrapper}}
    with open(settings_path, "w") as f:
        json.dump(new_settings, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print("claude capture: statusline wrapped (original preserved as sidecar)")
PY
fi

HERDR="${HERDR_BIN_PATH:-herdr}"
if "$HERDR" server reload-config >/dev/null 2>&1; then
    note "herdr: config reloaded"
else
    note "herdr: reload skipped (server not running?); restart herdr to apply"
fi
note "done."
