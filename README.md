# herdr-status-bar

Claude Code, Codex, Grok, OpenCode Go, z.ai, and Alibaba Token Plan plan-limit usage in the [herdr](https://herdr.dev) tab bar. Claude and Codex are read from local files. Grok, OpenCode Go, z.ai, and Alibaba make one cached quota call each.

```
claude 31%/94% │ codex 47%/27% │ grok -/8% │ go 12%/40% │ zai 12%/40% │ ali 5%/22%
```

**All numbers are percent used, not percent left.** `31%/94%` means 31% of the 5-hour limit and 94% of the weekly limit are already used. Codex's `/status` reports the opposite (percent left): "23% left" there shows here as 77%.

Each segment is 5-hour / weekly, except Grok, which is a single weekly credits window (`-/8%`), and Alibaba, which shows its 5-hour / weekly windows and falls back to the monthly window when no weekly value is reported. There is no gauge: it made the row too long, and herdr cuts the end of the status area, which hid the last segment. A window whose reset time has passed shows 0%, even before the agent reports fresh numbers. `*` after a value means stale data (Claude or a quota cache older than 6 h, Codex older than 24 h). `ali !` means Alibaba rejected the stored login: run `alibaba-login` again. A provider with no data, or set to `false` in the config, is omitted, and so is one whose response the widget cannot handle; the other segments still render.

## Data sources

- **Claude:** Claude Code passes `rate_limits` to the statusline command on stdin. `install.sh` wraps your existing `statusLine.command` with `statusline-wrapper.sh`, which saves that stdin per session to `~/.claude/.agent-usage/<session_id>.json` and then runs your original command unchanged. Claude Code kills a running statusline when a newer render starts, so the capture is published before your command runs and no temp file is left open across it; a temp file orphaned by a kill during the capture itself is pruned after 5 minutes. Concurrent sessions are merged per window: the newest window wins, and within one window the capture whose numbers changed last wins, so an idle session's stale numbers never hide a fresh one's. The wrapper rewrites a capture only when its `rate_limits` change, which makes the file's modification time the age of the numbers. The highest value is deliberately not used: usage can drop inside a window (limits reset early, or you switch accounts), and a maximum would then stick until the window ends. A render without `rate_limits` (a new session after `/clear`, before its first API response) is not saved, and captures untouched for 7 days are pruned. Without a configured statusline the Claude segment is omitted.
- **Codex:** the last `rate_limits` event (`limit_id` `codex`) in the newest of `~/.codex/sessions/**/*.jsonl`, `primary` / `secondary` windows. Only the file tail is read (up to 8 MiB, newest 5 files), so very large session logs stay cheap.
- **Grok:** one GET to the Grok CLI billing endpoint. The token comes from `~/.grok/auth.json` when the Grok CLI is logged in, otherwise from the `xai` OAuth entry in `~/.local/share/opencode/auth.json` (the xAI subscription used through OpenCode). The segment is the weekly credits percent (`-/8%`). No token means the segment is omitted.
- **OpenCode Go** (`go`): one GET to `https://opencode.ai/zen/go/v1/usage`, using the `opencode-go` key in `~/.local/share/opencode/auth.json` (`XDG_DATA_HOME` is honored). The segment is the 5-hour / weekly windows; the monthly window is not shown.
- **z.ai** (`zai`): one GET to `https://api.z.ai/api/monitor/usage/quota/limit`, using the `zai-coding-plan` key in the same OpenCode auth file. The segment is the Coding Plan 5-hour / weekly windows. No key means the segment is omitted.
- **Alibaba Token Plan** (`ali`, international site only): Token Plan usage sits behind the Alibaba Cloud (Bailian) console gateway, so the `sk-sp-` model key in OpenCode's auth file cannot query it. The widget calls the gateway directly with a console token from `~/.config/herdr/agent-usage/alibaba-session.json` (mode 0600). Sign in once with `~/.config/herdr/agent-usage/agent_usage.py alibaba-login`: it prints an Alibaba Cloud sign-in URL (and opens a browser unless `--no-open`), catches the OAuth PKCE callback on `127.0.0.1`, and saves the session. On a machine whose browser cannot reach that port, use `--manual` and paste the URL the browser fails to load. If the [Bailian CLI](https://help.aliyun.com/zh/model-studio/token-plan-overview) (`bl`) is already logged in, `agent_usage.py alibaba-import-bl` copies its session instead, after which `bl` is not needed. When the console token expires, the widget refreshes the OAuth token, exchanges it for STS keys, and mints a new console token (ACS3-signed `GenerateCLIAccessToken`), the same chain `bl` uses, under a file lock. The OAuth client is the Bailian CLI's public PKCE client, so a change on Alibaba's side can break login. `ALIBABA_TOKEN_PLAN_FETCH_CMD` supplies JSON directly instead. No session (or a failing call) omits the segment.

Quota responses are cached for 5 minutes in `~/.config/herdr/agent-usage/quota-cache.json` (mode 0600, percents and reset times only — never the token). A failed refresh keeps the last cache and is not retried for 5 minutes, so a dead key or an offline machine does not cost a call on every tick; a provider with no login makes no call at all. Every segment runs in parallel. A quota call times out at 2 seconds per network step (4 for Alibaba, because a console-token refresh is four sequential calls to Singapore, about 4 seconds measured), and all network time ends 4.4 seconds after the widget starts; a refresh cut off there has saved its progress and finishes on the next tick. At 4.7 seconds the widget prints what it has, showing any provider that is still running from its cache, so one slow provider cannot push the tick past herdr's 5 second limit and blank the rest. The token is sent as a header, not as a command argument.

## How consumption is taken

Every number is percent already used of that window's plan limit. The widget does not sum tokens or dollars itself, except the OpenCode Go fallback below. `-` means that window was not reported.

- **Claude** reads `rate_limits.five_hour.used_percentage` and `rate_limits.seven_day.used_percentage` from each session capture. Across sessions, the newest `resets_at` wins; inside one window the most recently changed capture wins. A `resets_at` already in the past is shown as 0%.
- **Codex** reads the newest `rate_limits` object whose `limit_id` is `codex` (other families, such as `premium`, are ignored). `primary.used_percent` is the 5-hour window and `secondary.used_percent` is the weekly window. A passed `resets_at` is shown as 0%.
- **Grok** GETs `https://cli-chat-proxy.grok.com/v1/billing?format=credits` with the login token in the `Authorization` header and `x-xai-token-auth: xai-grok-cli`. Consumption is `config.creditUsagePercent`. If that field is missing, it is `onDemandUsed.val / onDemandCap.val * 100`. There is no 5-hour window, so that slot is `-`. The token is `key` from `~/.grok/auth.json`, or, if that file is absent, `access` from the `xai` entry in OpenCode's `auth.json`. An `expires` value above 1e12 is treated as milliseconds.
- **OpenCode Go** GETs `https://opencode.ai/zen/go/v1/usage` with `Authorization: Bearer` and the `opencode-go` key. `usage.rolling` is the 5-hour window and `usage.weekly` is the weekly window. `usage.monthly` is ignored. A window's percent is the first of `usedPercent`, `usagePercent`, `percentUsed`, `percent`, or `utilization`; if none of those is set, it is `used / limit * 100`. A passed `resetsAt` is shown as 0%.
- **z.ai** GETs `https://api.z.ai/api/monitor/usage/quota/limit` with `Authorization: Bearer` and the `zai-coding-plan` key. A response that is not `success: true` is ignored. `data.limits[]` entries of type `CREDIT_LIMIT` or `TOKENS_LIMIT` are kept; `TIME_LIMIT` is ignored. `unit` 3 and `number` 5 is the 5-hour window; `unit` 6 and `number` 1 is the weekly window. When `usage` is positive, the percent is `currentValue / usage * 100`; otherwise it is `percentage`. A positive amount that would round to 0% keeps the reported `percentage`, or 1% if that field is missing, so a few credits on a large plan still show as used. `nextResetTime` is epoch milliseconds and is stored as seconds; a null reset is left as reported, and a passed reset is shown as 0%.
- **Alibaba Token Plan** reads the gateway's usage payload (the same JSON the Bailian CLI prints): `per5HourPercentage`, `per1WeekPercentage`, and `per1MonthPercentage` (plus matching `...ResetTime`). The values are ratios (`0.12` = 12%), so they are scaled to percent. The 5-hour field fills the first slot; the weekly field fills the second, falling back to the monthly field when weekly is absent. `...ResetTime` is epoch milliseconds and is stored as seconds; a passed reset is shown as 0%. No per-window field means the segment is omitted. If the OAuth server rejects the refresh token (HTTP 400 or 401), the segment is `ali !` until `alibaba-login` or `alibaba-import-bl` runs again; an unreachable server is treated as an outage and shows the last cache instead.

## Install

Requires herdr >= 0.8.0 and python3 >= 3.9.

```sh
./install.sh
./uninstall.sh
```

`install.sh` copies `agent_usage.py` to `~/.config/herdr/agent-usage/`, adds one entry to `[ui].tab_bar_right` in `~/.config/herdr/config.toml` (60 s interval, 5 s timeout), wraps the Claude statusline, and reloads herdr. Both `config.toml` and `settings.json` are backed up as `*.bak-agent-usage-<timestamp>` before changes. `uninstall.sh` removes the entry, restores the original statusline command, and deletes the install directory with the Alibaba login and the quota cache. After pulling a new version, run `./install.sh` again to refresh the installed widget and statusline wrapper.

## Which providers are shown

Create `~/.config/herdr/agent-usage.toml`. A missing file, or a missing key, shows that provider. `false` hides it and skips its read or quota call. Install and uninstall do not touch this file.

```toml
claude = true
codex = true
grok = true
opencode_go = false
zai = true
alibaba = true
```

`alibaba = true` only produces a segment after `alibaba-login` (or `alibaba-import-bl`); otherwise it is a no-op.

## Tests

```sh
bash tests/test.sh
```

Fixture-only: widget formatting, staleness, tail reading across block boundaries, bounded memory on a ~190 MiB session file, provider toggles, quota parsing, failure back-off, the tick budget, a provider that raises, a statusline render killed mid-flight, the Alibaba login, import, and token-refresh chain against a loopback fake (which re-verifies the ACS3 signature and the PKCE verifier), and install/uninstall round-trips on temporary configs. Quota calls are stubbed; the suite makes no external network requests. The Alibaba refresh chain and `alibaba-import-bl` were also checked once against the live service (2026-12-23); the browser `alibaba-login` was not, and neither was the `ali !` path (it assumes Alibaba answers a dead refresh token with HTTP 400 or 401, as OAuth specifies). The suite needs bash, GNU coreutils, and python3 >= 3.11 (the widget itself runs on 3.9).

## Philosophy

herdr-status-bar is an opinionated, open-source (not open-contribution) project, so external pull requests and suggested code patches or implementations are not needed or accepted (pull requests are restricted to the maintainer). What genuinely helps is opening an [Issue](https://github.com/lwierzbicki/herdr-status-bar/issues) with clear bug reports and reproduction steps, test cases, real-world diagnostics (including the herdr and Python versions, the provider involved, and the status row as rendered, with tokens removed), or feature and design directions. Security problems go through [SECURITY.md](SECURITY.md) instead.

## Acknowledgments

herdr-status-bar is derived from [speardragon/herdr-status-ui-bar](https://github.com/speardragon/herdr-status-ui-bar), forked from upstream v0.8.0 at commit `34b509d`.

## License

[MIT](LICENSE) © 2026 Lukasz Wierzbicki. Includes code derived from [herdr-status-ui-bar](https://github.com/speardragon/herdr-status-ui-bar) (Copyright (c) 2026 speardragon), also under the MIT License; `LICENSE` keeps that copyright notice alongside ours.
