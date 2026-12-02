# agy-login-gate.ps1 - fail-closed pre-flight for a ONE-SHOT `agy acp --login`.
#
# ASCII only on purpose: Windows PowerShell 5.1 reads BOM-less scripts in the active
# ANSI code page, and non-ASCII source text silently corrupts paths (a corrupted
# Test-Path returns false, which turns a "gate" into a no-op).
#
# Exit 0 = safe to attempt one login. Exit 1 = do not attempt.
# READ ONLY: no network, no Google request.
param(
  [string]$StateDir = (Join-Path $env:LOCALAPPDATA 'agy-login-state'),
  [string]$CliPath  = (Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'),
  [int]$LogWindowMinutes = 30
)
$ErrorActionPreference = 'Stop'
$fail = New-Object System.Collections.Generic.List[string]
$ok   = New-Object System.Collections.Generic.List[string]

# 0. one-shot budget: once claimed, it stays consumed until a verified success
$budget = Join-Path $StateDir 'login-budget.json'
if (Test-Path $budget) {
  try { $b = Get-Content $budget -Raw | ConvertFrom-Json } catch { $b = $null }
  if ($null -eq $b) { $fail.Add("budget unreadable; treat as consumed: $budget") }
  elseif ($b.status -ne 'closed_clean') { $fail.Add("budget consumed (status=$($b.status) at=$($b.at))") }
  else { $ok.Add("budget: closed_clean") }
} else { $ok.Add("budget: unclaimed") }

# 1. core config must be loaded and carry the exact rules, ordered before the catch-all
$cfg = Join-Path $env:APPDATA 'mihomo-party\work\config.yaml'
if (-not (Test-Path $cfg)) { $fail.Add("core config missing: $cfg") }
else {
  $mode = $null
  foreach ($l in Get-Content $cfg) {
    if ($l -match '^\s*mode\s*:\s*(.*)$') { $mode = (($matches[1] -split '#', 2)[0]).Trim().Trim('"').Trim("'"); break }
  }
  if ($mode -eq 'rule') { $ok.Add("mode: rule") } else { $fail.Add("mode is '$mode'; need exactly 'rule'") }

  $tun = $false; $inTun = $false
  foreach ($l in Get-Content $cfg) {
    if ($l -match '^tun:\s*$') { $inTun = $true; continue }
    if ($inTun -and $l -match '^\S') { $inTun = $false }
    if ($inTun -and $l -match '^\s+enable:\s*true') { $tun = $true }
  }
  if ($tun) { $ok.Add("tun: enabled") } else { $fail.Add("tun not enabled; process rules never see the CLI") }

  $need = @(
    'DOMAIN-SUFFIX,antigravity.google,AGY-TW',
    'DOMAIN-SUFFIX,google.com,AGY-TW',
    'DOMAIN-SUFFIX,googleapis.com,AGY-TW',
    'PROCESS-NAME,agy.exe,AGY-TW'
  )
  $idx = @{}
  $lines = Get-Content $cfg
  for ($i = 0; $i -lt $lines.Count; $i++) {
    $t = ($lines[$i] -split '#', 2)[0].Trim()
    if ($t -like '- *') { $t = $t.Substring(2).Trim() }
    if ($t -and -not $idx.ContainsKey($t)) { $idx[$t] = $i }
  }
  foreach ($n in $need) {
    if ($idx.ContainsKey($n)) { $ok.Add("rule: $n (line $($idx[$n] + 1))") }
    else { $fail.Add("missing exact rule: $n") }
  }
  if ($idx.ContainsKey($need[0])) {
    foreach ($k in $idx.Keys) {
      if ($k -like 'MATCH,*' -and $idx[$k] -lt $idx[$need[0]]) { $fail.Add("catch-all MATCH precedes the antigravity rule") }
    }
  }
  $ok.Add("note: this reads the generated file; confirm the RUNNING core loaded it (GET /rules on the controller)")
}

# 2. CLI present where DS Bot looks, at a version that was audited
if ((Test-Path $CliPath -PathType Leaf)) { $ok.Add("cli: $CliPath") } else { $fail.Add("cli missing: $CliPath") }
$verFile = Join-Path $StateDir 'audited-version.txt'
if (Test-Path $verFile) { $ok.Add("audited version: $((Get-Content $verFile -Raw).Trim())") }
else { $fail.Add("no audited version on record: $verFile") }

# 3. no credential yet (never re-login over a live session)
$tok = Join-Path $env:USERPROFILE '.gemini\antigravity-acp\acp_token.json'
$st2 = Join-Path $env:USERPROFILE '.gemini\antigravity-cli\cache\acp-auth-state.json'
if ((Test-Path $tok) -or (Test-Path $st2)) { $fail.Add("auth state already present; do not log in again") }
else { $ok.Add("no existing auth state") }

# 4. no stale waiting process
$stale = @(Get-Process -Name agy -ErrorAction SilentlyContinue)
if ($stale.Count -gt 0) { $fail.Add("agy already running (pid $($stale.Id -join ','))") } else { $ok.Add("no agy process") }

# 5. routing: any pinned-domain connection that left through another group blocks this run
$log = Join-Path $env:APPDATA ("mihomo-party\logs\core-" + (Get-Date -Format yyyy-MM-dd) + ".log")
if (-not (Test-Path $log)) { $fail.Add("core log missing: $log") }
else {
  $cut = (Get-Date).AddMinutes(-$LogWindowMinutes)
  $bad = @(); $tw = @()
  foreach ($l in (Get-Content $log -Tail 5000)) {
    if ($l -notmatch 'time="([0-9T:\-\+\.]+)"') { continue }
    try { $t = [datetime]::Parse($matches[1]) } catch { continue }
    if ($t -lt $cut) { continue }
    if ($l -notmatch 'google\.com|googleapis\.com|antigravity\.google|gstatic\.com') { continue }
    if ($l -match 'using AGY-TW\[TW') { $tw += $l } elseif ($l -match 'using ') { $bad += $l }
  }
  if ($tw.Count -gt 0) { $ok.Add("pinned-group evidence: $($tw.Count) connection(s)") } else { $ok.Add("no pinned-domain traffic in window; the consent request itself must be checked") }
  if ($bad.Count -gt 0) {
    $fail.Add("$($bad.Count) pinned-domain connection(s) left through another group; newest:")
    $fail.Add("  " + (($bad[-1] -replace '^.*msg="', '') -replace '"$', ''))
    $fail.Add("  note: a zero-violation result with zero samples is NOT a pass; open the target URL and re-check")
  }
}

"--- OK ---"; $ok | ForEach-Object { "  $_" }
if ($fail.Count -gt 0) { "--- BLOCKED ---"; $fail | ForEach-Object { "  $_" }; exit 1 }
"SAFE TO ATTEMPT ONE LOGIN"
