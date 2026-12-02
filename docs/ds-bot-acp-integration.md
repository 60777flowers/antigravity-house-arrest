# DS Bot / ACP integration of Antigravity (`agy acp`)

Field notes from turning the local Antigravity CLI into DS Bot team members.
Written for an agent picking this up cold.

This is **not** a reverse proxy. `agy acp` is the official Agent Client Protocol
stdio server shipped with the CLI; DS Bot spawns it as a child process and talks
JSON-RPC over stdin/stdout. Credentials stay in the CLI's own store.

> Everything below obeys README §0. In particular: no core restart, no TUN toggle,
> no bulk config rewrite, and one destructive step per confirmation.

---

## 0. Before any login step, prove the route is already right

A login that leaves through the wrong region is worse than no login: it spends the
one-shot credential and teaches you nothing. Run the gate first — it is shipped
with this repo:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-login-gate.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-login-budget.ps1 -Action claim
```

The gate is fail-closed and read-only. It requires, among other things:

- `mode: rule` and TUN enabled;
- the exact rules `DOMAIN-SUFFIX,antigravity.google,AGY-TW`,
  `DOMAIN-SUFFIX,google.com,AGY-TW`, `DOMAIN-SUFFIX,googleapis.com,AGY-TW`,
  `PROCESS-NAME,agy.exe,AGY-TW`, all ahead of the catch-all `MATCH`;
- **`PROCESS-NAME,agy.exe,AGY-TW`** — the example overlay in `examples/` predates
  the CLI and only pins `Antigravity.exe` / `language_server.exe`. Add the `agy.exe`
  line (and its `PROCESS-PATH` twin) before attempting a login;
- no existing auth state, no stale `agy` process, no pinned-domain connection that
  left through another group in the recent log window.

The gate reads the **generated** `work\config.yaml`. That is necessary but not
sufficient: confirm the running core loaded it (`GET /rules` on the controller)
before you believe the rules are live.

Also prepare the dedicated login browser first — see
`docs/dedicated-login-browser.md`. Without it the consent page may leave through
the wrong path and the attempt is wasted.

Any unverified item above = stop.

## 1. Where DS Bot finds the CLI

The built-in engine lives in `ds-bot/src/host/local-agents/engines.js`:

```js
'antigravity': {
  name: 'Antigravity', kind: 'acp', command: 'agy', args: ['acp'],
  modelsArgs: ['models'], cwdPerProcess: true, ...
}
```

`discover.js` searches `PATH` plus, on Windows, `%LOCALAPPDATA%\agy\bin`. The
binary must exist at `%LOCALAPPDATA%\agy\bin\agy.exe` (or be on `PATH`). A
same-named *directory* elsewhere does not satisfy it.

## 2. Install the CLI without doubling 248 MB

Official release `google-antigravity/antigravity-cli`, asset
`agy_cli_windows_x64.zip`. Pin the version and verify the digest published in the
release, then hardlink — the zip contains **`antigravity.exe`**, not `agy.exe`.

```powershell
$version = '1.5.21'
$sha256  = '<paste the release digest here>'   # from the release page, never guessed
$zip     = Join-Path $env:TEMP "agy-cli-$version.zip"
$dir     = Join-Path $env:LOCALAPPDATA 'agy\bin'

if (Test-Path (Join-Path $dir 'agy.exe')) {
  throw "agy.exe already installed; stop and inspect instead of overwriting"
}
curl.exe -sSL --retry 3 -o $zip "https://github.com/google-antigravity/antigravity-cli/releases/download/$version/agy_cli_windows_x64.zip"
if ($LASTEXITCODE -ne 0) { throw "download failed ($LASTEXITCODE)" }
$got = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
if ($got -ne $sha256) { throw "digest mismatch: $got" }

New-Item -ItemType Directory -Force -Path $dir | Out-Null
Expand-Archive -Path $zip -DestinationPath $dir -Force
cmd /c mklink /H "$dir\agy.exe" "$dir\antigravity.exe"
if ($LASTEXITCODE -ne 0) { throw "hardlink failed ($LASTEXITCODE)" }
# both names must point at the same file
if ((Get-Item "$dir\agy.exe").Length -ne (Get-Item "$dir\antigravity.exe").Length) { throw "hardlink not in place" }
```

Record the audited version so the gate can refuse a silently updated CLI:

```powershell
New-Item -ItemType Directory -Force -Path "$env:LOCALAPPDATA\agy-login-state" | Out-Null
Set-Content "$env:LOCALAPPDATA\agy-login-state\audited-version.txt" $version -Encoding ASCII
```

## 3. Authentication — the part that bites

`agy acp --login` is interactive: it prints an `accounts.google.com` URL, then
reads an authorization code from stdin. A non-TTY shell gives it EOF and it exits
with `login cancelled: no authorization code was entered`.

Run it in an **interactive `cmd.exe`** (keep stdin attached to that terminal).
Run this in `cmd`, not PowerShell — PowerShell will try to parse `acp` as its own
token:

```bat
"%LOCALAPPDATA%\agy\bin\agy.exe" acp --login > "%USERPROFILE%\Desktop\agy-login.txt" 2>&1
```

The redirect matters: the URL is ~850 chars and console copy truncates it,
producing a Google `400 malformed request`. Read the URL from the file, open it in
the dedicated browser, then paste the single-use code **back into that same cmd
window**. The prompt is not visible because of the redirect — that is expected.

Do **not** script the code submission. A garbled synthetic input burns the code.

### 3.1 Where the credential actually lands

Despite what some engine hints say (`~/.gemini/antigravity-acp/acp_token.json`),
1.5.21 keeps its state under `~/.gemini/antigravity-cli/`:

```
~/.gemini/antigravity-cli/cache/acp-auth-state.json   {"methodId":"oauth-personal"}
~/.gemini/antigravity-cli/log/acp-login-*.log         "token acquired, expiry=..."
```

The token itself is in the Windows credential store (keyring), refreshed
automatically (`ChainedAuth: authenticated via keyring`). Success looks like:

```
consumerOAuth: token acquired, expiry=...
consumerOAuth: authenticated successfully as <account>
```

A missing `antigravity-acp/acp_token.json` is **not** a failed login.

## 4. Model ids: what the CLI says vs what DS Bot accepts

`agy models` lists `gemini-4-neon-high`, `gemini-4-carbon-medium`, ... 20 entries.
DS Bot exposes them **without the effort suffix**:

```
local-antigravity/gemini-4-neon
local-antigravity/gemini-4-carbon
local-antigravity/gemini-4-hydrogen
local-antigravity/gemini-pro-orchestrator-neon
local-antigravity/gemini-pro-orchestrator
local-antigravity/gemini-pro-orchestrator-argon
local-antigravity/claude-opus-5-5
local-antigravity/claude-sonnet-5-5
```

`create_bot` with `local-antigravity/gemini-4-neon-high` fails with
`Model ... is not available` and prints the accepted list. The effort level is
picked inside the session (log: `Switching model ... to: Gemini 4 Neon (High)`).

## 5. Create the bot

From the Main Bot (or the UI), after the model list is confirmed:

1. `list_bot_models` → confirm a `local-antigravity/<model>` entry exists.
   This call itself probes the CLI (it runs `agy models` and may open a session),
   so it is a Google request: with a cold account, do it once.
2. `create_bot` with explicit `name`, `role`, `instructions`, `model`, `work_dir`.
   Put the safety rules in `instructions` — they are the only thing the bot reads
   every turn:
   - no Google login / re-auth;
   - no edits to the proxy config or the system proxy switch;
   - no touching `~/.gemini/antigravity-cli` or `~/.gemini/antigravity-acp`;
   - ≤3 live sessions, one bounded task at a time, no unattended loops;
   - `invalid_account` / `403` / `429` = stop and report, never retry.
3. Smoke test in the bot's **own** chat: a bounded read-only task, then verify the
   reply plus the ACP log line (`session/prompt`, `streamGenerateContent`).

## 6. Concurrency and quota hygiene

- Keep **≤3 live ACP sessions**, counting probes and manual logins.
- The current engine sets `cwdPerProcess: true`, so sessions are spawned per
  working directory and **a worker may be reused** by later turns. Do not infer
  the session count from the number of bot names, and do not infer it from the
  number of `agy.exe` processes either — record ACP sessions and processes
  together.
- The account is a personal consumer OAuth session, not an API key: treat it like
  a person with a few windows open, not a request pool.
- No batch fan-out, no cron loops, no long unattended runs.
- `invalid_account` / `403` / `429` / any auth error is a terminal state for the
  whole integration: stop, report, do not retry, do not switch accounts.

## 7. Known DS Bot issue (2026-12)

On this machine, `delegate_work` to a bot on a `local-*` ACP engine returned:

```
Error: Cannot read properties of null (reading 'baseRoute')
```

In one earlier call the prompt nevertheless reached the CLI; in a later call the
CLI log showed **no** prompt at all. So the error is not proof of delivery in
either direction.

Operational rule: never re-dispatch because you saw this error. Check the target's
own chat and `~/.gemini/antigravity-cli/log/acp-server-*.log` for a `session/prompt`
line that matches this specific task and time; if there is none, deliver the task
by hand (the user can paste it into the bot's chat).

## 8. Observability cheat sheet

| What | Where |
|---|---|
| ACP session, model switch, prompt | `~/.gemini/antigravity-cli/log/acp-server-*.log` |
| Login flow and token acquisition | `~/.gemini/antigravity-cli/log/acp-login-*.log` |
| Per-connection routing decision | `%APPDATA%\mihomo-party\logs\core-<date>.log` |
| Engine discovery | model list shows `local-antigravity/default` |

The routing log proves **policy and node selection**, not geography:

```
... --> daily-cloudcode-pa.googleapis.com:443 match ProcessName(agy.exe) using AGY-TW[TW ...]
```

A node labelled `TW` can still egress elsewhere (README §6). Region acceptance
therefore needs the README's real-egress check for that node, tied to this
connection chain — the group name alone is not proof.

## 9. The one-shot gate

`scripts/agy-login-gate.ps1` (read-only, fail-closed) and
`scripts/agy-login-budget.ps1` (atomic claim; closable only when the credential
really exists) are shipped with this repo. Design notes worth copying:

- Claim **before** the login process starts. A failed, timed-out or unknown
  attempt stays `consumed`; only a verified credential closes it clean.
- Keep operational scripts ASCII and put state on an ASCII path. Windows
  PowerShell 5.1 reads a BOM-less script in the system's active ANSI code page
  (GBK on this machine). With non-ASCII source text, paths silently corrupt,
  `Test-Path` returns false, and the "one attempt" lock quietly does nothing.
  Save such scripts as UTF-8 **with BOM**, or keep the source ASCII.
- A zero-violation routing result with zero samples is not a pass.
