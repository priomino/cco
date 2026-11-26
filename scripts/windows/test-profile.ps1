# test-profile.ps1 - the real bare file-creation task with and without the active engine profile.
# Usage (normal PowerShell window, quiet host, charger in): powershell -ExecutionPolicy Bypass -File .\test-profile.ps1
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$p = Get-CcoProfile
if (-not $p) { 'There is no active profile; run profile-use.ps1 -Name <profile> first.'; exit 3 }
"Active profile: $($p.name) (model $($p.model.file), context $($p.context))"
if (-not (Wait-CcoQuietHost 35 300)) { exit 4 }
"host: $(Get-CcoHostSnapshot)"
$res = @{}
foreach ($mode in 'with profile', 'without profile') {
  Write-Host ""
  Write-Host "=== Bare file-creation task, $mode ==="
  if ($mode -eq 'with profile') { Remove-Item Env:CCO_NO_PROFILE -ErrorAction SilentlyContinue } else { $env:CCO_NO_PROFILE = '1' }
  $out = (& (Join-Path $here 'test-file-creation.ps1') -Modes bare *>&1 | Out-String -Width 4096)
  Remove-Item Env:CCO_NO_PROFILE -ErrorAction SilentlyContinue
  foreach ($l in ($out -split "`n")) { if ($l -match '^(Applying engine profile|PROFILE_APPLIED|The profile could not|Files on Windows|Mode bare|.*prompt eval time)') { Write-Host $l.TrimEnd() } }
  $res[$mode] = if ($out -match 'Mode bare: PASS\((\d+)s\)') { [int]$Matches[1] } else { -1 }
}
Write-Host ""
Write-Host "=== RESULT (seconds for the same task; the 7B model took 87 to 95 s) ==="
Write-Host ("with profile:    {0}" -f $res['with profile'])
Write-Host ("without profile: {0}" -f $res['without profile'])
Write-Host "RESULT: PROFILE_TEST=$(if ($res['with profile'] -gt 0 -and $res['without profile'] -gt 0) { 'DONE' } else { 'FAILED' })"
if ($res['with profile'] -gt 0 -and $res['without profile'] -gt 0) { exit 0 } else { exit 1 }