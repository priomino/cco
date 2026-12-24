# tune-wizard.ps1 - automated tuning for the beta/1.2.0 line.
#
# Runs the tuning pipeline guided by this branch's history, end to end:
#   1. Start the engine on the active model (config/profile.json).
#   2. Run tune-queue (candidate models: download, speed variants, gate, delete).
#   3. Run tune-profiles (real task per engine profile).
#   4. Run tune-report (verdict vs config/tune-target.json).
#
# Each candidate is downloaded and deleted again; the main model is untouched
# except during its own queue entry (config/.env is switched, then restored).
# Non-interactive: prints RESULT lines and exits.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File .\tune-wizard.ps1 [-Max 2] [-SkipQueue] [-SkipProfiles] [-KeepEngine] [-DryRun] [-SkipPreconditions]
param([int]$Max = 0, [switch]$SkipQueue, [switch]$SkipProfiles, [switch]$KeepEngine, [switch]$DryRun, [switch]$SkipPreconditions)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$cfg = Load-CcoCfg
$img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$activeProfile = Join-Path $CcoRoot 'config\profile.json'
$savedProfile = if (Test-Path $activeProfile) { [System.IO.File]::ReadAllText($activeProfile) } else { $null }
Start-Transcript -Path (Join-Path $here 'tune-wizard-report.txt') -Force | Out-Null
$script:result = 'NOT RUN'
function Finish([int]$code) {
  try {
    # Always restore the active profile and stop the engine (unless asked to keep it).
    if ($null -ne $savedProfile) {
      [System.IO.File]::WriteAllText($activeProfile, $savedProfile, $u8)
      Write-Host "Active profile restored: $((Get-CcoProfile).name)"
    }
    if (-not $KeepEngine) { & (Join-Path $here 'down.ps1') | Out-Null }
    if (-not $SkipPreconditions) { [void](Assert-CcoSingleServer "tune-wizard end") }
  } catch { Write-Host "Cleanup warning: $_" }
  Write-Host ""
  Write-Host ("RESULT: WIZARD_TUNE={0} EXIT={1}" -f $script:result, $code)
  Write-Host "=== TUNE-WIZARD COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}

Section 'Preconditions'
"Host memory: $(Mem)"
if (-not $SkipPreconditions) {
  $free = Get-CcoFreeCommitGiB
  if ($free -lt 8.0) {
    Write-Host "Free commit ${free} GiB is below 8 GiB; model loads are unsafe. Stop heavy apps or use -SkipPreconditions at your own risk."
    $script:result = 'LOW_MEMORY'; Finish 2
  }
  $load = (Get-CimInstance Win32_Processor | Select-Object -First 1).LoadPercentage
  if ($load -gt 35) {
    Write-Host "Host CPU load ${load}% is above 35%; benchmarks will not be valid. Close heavy apps or use -SkipPreconditions."
    $script:result = 'HOST_BUSY'; Finish 2
  }
  Write-Host "Preconditions OK: free commit ${free} GiB, CPU load ${load}%."
} else {
  Write-Host 'Preconditions skipped (-SkipPreconditions).'
}

$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { Write-Host 'Docker is not answering.'; $script:result = 'DOCKER_DOWN'; Finish 2 }
$x = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cpu" 20 $null 2
if ($x.Exit -ne 0) { Write-Host "Engine image ${img}:cpu not found; run install.ps1 first."; $script:result = 'IMAGE_MISSING'; Finish 3 }
$cur = Get-CcoProfile
if (-not $cur) { Write-Host 'No active profile (config/profile.json); run profile-use.ps1 first.'; $script:result = 'NO_PROFILE'; Finish 3 }
Write-Host "Active profile: $($cur.name) / $($cur.model.file)"
[void](Assert-CcoSingleServer "tune-wizard start")

if ($DryRun) {
  Write-Host 'Dry run complete: preconditions, images, profile all OK; no tuning steps executed.'
  $script:result = 'DRY_RUN_OK'; Finish 0
}

Section 'Tune queue (candidate models)'
if ($SkipQueue) {
  Write-Host 'Skipped (-SkipQueue).'
} else {
  $qargs = @{}
  if ($Max -gt 0) { $qargs['Max'] = $Max }
  $out = (& (Join-Path $here 'tune-queue.ps1') $qargs *>&1 | Out-String)
  $code = $LASTEXITCODE
  $log = Join-Path $CcoRoot 'build\tuning' ('tune-wizard-queue-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
  [System.IO.File]::WriteAllText($log, $out, $u8)
  $out | Where-Object { $_ -match '^=== SUMMARY|^exit code|^Queue finished|^RESULT:' } | ForEach-Object { Write-Host $_ }
  if ($code -ne 0) { Write-Host "tune-queue exited $code; see $log"; $script:result = 'QUEUE_FAILED'; Finish 1 }
  [void](Assert-CcoSingleServer "after tune-queue")
  Write-Host "tune-queue complete."
}

Section 'Real task per profile (tune-profiles)'
if ($SkipProfiles) {
  Write-Host 'Skipped (-SkipProfiles).'
} else {
  $out = (& (Join-Path $here 'tune-profiles.ps1') -Runs 2 *>&1 | Out-String)
  $code = $LASTEXITCODE
  $log = Join-Path $CcoRoot 'build\tuning' ('tune-wizard-profiles-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
  [System.IO.File]::WriteAllText($log, $out, $u8)
  $out | Where-Object { $_ -match '^=== REAL TASK|^RESULT:|^EXIT=' } | ForEach-Object { Write-Host $_ }
  if ($code -ne 0) { Write-Host "tune-profiles exited $code; see $log"; $script:result = 'PROFILES_FAILED'; Finish 1 }
  [void](Assert-CcoSingleServer "after tune-profiles")
  Write-Host "tune-profiles complete."
}

Section 'Verdict (tune-report)'
$since = (Get-Date -Format 's')
$r = (& (Join-Path $here 'tune-report.ps1') -Since $since *>&1 | Out-String)
$code = $LASTEXITCODE
$r | ForEach-Object { Write-Host $_ }
$target = 10.0
$tf = Join-Path $CcoRoot 'config\tune-target.json'
if (Test-Path $tf) { try { $tj = Get-Content $tf -Raw | ConvertFrom-Json; if ($tj.generation_tps) { $target = [double]$tj.generation_tps } } catch { } }
if ($r -match 'meets the target') { $script:result = 'OK_TARGET_MET' }
elseif ($r -match 'Best passing:') { $script:result = 'OK_BELOW_TARGET' }
elseif ($r -match 'No candidate has passed') { $script:result = 'NO_PASS' }
else { $script:result = 'NO_RESULT' }

Write-Host ""
Write-Host ("Tune target: {0} t/s (from config\tune-target.json)" -f $target)
Finish 0
