# Dedicated login browser: making the consent flow take the pinned route

Companion to README §6.1. These are field notes from pushing a Google OAuth
consent flow through a pinned region, including the traps that each cost an
attempt.

> Every step below obeys README §0: one destructive action per confirmation,
> backup before edit, `mihomo -t` validation before load, blast radius stated,
> alternative channel confirmed.

---

## 1. Why a dedicated browser at all

The login page is the one step where the **browser**, not the pinned app, is the
client. It must obey the same region rules the app obeys. Two things break that by
default:

1. Some browser UDP/443 (QUIC) connections on this machine carried no host
   information usable by the target-domain rules and ended on the catch-all
   `MATCH`, so they left from the real location. Root cause is not proven here —
   Mihomo does support QUIC sniffing, so check `sniffer`, DNS mapping and the
   connection metadata before concluding "protocol cannot be matched".
2. The daily profile carries `Alt-Svc: h3` caches and cookies from everyday
   browsing, so it is both "already on QUIC" and "not a clean session".

A dedicated profile with QUIC disabled is a **local, reversible measure** that
sidesteps both; it is not a general fix for §6.1.

## 2. Launcher

```bat
@echo off
set "PROFILE=%LOCALAPPDATA%\agy-login-state\browser-profile"
set "CHROME=C:\Program Files\Google\Chrome\Application\chrome.exe"
if not exist "%PROFILE%" mkdir "%PROFILE%"
start "" "%CHROME%" --disable-quic --user-data-dir="%PROFILE%" ^
  --no-first-run --no-default-browser-check --new-window %*
```

**Verify the window you will actually use**, not "some Chrome process". In that
window open `chrome://version` and check both:

- *Command Line* contains `--disable-quic` and your `--user-data-dir` value;
- *Profile Path* lies inside that directory.

If a process with the same profile was already running, the new launch may hand
off to it and drop the flags — close it and relaunch.

## 3. Trap: the CLI opens the default browser for you

`agy acp --login` opens the URL in the **system default browser**. On this machine
that is Edge, which has QUIC on — the auto-opened window is exactly the wrong
client. Observed consequence: the flow proceeded in Edge while the dedicated
window stayed blank.

Rules that follow:

- Close the auto-opened window. Do not "continue in it".
- Never click the URL from Notepad either: clicking uses the default browser
  again. **Copy the URL** and paste it into the dedicated window's address bar.
- Keep the terminal that is waiting for the code. The code belongs to *that*
  process, not to the browser.

## 4. Trap: rules edited, core not reloaded

Editing the overlay does not change the running core. Symptom: the page keeps
failing with the *old* routing while the file already contains the new rule.

Order of operations (each step separately confirmed, per README §0):

1. Back up the overlay **and** the generated config; state the expected downtime
   (<30 s) and put the rollback command in the same message.
2. Validate before loading: `mihomo -t -f <cfg> -d <dir>`.
3. Reload — only after explicit authorization for *that* step, and only with an
   alternative channel confirmed (the agent may be talking over this very link).
4. Prove the **running core** has the rule — the file's mtime proves nothing:
   query the controller, e.g. `GET /rules` and look for
   `DOMAIN-SUFFIX,... ,AGY-TW` **in the expected order** (before the catch-all).
   Record the wall-clock time of that confirmation.
5. Only then press F5 in the dedicated window.

A refresh re-uses existing connections. If the tab still misbehaves, list the
specific stale connections and their count, let them expire, or close only those
— never mass-close.

## 5. Trap: regional redirects are different domains

With a Taiwan egress, Google redirects the sign-in flow to the **country domain**:

```
accounts.google.com.tw/accounts/SetSID?...
```

`DOMAIN-SUFFIX,google.com` does **not** match `accounts.google.com.tw` — the name
ends in `.com.tw`. Result: `match Match -> DIRECT -> i/o timeout`, and the user
sees `ERR_CONNECTION_CLOSED` right after two-factor.

The same class of miss happens on Google's YouTube cookie step:
`accounts.youtube.com` (not covered by `google.com`).

Preferred fix — narrow, no public-domain quota creep:

```yaml
- DOMAIN,accounts.google.com.tw,AGY-TW
- DOMAIN,accounts.youtube.com,AGY-TW
```

Avoid the broad `DOMAIN-SUFFIX,youtube.com` unless the user explicitly accepts
routing all YouTube traffic through the paid proxy (README §5.3 keeps only
app-specific domains pinned). Apply any such change through the §0 approval flow,
not by editing the running config.

Diagnosis one-liner (proves the hole without guessing):

```powershell
Select-String -Path "$env:APPDATA\mihomo-party\logs\core-$(Get-Date -Format yyyy-MM-dd).log" `
  -Pattern 'accounts\.google\.com\.tw' | Select-Object -Last 5
```

Expected after the fix:

```
--> accounts.google.com.tw:443 match DomainSuffix/Domain(accounts.google.com.tw) using AGY-TW[TW ...]
```

## 6. Verification loop that actually proves something

Do not trust "the page loaded". Run this **after** the load confirmation from §4
step 4, and only over connections created after that timestamp:

```powershell
$since = [datetime]'<yyyy-mm-ddTHH:mm:ss>'      # time recorded in §4 step 4
$log   = "$env:APPDATA\mihomo-party\logs\core-$(Get-Date -Format yyyy-MM-dd).log"
$rows  = Get-Content $log -Tail 5000 | Where-Object {
  $_ -match 'time="([0-9T:\-\+\.]+)"' -and [datetime]::Parse($matches[1]) -ge $since -and
  $_ -match 'google\.com|googleapis\.com|antigravity\.google|gstatic\.com'
}
$tw  = @($rows | Where-Object { $_ -match 'using AGY-TW\[TW' })
$bad = @($rows | Where-Object { $_ -notmatch 'using AGY-TW\[TW' })
"pinned: $($tw.Count)   elsewhere: $($bad.Count)"
$bad | Select-Object -Last 10
```

Pass requires **both**: at least one connection from this login (not a zero
sample), and zero that left through another group. Then, separately, run the
README §6 real-egress check for the selected node — a `AGY-TW[TW ...]` label is
policy evidence, not geography.

Finally, the success artefact: the CLI prints
`authenticated successfully as <account>` and writes its state under
`~/.gemini/antigravity-cli/`.

## 7. What not to do

- Do not disable TUN or the system proxy "to test" (README §0 rule 5).
- Do not add a global `REJECT` for UDP/443 without asking: it changes behaviour
  for every app (HTTP/3, games, casting). Prefer the dedicated browser.
- Do not retry the consent flow to "see if it works now". One code, one attempt;
  a failed flow is a decision point for the human.
- Do not fix a region error by switching Google accounts.
