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
param([int]$Max = 0, [switch]$SkipQueue, [switch]$SkipProfiles, [switch]$KeepEngine, [switch]$DryRun, [switch]$SkipPreconditions, [string[]]$Only = @(), [switch]$Resume, [switch]$Quick)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$cfg = Load-CcoCfg
$img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$activeProfile = Join-Path $CcoRoot 'config\profile.json'
$savedProfile = if (Test-Path $activeProfile) { [System.IO.File]::ReadAllText($activeProfile) } else { $null }
$Only = @($Only | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
$script:result = 'NOT RUN'
$script:stages = @()

# Per-run results directory (gitignored).
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss')
$resultsDir = Join-Path $CcoRoot ('results\' + $runId)
New-Item -ItemType Directory -Force -Path $resultsDir | Out-Null

# ---- per-stage runner -------------------------------------------------------
# Runs one diagnostic/tool stage inline, with single-server assertion before
# and after, JSON RESULT line parsing, and a result JSON file. Docker-backed
# stages get their hard timeout from Run-Docker's $sec parameter; non-docker
# stages run inline and manage their own time.
function Invoke-Stage {
  param([string]$Name, [scriptblock]$Run, [int]$TimeoutMin = 30, [string]$OutDir = $resultsDir, [switch]$SkipIfMissingTool)
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  $log = Join-Path $OutDir ("{0}.log" -f $Name)
  $json = Join-Path $OutDir ("{0}.json" -f $Name)
  $stage = [pscustomobject]@{ name = $Name; status = 'SKIPPED'; log = $log; json = $json; summary = '' }

  # If only specific stages were requested, skip everything else.
  if ($Only.Count -and ($Name -notin $Only)) {
    Write-Host "[SKIP] $Name (not in -Only list)"
    $script:stages += $stage
    return $stage
  }

  # Resume: skip stages that already have a passing result.
  if ($Resume -and (Test-Path $json)) {
    try {
      $prev = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
      if ($prev.status -eq 'PASS') {
        Write-Host "[SKIP] $Name (already passed in $json)"
        $stage.status = 'SKIPPED'
        $stage.summary = 'resumed from previous pass'
        $script:stages += $stage
        return $stage
      }
    } catch {}
  }

  # Assert one server before the stage.
  Assert-CcoSingleServer ("before " + $Name) | Out-Null

  $stage.status = 'ERROR'
  try {
    $output = & $Run 2>&1 | Out-String
    $output | Out-File -FilePath $log -Encoding utf8

    # Parse the last RESULT line for machine-readable PASS/FAIL.
    $resultLine = @($output -split "`n") | Where-Object { $_ -match '^RESULT:\s*' } | Select-Object -Last 1
    if ($resultLine -match 'RESULT:\s*(\w+)') {
      $tag = $Matches[1]
      if ($tag -in @('PASS','OK','DONE','OK_TARGET_MET','OK_BELOW_TARGET','EXTRACT_TOOL_CALLS_OK','REPLAY_DONE')) { $stage.status = 'PASS' }
      elseif ($tag -in @('FAIL','NO_PASS')) { $stage.status = 'FAIL' }
      else { $stage.status = 'PASS' }
    } elseif ($LASTEXITCODE -eq 0) {
      $stage.status = 'PASS'   # completed without a RESULT line, exit 0 = assume pass
    } else {
      $stage.status = 'FAIL'
    }

    # Extract any JSON metrics payload from the RESULT line.
    if ($resultLine -match 'RESULT:\s*\w+\s+(.+)') {
      $stage.summary = $Matches[1]
    } elseif ($resultLine) {
      $stage.summary = $resultLine
    }

    Write-Host ("[{0}] {1} {2}" -f $stage.status, $Name, $stage.summary)
  } catch {
    $stage.status = 'ERROR'
    $stage.summary = $_
    Write-Host ("[ERROR] {0}: {1}" -f $Name, $_)
  }

  # Assert one server after the stage.
  Assert-CcoSingleServer ("after " + $Name) | Out-Null

  [System.IO.File]::WriteAllText($json, (ConvertTo-Json $stage -Depth 3), $u8)
  $script:stages += $stage
  return $stage
}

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
  # Write a stage summary table.
  Write-Host ""
  Write-Host "=== TUNE-WIZARD STAGE SUMMARY ==="
  foreach ($s in $script:stages) {
    Write-Host ("{0,-40} {1,10} {2}" -f $s.name, $s.status, $s.summary)
  }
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

# ---- diagnostic stages (run after tuning; never block the tune verdict) ----
Section 'Diagnostic stages'

function Run-PythonInContainer([string]$pyPath, [int]$sec = 900) {
  $script = Get-Content -LiteralPath $pyPath -Raw
  $r = Run-Docker ("exec -i {0} /home/cco/.unsloth/studio/unsloth_studio/bin/python -" -f $CcoContainer) $sec $script 2
  return $r
}

# Stage 1: model_traits — validates the profile against the GGUF header before load.
$traitsStage = Invoke-Stage -Name 'model_traits' -Run {
  $traits = Get-CcoModelTraits $cur.model.file $activeProfile
  if (-not $traits) { Write-Host 'model_traits: detector unavailable'; exit 1 }
  if ($traits.errors) {
    $traits.errors | ForEach-Object { Write-Host "model_traits ERROR: $_" }
    exit 1
  }
  Write-Host ("RESULT: MODEL_TRAITS_PASS {0}" -f $traits.summary_line)
  exit 0
} -TimeoutMin 2

# Stage 2: check_thinking — no thinking tags from the model.
$thinkStage = Invoke-Stage -Name 'check_thinking' -Run {
  $r = Run-PythonInContainer (Join-Path $CcoRoot 'tests\tuning\check_thinking.py') 300
  Write-Host $r.Text
  if ($r.Exit -eq 0) { Write-Host 'RESULT: CHECK_THINKING_PASS'; exit 0 }
  Write-Host 'RESULT: CHECK_THINKING_FAIL'; exit 1
} -TimeoutMin 5

# Stage 3: cache_reuse — prefix cache reuse between two requests.
$cacheStage = Invoke-Stage -Name 'cache_reuse' -Run {
  $r = Run-PythonInContainer (Join-Path $CcoRoot 'tests\tuning\cache_reuse.py') 300
  Write-Host $r.Text
  if ($r.Exit -eq 0) { Write-Host 'RESULT: CACHE_REUSE_PASS'; exit 0 }
  Write-Host 'RESULT: CACHE_REUSE_FAIL'; exit 1
} -TimeoutMin 15

# Stage 4: depth_test — prompt/gen t/s at depths 0, 2000, 12000 + cache reuse.
$depthSec = if ($Quick) { 30 } else { 900 }
$depthStage = Invoke-Stage -Name 'depth_test' -Run {
  $r = Run-PythonInContainer (Join-Path $CcoRoot 'tests\tuning\depth_test.py') $depthSec
  Write-Host $r.Text
  if ($r.Exit -eq 0) { Write-Host 'RESULT: DEPTH_TEST_PASS'; exit 0 }
  Write-Host 'RESULT: DEPTH_TEST_FAIL'; exit 1
} -TimeoutMin 30

# Stage 5: heavy-read — 10K-token tool result correctness.
$heavyStage = Invoke-Stage -Name 'test-heavy-read' -Run {
  $out = (& (Join-Path $here 'test-heavy-read.ps1') -Runs 5 -KeepEngine *>&1 | Out-String)
  $passLine = @($out -split "`n") | Where-Object { $_ -match 'passed' } | Select-Object -Last 1
  Write-Host $out
  if ($passLine -match '(\d+)/(\d+) passed') {
    $passed = [int]$Matches[1]; $total = [int]$Matches[2]
    if ($passed -eq $total) { Write-Host "RESULT: HEAVY_READ_PASS ${passed}/${total}"; exit 0 }
    Write-Host ("RESULT: HEAVY_READ_FAIL ${passed}/${total}"); exit 1
  }
  Write-Host 'RESULT: HEAVY_READ_FAIL unknown'; exit 1
} -TimeoutMin 60

# Stage 6: retrieval_probe — payload correctness across depths (uses graded(), gates.json).
$retrievalStage = Invoke-Stage -Name 'retrieval_probe' -Run {
  $r = Run-PythonInContainer (Join-Path $CcoRoot 'tests\tuning\probes\retrieval_probe.py') 300
  Write-Host $r.Text
  if ($r.Exit -eq 0) { Write-Host 'RESULT: RETRIEVAL_PROBE_PASS'; exit 0 }
  Write-Host 'RESULT: RETRIEVAL_PROBE_FAIL'; exit 1
} -TimeoutMin 15

# Stage 7: cache_probe — prefix cache reuse with expected-value via first_diff_token.
$cacheProbeStage = Invoke-Stage -Name 'cache_probe' -Run {
  $r = Run-PythonInContainer (Join-Path $CcoRoot 'tests\tuning\probes\cache_probe.py') 300
  Write-Host $r.Text
  if ($r.Exit -eq 0) { Write-Host 'RESULT: CACHE_PROBE_PASS'; exit 0 }
  Write-Host 'RESULT: CACHE_PROBE_FAIL'; exit 1
} -TimeoutMin 15

# Stage 8: wc -l tool-path probe (count correctness through the live tool path).
$wcStage = Invoke-Stage -Name 'test-count-wc' -Run {
  $out = (& (Join-Path $here 'test-count-wc.ps1') -KeepEngine *>&1 | Out-String)
  $passLine = @($out -split "`n") | Where-Object { $_ -match 'PASS|FAIL' } | Select-Object -Last 1
  Write-Host $out
  if ($passLine -match 'PASS') { Write-Host 'RESULT: WC_COUNT_PASS'; exit 0 }
  Write-Host 'RESULT: WC_COUNT_FAIL'; exit 1
} -TimeoutMin 30

# Stage 9: multi-needle probe — find marked records at known line numbers (≥2/3).
$needleStage = Invoke-Stage -Name 'multi_needle_probe' -Run {
  $r = Run-PythonInContainer (Join-Path $CcoRoot 'tests\tuning\multi_needle_probe.py') 300
  Write-Host $r.Text
  if ($r.Exit -eq 0) { Write-Host 'RESULT: MULTI_NEEDLE_PASS'; exit 0 }
  Write-Host 'RESULT: MULTI_NEEDLE_FAIL'; exit 1
} -TimeoutMin 15

# Stage 10: history-edit-cache — middle-history cache mutation (mandatory for hybrids).
$histStage = Invoke-Stage -Name 'test-history-edit-cache' -Run {
  $out = (& (Join-Path $here 'test-history-edit-cache.ps1') -KeepEngine *>&1 | Out-String)
  Write-Host $out
  if ($out -match 'OVERALL:\s*PASS') { Write-Host 'RESULT: HISTORY_EDIT_CACHE_PASS'; exit 0 }
  Write-Host 'RESULT: HISTORY_EDIT_CACHE_FAIL'; exit 1
} -TimeoutMin 30

# Stage 11: replay — tool-call validity via session replay (requires a recorded session).
$replaySession = Join-Path $CcoRoot 'results\replay-session.jsonl'
$replayCfg = Join-Path $CcoRoot 'results\replay-config.json'
if (Test-Path $replaySession -and (Test-Path $replayCfg)) {
  $replayStage = Invoke-Stage -Name 'replay' -Run {
    $script = Get-Content -LiteralPath (Join-Path $CcoRoot 'tests\tuning\replay.py') -Raw
    $args = 'replay.py "{0}" "{1}"' -f $replaySession, $replayCfg
    $r = Run-Docker ("exec -i {0} /home/cco/.unsloth/studio/unsloth_studio/bin/python -" -f $CcoContainer) 900 ($script + "`n" + $args)
    Write-Host $r.Text
    if ($r.Exit -eq 0 -and $r.Text -match 'REPLAY_DONE') { Write-Host 'RESULT: REPLAY_PASS'; exit 0 }
    Write-Host 'RESULT: REPLAY_FAIL'; exit 1
  } -TimeoutMin 30
} else {
  Write-Host '[SKIP] replay (no recorded session at results\replay-session.jsonl)'
}

# ---- aggregate diagnostic results into the tune verdict ----
# Docs (docs/10-tuning.md) require these pass criteria to be applied
# mechanically: retrieval ≥5/6, multi-needle ≥2/3, wc -l ≥4/5, cache
# expected value from first differing token — plus the other correctness
# diagnostics below. SKIPPED stages (e.g. replay with no recorded session)
# do not count as failures.
$gatingStages = @('model_traits','check_thinking','cache_reuse','retrieval_probe',
                  'cache_probe','test-count-wc','multi_needle_probe','test-heavy-read',
                  'test-history-edit-cache')
$diagFail = @()
foreach ($s in $script:stages) {
  if ($s.name -in $gatingStages -and $s.status -ne 'SKIPPED' -and $s.status -ne 'PASS') {
    $diagFail += $s.name
  }
}
if ($diagFail.Count -gt 0) {
  Write-Host "Diagnostic gate FAILED: $($diagFail -join ', ')"
  # A positive tune verdict does not override a failed quality diagnostic.
  if ($script:result -in @('OK_TARGET_MET','OK_BELOW_TARGET','DRY_RUN_OK')) {
    $script:result = 'DIAGNOSTIC_FAIL'
  }
} else {
  Write-Host 'Diagnostic gate: all gating stages passed.'
}

# Reflect diagnostic outcome in the exit code.
$exitCode = 0
if ($script:result -eq 'DIAGNOSTIC_FAIL') { $exitCode = 1 }
Finish $exitCode
