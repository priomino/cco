# tune-profiles.ps1 - measure the REAL bare file-creation task per engine profile (same model, no downloads).
# Usage (normal PowerShell window, quiet host, charger in): powershell -ExecutionPolicy Bypass -File .\tune-profiles.ps1 [-Runs 2] [-Only x-tb12,none]
# Entries: "none" (no profile) and every config\profiles\experiments\*.json. The active profile is saved and restored.
param([int]$Runs = 2, [string[]]$Only = @())
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$Only = @($Only | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
$expDir = Join-Path $CcoRoot 'config\profiles\experiments'
$active = Join-Path $CcoRoot 'config\profile.json'
$cur = Get-CcoProfile
if (-not $cur) { 'Activate a profile first (profile-use.ps1 -Name ...): it sets the model in config\.env.'; exit 3 }
$saved = [System.IO.File]::ReadAllText($active)
$entries = @('none') + @(Get-ChildItem $expDir -Filter *.json | Sort-Object Name | ForEach-Object { $_.BaseName })
if ($Only.Count) { $entries = @($entries | Where-Object { $Only -contains $_ }) }
$rows = New-Object System.Collections.ArrayList
try {
  if (-not (Wait-CcoQuietHost 35 300)) { Write-Host 'The host is busy; stopping.'; throw 'stop' }
  Write-Host "host: $(Get-CcoHostSnapshot)"
  foreach ($e in $entries) {
    Write-Host ""
    Write-Host "=== $e ($Runs runs) ==="
    if ($e -eq 'none') { $env:CCO_NO_PROFILE = '1' }
    else {
      Remove-Item Env:CCO_NO_PROFILE -ErrorAction SilentlyContinue
      $txt = [System.IO.File]::ReadAllText((Join-Path $expDir "$e.json"))
      if ($txt -notmatch [regex]::Escape($cur.model.file)) { Write-Host "WARNING: $e uses a different model than the one in config\.env; skipped."; continue }
      [System.IO.File]::WriteAllText($active, $txt, $u8)
    }
    $times = @(); $pre = @()
    for ($r = 1; $r -le $Runs; $r++) {
      if (-not (Wait-CcoQuietHost 35 120)) { Write-Host 'host busy; run skipped'; continue }
      $out = (& (Join-Path $here 'test-file-creation.ps1') -Modes bare *>&1 | Out-String -Width 4096)
      $secs = if ($out -match 'Mode bare: PASS\((\d+)s\)') { [int]$Matches[1] } else { -1 }
      $m = [regex]::Match($out, 'task 0 \| prompt eval time =\s*[\d.]+ ms /\s*(\d+) tokens \(\s*[\d.]+ ms per token,\s*([\d.]+) tokens per second\)')
      $ps = if ($m.Success) { [double]::Parse($m.Groups[2].Value, [System.Globalization.CultureInfo]::InvariantCulture) } else { 0.0 }
      $ap = [regex]::Match($out, 'PROFILE_APPLIED[^\r\n]*').Value
      Write-Host ("run {0}: {1} s, first request {2} tokens/s {3}" -f $r, $secs, $ps, $(if ($ap) { '(profile applied)' } else { '' }))
      if ($secs -gt 0) { $times += $secs; if ($ps -gt 0) { $pre += $ps } }
    }
    $mean = if ($times.Count) { [math]::Round(($times | Measure-Object -Average).Average, 1) } else { -1 }
    $pm = if ($pre.Count) { [math]::Round(($pre | Measure-Object -Average).Average, 1) } else { 0 }
    [void]$rows.Add([pscustomobject]@{ entry = $e; times = ($times -join ' / '); mean = $mean; prefill = $pm })
  }
}
catch { if ("$_" -ne 'stop') { Write-Host "ERROR: $_" } }
finally {
  [System.IO.File]::WriteAllText($active, $saved, $u8)
  Remove-Item Env:CCO_NO_PROFILE -ErrorAction SilentlyContinue
  & (Join-Path $here 'down.ps1') | Out-Null
  Write-Host "Active profile restored: $((Get-CcoProfile).name)"
}
Write-Host ""
Write-Host "=== REAL TASK BY PROFILE (bare file-creation task, seconds; first-request prompt speed in tokens/s) ==="
Write-Host ("{0,-20} {1,-14} {2,8} {3,10}" -f 'profile', 'runs (s)', 'mean (s)', 'prefill')
foreach ($x in $rows) { Write-Host ("{0,-20} {1,-14} {2,8} {3,10}" -f $x.entry, $x.times, $x.mean, $x.prefill) }
$dir = Join-Path $CcoRoot 'build\tuning'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$rec = [ordered]@{ date = (Get-Date -Format 's'); model = $cur.model.file; rows = @($rows) }
[System.IO.File]::AppendAllText((Join-Path $dir 'profiles.jsonl'), (($rec | ConvertTo-Json -Depth 5 -Compress) + "`n"), $u8)
Write-Host "RESULT: PROFILE_EXPERIMENTS=$($rows.Count) EXIT=0"
exit 0