# agy-login-budget.ps1 - one-shot budget for `agy acp --login`.
#
# ASCII only: see agy-login-gate.ps1 for why BOM-less non-ASCII breaks PowerShell 5.1.
#
#   -Action claim        atomic create; a second claim is refused
#   -Action close-clean  only when a credential really exists on disk
#   -Action status       print the current record
#
# A claim stays `consumed` for every outcome except a verified clean success, so a
# failed attempt can never be silently retried.
param(
  [ValidateSet('claim', 'close-clean', 'status')][string]$Action = 'status',
  [string]$StateDir = (Join-Path $env:LOCALAPPDATA 'agy-login-state')
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null }
$budget = Join-Path $StateDir 'login-budget.json'
$tok = Join-Path $env:USERPROFILE '.gemini\antigravity-acp\acp_token.json'
$st2 = Join-Path $env:USERPROFILE '.gemini\antigravity-cli\cache\acp-auth-state.json'

switch ($Action) {
  'status' {
    if (-not (Test-Path $budget)) { "budget: unclaimed"; exit 0 }
    Get-Content $budget -Raw; exit 0
  }
  'claim' {
    if (Test-Path $budget) { "REFUSED: budget already exists"; Get-Content $budget -Raw; exit 1 }
    $rec = [ordered]@{
      attempt = 1
      status  = 'consumed'
      at      = (Get-Date).ToString('o')
      note    = 'claimed before agy acp --login; stays consumed unless closed cleanly'
    }
    try {
      $fs = [System.IO.File]::Open($budget, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
      $bytes = [Text.Encoding]::UTF8.GetBytes(($rec | ConvertTo-Json -Compress))
      $fs.Write($bytes, 0, $bytes.Length); $fs.Flush(); $fs.Close()
    } catch { "REFUSED: atomic claim failed: $($_.Exception.Message)"; exit 1 }
    if (-not (Test-Path $budget)) { "REFUSED: claim file not written"; exit 1 }
    "claimed: one login attempt authorised"; exit 0
  }
  'close-clean' {
    if (-not (Test-Path $budget)) { "REFUSED: nothing to close"; exit 1 }
    if (-not ((Test-Path $tok) -or (Test-Path $st2))) { "REFUSED: no auth state on disk; a failed attempt cannot be closed clean"; exit 1 }
    $rec = [ordered]@{
      attempt = 1
      status  = 'closed_clean'
      at      = (Get-Date).ToString('o')
      note    = 'login succeeded; auth state verified present'
    }
    Set-Content -Path $budget -Value ($rec | ConvertTo-Json -Compress) -Encoding UTF8
    "budget closed clean"; exit 0
  }
}
