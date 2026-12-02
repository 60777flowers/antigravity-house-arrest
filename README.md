# antigravity-house-arrest

> **This README is written for an AI agent, not for a human.**
> If you are a human, jump to [Human summary](#human-summary).

You are asked to make a region-locked application work, or to fix "it says my location is not eligible even though I have a proxy". Read this file completely before touching anything.

---

## 0. STOP — read this before running any command

This repo operates on the **network stack**. If you break it, the human loses connectivity — and in all likelihood loses **you** too, because you are talking to them over that same network. They would then have to repair it by hand, with no assistant, while staring at a pile of half-finished AI work.

Treat every command below as if it could lock both of you out.

### Hard rules

1. **Never replace whole config sections.** No rewriting of `rules:` or `proxy-groups:` arrays. Edit only the lines you need. A bulk rewrite silently deletes the subscription's own rules and has already caused a real outage. If a change touches more than ~5 lines, show a diff and ask first.
2. **Never hot-reload or restart the core on your own.** `PUT /configs?force=true`, restarting the client, or toggling TUN all drop live connections. Ask first, state the expected downtime (<30 s), and put the rollback command in the same message.
3. **Back up, validate, then load.** Copy the file, run `mihomo -t -f <cfg> -d <dir>`, and only then apply. Never apply an unvalidated config.
4. **Prefer read-only diagnosis.** `/configs`, `/rules`, `/proxies`, `/connections` and the app log answer most questions. Most problems are solved without writing a single byte.
5. **Never disable TUN or the system proxy "to test".** That is exactly the switch that removes the user's proxy path.
6. **Never run bulk connection operations** ("close all connections", "delete all", mass `DELETE /connections`). Close at most the specific stale connections you can name, and say how many.
7. **If a change is not required by the acceptance criteria, do not make it.** Curiosity is not a reason to touch a live network config.
8. **State the blast radius before acting**: "drops existing connections for ~N seconds", "affects only browser process X", "read-only". If you cannot state it, you do not understand the change well enough to run it.
9. **One action, one confirmation.** "Yes, you may edit the config" does **not** mean "yes, you may hot-reload / switch mode / toggle the proxy / restart the core". Ask for each destructive step separately, and never bundle them.
10. **`-Check` is the only read-only entry point** (GET only). `-Shot` writes a PNG and still builds the UI; the panel itself is a **control surface** that can flip TUN, switch nodes and rewrite the system proxy. Never run the panel and call it "just a check".
11. **Before any risky step, confirm an alternative channel exists** (phone hotspot, mobile tethering, a second machine). If the agent is running over the same link it is about to modify, say so out loud.
12. **Re-binding the overlay is a user-initiated action, never a background one.** After a subscription re-import the `override` reference silently resets; the fix is a single explicit button press (or one command), with a backup. Do **not** add a watcher, a scheduled job, or any loop that "keeps the reference correct" — a script chasing the config is how you get an unrecoverable state during an outage. If the network is already broken, the human must be able to re-apply the binding by hand.

### Rollback kit — memorise before editing

```powershell
# 1) restore the runtime config
Copy-Item "$env:APPDATA\mihomo-party\work\config.yaml.bak-<stamp>" `
          "$env:APPDATA\mihomo-party\work\config.yaml" -Force

# 2) restore the overlay (the durable source of truth)
Copy-Item "$env:APPDATA\mihomo-party\override\agy-pin.yaml.bak-<stamp>" `
          "$env:APPDATA\mihomo-party\override\agy-pin.yaml" -Force

# 3) DO NOT "recover" by flipping TUN or the system proxy.
#    If the user is remote and depends on this proxy, that can cut them off
#    completely - including cutting you off. A wedged core means: stop, report,
#    and let a human who is physically present decide.
```

If you have no timestamped backup, you are not ready to edit.

---

## 1. What this repo does

Pins **every** network flow of a target application to a chosen region, while forcing **all other traffic to DIRECT** so it costs no proxy quota.

It exists because application-level proxying is insufficient:

| Client inside the target app | Reads `HTTPS_PROXY` / system proxy | Result |
|---|---|---|
| auth / token refresh | yes | proxied |
| **model calls / quota / feature flags** | **no** | dials out directly → leaks real egress region |

No environment variable can fix a client whose `http.Transport` has `Proxy = nil`. Only **TUN** (network-layer capture) can.

## 2. Symptoms this fixes

Diagnose from the app's log first. Windows path:

```
%APPDATA%\<AppName>\logs\language_server.log
```

Look for:

```
PERMISSION_DENIED (code 403): Your location is not eligible for this service at this time. Detected location: XX
reason: LOCATION_NOT_ELIGIBLE   error_number: 1008
```

If you see `Detected location: XX`, the app is **not** leaving through your intended region. Do not attempt account-level workarounds first; fix the egress path.

## 3. Preconditions — verify, do not assume

Run these and confirm before proceeding:

```powershell
# a) Clash Party / mihomo present and running
Get-Process mihomo -ErrorAction SilentlyContinue | Select-Object Id, Path

# b) mihomo control pipe reachable (name varies; enumerate, never hardcode)
[System.IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -match 'mihomo' }

# c) TUN capable (Wintun/Meta adapter exists after enabling)
Get-NetAdapter | Where-Object { $_.InterfaceDescription -match 'Meta Tunnel|wintun' }

# d) target app install path
Test-Path "$env:LOCALAPPDATA\Programs\antigravity\Antigravity.exe"

# e) target app's process names (do not guess)
Get-Process | Where-Object { $_.Name -match 'Antigravity|language_server' } | Select-Object Id, Name
```

If (b) fails, the core is not running or is running elevated without a readable command line — enumerate `.\.\pipe\` instead of parsing the command line. This is the normal case on Windows because the core runs as SYSTEM.

## 4. Decisions to obtain from the user

Ask explicitly; do not default silently:

1. **Target region** — country/region whose nodes are eligible (e.g. `TW`, `JP`, `SG`, `US`). Confirm against the product's published availability list.
2. **Target application** — default `Google Antigravity` (`Antigravity.exe` + `language_server.exe`).
3. **Quota policy** — default: only the target app may consume proxy quota; everything else DIRECT.
4. **Whether to install the tray panel and autostart** — default **no**. The panel can flip TUN and rewrite the system proxy on its own (TUN self-heal), so installing it is a behaviour change, not a UI nicety. Get an explicit opt-in.

## 5. Procedure

### 5.1 Locate the client config root

```powershell
$root = "$env:APPDATA\mihomo-party"      # Clash Party
Test-Path "$root\override", "$root\work\config.yaml"
```

Key files and their roles — **this is the part most agents get wrong**:

| File | Role | Safe to edit by hand? |
|---|---|---|
| `override\<id>.yaml` | your overlay (groups + rules) | **yes** — source of truth |
| `override.yaml` | registry of overlay items | yes, schema below |
| `profile.yaml` | per-subscription settings incl. `override: [id]` | yes |
| `mihomo.yaml` | **core template** — `ipv6`, `profile.store-selected`, `find-process-mode`, `tun` | yes, but app-managed |
| `local-config.yaml` | UI-managed state; **not** authoritative for the above keys | avoid |
| `work\config.yaml` | generated runtime config | edit + hot-reload only, or let app regenerate |

Overlay priority is **lower** than the app's own settings. Consequences:

- `ipv6` / `profile.store-selected` **must** go into `mihomo.yaml`, not the overlay.
- `proxy-groups+` / `+rules` **do** work from the overlay.

### 5.2 Register the overlay

`override.yaml`:

```yaml
items:
  - id: agy-pin
    name: App region pin
    type: local
    ext: yaml
```

`profile.yaml` — add the id to the **current** subscription item:

```yaml
items:
  - id: <current-id>
    # ...
    override:
      - agy-pin
current: <current-id>
```

> Re-importing a subscription creates a **new id** and silently drops this reference. After any re-import, re-check that `override` still contains the id.

The shipped panel has a **one-click fix** for exactly this: the bottom-right button reads `覆写引用：已绑定` or `覆写引用：未绑定（点击修复）`. Clicking it:

- reads `profile.yaml`, finds the `current` subscription, and checks whether the overlay id is referenced;
- if missing, backs up `profile.yaml` and inserts the reference;
- **never** restarts the client, never hot-reloads, never touches the core — it only edits the file and tells you to reload when convenient.

`agy-panel.ps1 -Check` prints the same state as a `[OK]` / `[WARN]` line, so a scheduled check can catch it too. Re-binding stays a deliberate human action: no watcher, no auto-chase.

### 5.3 Write the overlay

Copy `examples/agy-axis.example.yaml` to `%APPDATA%\mihomo-party\override\agy-pin.yaml` and replace:

| Placeholder | Replace with |
|---|---|
| `filter: "(?i)TW"` | target region keyword matching node names |
| `<YOUR_LOCALAPPDATA>` | `C:\Users\<user>\AppData\Local` (mihomo does **not** expand env vars in rules) |

Rule order matters and must be exactly:

1. `PROCESS-NAME` × 2 (both app processes)
2. `PROCESS-PATH` × 2 (absolute paths — catches sidecars and renamed helpers)
3. `DOMAIN-SUFFIX` × 5 (app-specific endpoints only)
4. ad-block rulesets
5. `GEOIP,LAN` / `RULE-SET,cncidr` / `GEOIP,CN` → DIRECT
6. `MATCH,<OTHERS-SELECTOR>`

**Never** put public Google domains (`oauth2`, `play`, `www.googleapis.com`, `lh3.googleusercontent.com`, `gstatic`, `fonts.*`) into the pinned group: those rules carry no process constraint, so every other app touching them would be billed.

### 5.4 Harden the core template

Edit `%APPDATA%\mihomo-party\mihomo.yaml`:

```yaml
ipv6: false                 # kills future AAAA bypass when the host gains IPv6
find-process-mode: always   # reliable process matching for TUN-captured flows
profile:
  store-selected: false     # do not persist a manual node pick; url-test re-picks the best on every start
```

`store-selected: false` is what prevents the classic failure "pinned node silently died, group stayed on it".

> **Where these keys actually come from.** In Clash Party the generator reads the `general:` module of `local-config.yaml`; `mihomo.yaml` is regenerated from it and will happily revert your hand edits (observed: `find-process-mode` snapped back to `strict` after a client restart). Put durable values in **both** places, or better: change them once in `local-config.yaml` and let the client regenerate. Verify after the next restart — a value that survives one restart but not two is not persisted.

### 5.5 Enable TUN

TUN requires elevation. Either the user toggles **TUN / 虚拟网卡** in the client UI (one UAC prompt), or restart the client elevated.

Without TUN the target app's non-proxy-aware clients will bypass every rule. Verify afterwards:

```powershell
Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Sort-Object RouteMetric |
  Select-Object InterfaceAlias, NextHop, RouteMetric
```

Expected: a `Mihomo` (or similar) interface with metric lower than the physical NIC.

### 5.6 Apply and verify

Reload, then assert state through the control pipe. `GET /configs`, `/rules`, `/proxies`, `/connections` are read-only and safe.

```powershell
# after: PUT /configs?force=true {"path":"<abs path to config>"}   (only if hot-reloading)
# expected assertions
/configs  : tun.enable=true ; ipv6=false ; find-process-mode=always
/rules    : rules[0].type=ProcessName ; rules[0].payload=Antigravity.exe ; rules[0].proxy=<PINNED GROUP>
            first Match rule -> <OTHERS GROUP>
/proxies  : <PINNED GROUP>.fixed = ''            # empty == auto-pick, not pinned
            <OTHERS GROUP>.now   = DIRECT
```

Then run the shipped self-check and **require it to pass**:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-guard.ps1
```

Its last section reads real connections. If it reports "chain unverified" (no active connection), you must have the user send one message in the app, then re-run.

Pass criteria — all of:

- `tun.enable=true`, TUN adapter `Up`
- `ipv6=false`, `find-process-mode=always`
- `<PINNED GROUP>.fixed` is empty
- `<OTHERS GROUP>.now == DIRECT`
- at least one live connection from the app's process with chain containing the pinned group
- **0** app connections outside the pinned group
- app log has no new `Detected location` / `error_number 1008`

### 5.7 Optional: tray panel + autostart

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-panel.ps1
```

Panel features: live TUN/mode/node status, switch pinned node, release others to quota, **verify binding** (counts connections that are NOT on the pinned group), node watchdog (switches only after 2 consecutive bad cycles, pauses 10 min after a manual pick).

Autostart: drop a shortcut with `-Minimized` into `shell:startup` — but only with the user's opt-in, and tell them it can enable TUN automatically. `-Check` is the safe scheduled-task entry (GET-only, exit code = failure count). `-Shot` is **not** read-only: it saves a PNG wherever you point it and still runs the refresh path.

## 6. Failure modes and the fix

| Symptom | Root cause | Fix |
|---|---|---|
| `Detected location: HK` but proxy configured | some clients ignore proxy env | enable TUN |
| Works, then randomly breaks | `url-test` group stuck on a dead node (`fixed`) | `profile.store-selected: false` |
| Overlay silently ignored after subscription update | new subscription id, `override: []` reset | re-add id to `profile.yaml` |
| `ipv6`/`store-selected` in overlay has no effect | overlay priority is lower than app settings | put them in `mihomo.yaml` |
| Other apps suddenly burn quota | public domains routed to pinned group | keep only app-specific domains |
| Users' whole-machine traffic proxied | global mode selected | stay in rule mode; global mode bypasses all rules |
| Node name says `TW` but egress is elsewhere | mislabeled node | verify egress with an IP-geo service per node |
| **Browser reaches Google from the wrong region even though rules look right** | **QUIC / HTTP-3** — see 6.1 | needs an explicit decision; do not fix silently |
| Rules changed but old traffic still uses the old path | HTTP/2 keep-alive connections predate the change | close only those specific connections, or let them expire; do not mass-delete |

### 6.1 Known unresolved: browser QUIC bypasses domain rules

**Symptom.** `/connections` shows the browser's Google traffic as `network=udp` with `rule=Match` → `DIRECT`, while curl (TCP) on the same host matches the domain rule and goes to the pinned group. In practice: Google pages (Google One, payments, Gemini) report the wrong region, but an **incognito** window works.

**Why.** Chromium caches `Alt-Svc: h3` per profile after the first visit and then speaks QUIC. QUIC is encrypted end-to-end, so the SNI is not visible and `DOMAIN-SUFFIX` rules cannot match. A fresh incognito profile has no `Alt-Svc` cache, starts on TCP/TLS, matches the rule, and gets the right region. Process rules do not help either, because the process is the browser, not the target app.

**Candidate fixes (documented only — do NOT apply without explicit user consent):**

1. Reject browser UDP/443 so it falls back to TCP:
   ```yaml
   - AND,((NETWORK,udp),(DST-PORT,443),(PROCESS-NAME,msedge.exe)),REJECT
   - AND,((NETWORK,udp),(DST-PORT,443),(PROCESS-NAME,chrome.exe)),REJECT
   ```
   Cost: those browsers lose HTTP/3 (slightly slower first connect on some sites). Reversible by deleting two lines.
2. Launch the browser with `--disable-quic`. Working recipe, launcher and the traps
   (the CLI auto-opens the *default* browser; clicking a link does too; rules need a
   core reload before F5): `docs/dedicated-login-browser.md`.
3. Accept it: the target app itself is unaffected because it is matched by **process**, not by protocol.

**Do not** solve this by disabling TUN, switching to global mode, or rewriting the rule list.

## 7. Do not

- Do not commit `profile.yaml`, `config.yaml`, subscription URLs, node credentials. They contain tokens.
- Do not trust node names — verify the real egress country.
- Do not use global mode; it bypasses process rules and will leak the target app.
- Do not assume `localhost` bypass when injecting `--proxy-server`; pass an explicit bypass list.
- Do not "fix" a 1008 error by switching accounts before verifying the egress path.
- Do not mass-delete connections, mass-restart the core, or toggle TUN to "see what happens".
- Do not apply the QUIC workaround in 6.1 on someone's machine without asking; it changes browser behaviour.
- Do not leave the user with a config you have not validated with `mihomo -t`.

## 8. Files

| Path | Purpose |
|---|---|
| `scripts/agy-panel.ps1` | WinForms tray panel + `-Check` / `-Shot` |
| `scripts/agy-guard.ps1` | CLI self-check, 5 sections, prints real chains |
| `scripts/agy-login-gate.ps1` | read-only fail-closed pre-flight for a one-shot `agy acp --login` |
| `scripts/agy-login-budget.ps1` | atomic one-shot login budget; closable only on a verified credential |
| `examples/agy-axis.example.yaml` | overlay template |
| `docs/dedicated-login-browser.md` | forcing the OAuth consent flow onto the pinned route (QUIC, reload, `.com.tw`) |
| `docs/ds-bot-acp-integration.md` | turning `agy acp` into DS Bot team members (discovery, auth, model ids, known bugs) |

## 9. Turn it into DS Bot team members (`agy acp`)

The pinned app can also be driven headlessly: `agy acp` is the official Agent
Client Protocol stdio server, and DS Bot has a built-in `antigravity` engine that
spawns it as a child process. One account can back two or three bots (e.g. Gemini
4 Neon + Carbon) without any reverse proxy and without moving the credential.

Short version:

- Binary at `%LOCALAPPDATA%\agy\bin\agy.exe` (the official zip ships
  `antigravity.exe`; hardlink it, do not copy 248 MB).
- `agy acp --login` is interactive — run it in a real terminal, redirect its
  output to a file (the URL is ~850 chars and console copy truncates it), and let
  the human paste the single-use code. Never script that paste.
- Credentials land in `~/.gemini/antigravity-cli/` + the Windows keyring, **not**
  in `~/.gemini/antigravity-acp/acp_token.json`; the latter being absent is not a
  failure.
- DS Bot model ids drop the effort suffix: `local-antigravity/gemini-4-neon`, not
  `...-neon-high`.
- Keep ≤3 live sessions; treat an `invalid_account` / `403` / `429` as terminal.
- Known DS Bot issue: `delegate_work` to a `local-*` bot may error with
  `Cannot read properties of null (reading 'baseRoute')`, and delivery is **not**
  guaranteed (observed both ways). Never re-dispatch because of that error —
  check the bot's own chat and the CLI log for a matching `session/prompt`.

Full runbook, model table, observability map, and the shipped one-shot login gate
(`scripts/agy-login-gate.ps1`, `scripts/agy-login-budget.ps1`):
`docs/ds-bot-acp-integration.md`. Region acceptance there still defers to the real
egress check in §6 — a `TW` group label is policy evidence, not geography.

## Human summary

Google Antigravity refuses to work in unsupported regions — and part of its backend ignores your proxy, so it leaks your real location. This repo hijacks it at the network layer (TUN), pins it to a region by process **and** domain rules, and lets everything else go direct so your proxy quota is spent only where it matters. There is a small tray panel to check the real connection chain and to release other apps when you need them proxied.

MIT licensed. Use at your own risk; regional restrictions are the vendor's policy, not a security control.
