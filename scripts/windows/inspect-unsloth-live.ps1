# inspect-unsloth-live.ps1 - Step 34: flag catalog, status and load-request builder from a running engine.
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\inspect-unsloth-live.ps1
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
Start-Transcript -Path (Join-Path $here 'inspect-unsloth-live-report.txt') -Force | Out-Null
$script:ok = $false
function Finish([int]$code) {
  & (Join-Path $here 'down.ps1') | Out-Null
  Write-Host ""
  Write-Host "RESULT: LIVE_SCAN=$(if ($script:ok) { 'OK' } else { 'INCOMPLETE' }) EXIT=$code"
  Write-Host "=== INSPECT-UNSLOTH-LIVE COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}
Section 'Engine'
& (Join-Path $here 'up.ps1')
if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 4) { Write-Host 'The engine did not start.'; Finish 1 }
Section 'Live inspection (inside the engine container)'
$sc = (Get-Content (Join-Path $CcoRoot 'tests\params\inspect-unsloth-live.sh') -Raw) -replace "`r`n", "`n"
$r = Run-Docker "exec -i $CcoContainer bash -s" 180 $sc 1
$txt = $r.Text -replace 'sk-unsloth-[A-Za-z0-9_\-]+', '<key>'
Write-Host $txt
$dir = Join-Path $CcoRoot 'build\params'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
[System.IO.File]::WriteAllText((Join-Path $dir 'unsloth-live.txt'), $txt, (New-Object System.Text.UTF8Encoding($false)))
$script:ok = [bool]($txt -match 'LIVE_SCAN_DONE')
if ($script:ok) { Finish 0 } else { Finish 1 }