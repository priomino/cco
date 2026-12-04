# tune-candidate.ps1 (v2) - test ONE candidate main model: download, speed through the API, quality gate, delete.
# Usage (normal PowerShell window, internet needed):
#   powershell -ExecutionPolicy Bypass -File .\tune-candidate.ps1 -Repo unsloth/Qwen3-4B-Instruct-2507-GGUF -File Qwen3-4B-Instruct-2507-Q4_K_M.gguf [-Variants base,tb12,ngram_simple] [-SkipSpeed] [-SkipGate] [-Keep]
# config\.env is switched to the candidate right after the download (so the engine never loads the main model for it) and always restored.
# The candidate file is deleted from the model volume at the end (also after errors) unless -Keep is given.
param(
  [Parameter(Mandatory = $true)][string]$Repo,
  [Parameter(Mandatory = $true)][string]$File,
  [string[]]$Variants = @('base', 'tb12', 'kv8_ctx16', 'ngram_simple'),
  [switch]$SkipSpeed, [switch]$SkipGate, [switch]$Keep
)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
Start-Transcript -Path (Join-Path $here 'tune-candidate-report.txt') -Force | Out-Null
$env:CCO_NO_PROFILE = '1'
$Variants = @($Variants | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
$u8 = New-Object System.Text.UTF8Encoding($false)
$cfg = Load-CcoCfg
$img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$origFile = if ($cfg['CCO_MODEL_FILE']) { $cfg['CCO_MODEL_FILE'] } else { 'Qwen2.5-7B-Instruct-Q4_K_M.gguf' }
$ctx = if ($cfg['CCO_ENGINE_CONTEXT']) { $cfg['CCO_ENGINE_CONTEXT'] } else { '32768' }
$py = '/home/cco/.unsloth/studio/unsloth_studio/bin/python'
$envBackup = $null
$status = 'NOT RUN'
$speed = New-Object System.Collections.ArrayList
$gate = [ordered]@{ conformance_exit = $null; semantic_rate = $null; file_exit = $null; file_seconds = $null }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$deleted = $false
$downloaded = $false
function Docker-Ok { $x = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 2; return (-not $x.TimedOut -and $x.Exit -eq 0) }
try {
  Section 'Checks'
  if (-not (Docker-Ok)) { Write-Host 'Docker is not answering.'; $status = 'DOCKER_DOWN'; throw 'stop' }
  if ($File -ieq $origFile) { Write-Host "Refusing: $File is the configured main model."; $status = 'REFUSED'; throw 'stop' }
  [void](Ensure-CcoEnv)
  Write-Host "candidate: $Repo / $File   main model (untouched): $origFile   free commit: $(Get-CcoFreeCommitGiB) GiB"
  if (-not (Wait-CcoQuietHost 35 300)) { $status = 'HOST_BUSY'; throw 'stop' }

  Section "Download $File"
  $downloaded = $true
  & (Join-Path $here 'fetch-model.ps1') -Repo $Repo -File $File | Out-Host
  if ($LASTEXITCODE -ne 0) { $status = 'DOWNLOAD_FAILED'; throw 'stop' }
  Write-Host ("VM page cache dropped: {0}" -f (Drop-CcoVmCache))

  # from here on the engine must load the candidate, not the main model
  $envBackup = [System.IO.File]::ReadAllText($CcoEnvFile)
  $escapedFile = [regex]::Escape($File)
  $newEnv = if ($envBackup -match '(?m)^\s*CCO_MODEL_FILE\s*=.*$') { [regex]::Replace($envBackup, '(?m)^\s*CCO_MODEL_FILE\s*=.*$', "CCO_MODEL_FILE=$escapedFile") } else { $envBackup.TrimEnd() + "`nCCO_MODEL_FILE=$File`n" }
  [System.IO.File]::WriteAllText($CcoEnvFile, $newEnv, $u8)
  Write-Host 'config\.env now points at the candidate (restored at the end).'

  if (-not $SkipSpeed) {
    Section "Speed through the API: $($Variants -join ', ')"
    & (Join-Path $here 'up.ps1')
    if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 4) { Write-Host 'The engine did not start.'; $status = 'ENGINE_FAILED'; throw 'stop' }
    $bench = (Get-Content (Join-Path $CcoRoot 'tests\tuning\bench_api.py') -Raw) -replace "`r`n", "`n"
    foreach ($v in $Variants) {
      if (-not (Docker-Ok)) { Write-Host 'Docker stopped answering.'; $status = 'DOCKER_DOWN'; throw 'stop' }
      Write-Host "--- variant $v --- (free commit before: $(Get-CcoFreeCommitGiB) GiB)"
      Write-Host "host before: $(Get-CcoHostSnapshot)"
      $r = Run-Docker "exec -i -e CCO_MODEL_PATH=/models/$File -e CCO_CTX=$ctx $CcoContainer $py - $v" 1800 $bench 1
      $txt = $r.Text -replace 'sk-unsloth-[A-Za-z0-9_\-]+', '<key>'
      Write-Host (($txt -split "`n" | Where-Object { $_ -notmatch '^RESULT_JSON ' }) -join "`n")
      foreach ($line in ($txt -split "`n")) {
        if ($line -match '^RESULT_JSON (.+)$') { try { [void]$speed.Add(($Matches[1] | ConvertFrom-Json)) } catch { } }
      }
      Write-Host "free commit with this variant loaded: $(Get-CcoFreeCommitGiB) GiB"
      Write-Host "host after:  $(Get-CcoHostSnapshot)"
      Start-Sleep -Seconds 10
    }
    & (Join-Path $here 'down.ps1') | Out-Null
  }

  if (-not $SkipGate) {
    Section 'Quality gate'
    $c = (& (Join-Path $here 'conformance.ps1') -Repeat 2 | Out-String)
    $gate.conformance_exit = $LASTEXITCODE
    foreach ($l in ($c -split "`n")) { if ($l -match '^(CASE |CONFORMANCE_SUMMARY|RESULT:)') { Write-Host $l.TrimEnd() } }
    if ($c -match 'semantic_rate=(\d+)%') { $gate.semantic_rate = [int]$Matches[1] }
    $f = (& (Join-Path $here 'test-file-creation.ps1') -Modes bare | Out-String)
    $gate.file_exit = $LASTEXITCODE
    foreach ($l in ($f -split "`n")) { if ($l -match '^(Files on Windows|Mode bare|RESULT:|.*prompt eval time)') { Write-Host $l.TrimEnd() } }
    if ($f -match 'Mode bare: PASS\((\d+)s\)') { $gate.file_seconds = [int]$Matches[1] }
    $status = if ($gate.conformance_exit -eq 0 -and $gate.file_exit -eq 0) { 'PASS' } else { 'FAIL_GATE' }
  } else { $status = 'SPEED_ONLY' }
}
catch { if ("$_" -ne 'stop') { Write-Host "ERROR: $_"; $status = 'ERROR' } }
finally {
  if ($null -ne $envBackup) { [System.IO.File]::WriteAllText($CcoEnvFile, $envBackup, $u8); Write-Host 'config\.env restored.' }
  if (Docker-Ok) { & (Join-Path $here 'down.ps1') | Out-Null }
  if (Docker-Ok) {
    $dropped = Drop-CcoVmCache; Write-Host "VM page cache dropped after stop: $dropped"
    Write-Host "Pruning unused Docker objects to reclaim disk space..."
    $p = Run-Docker 'system prune -f' 60 $null 2
    Write-Host $p.Text
    Write-Host "Letting WSL reclaim memory before next candidate..."
    Start-Sleep -Seconds 20
  }
  if (-not $Keep -and $downloaded) {
    $rm = Run-Docker "run --rm --user 0:0 -v cco_models:/models ${img}:cpu rm -f /models/$File /models/$File.part" 120 $null 2
    $ls = Run-Docker "run --rm -v cco_models:/models:ro ${img}:cpu ls /models" 60 $null 2
    if ($rm.Exit -ne 0 -or $ls.Exit -ne 0) {
      $deleted = $false
      Write-Host "NOT DELETED: Docker did not answer. The file may still be in the model volume. When Docker works again run:"
      Write-Host "  docker run --rm --user 0:0 -v cco_models:/models ${img}:cpu rm -f /models/$File /models/$File.part"
    } else {
      $deleted = ($ls.Text -notmatch [regex]::Escape($File))
      Write-Host "Candidate deleted from the model volume: $deleted. Files now in the volume: $(($ls.Text.Trim() -split '\s+') -join ', ')"
    }
  } elseif ($Keep) { Write-Host 'Candidate kept (-Keep).' }
}

$dir = Join-Path $CcoRoot 'build\tuning'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$rec = [ordered]@{ date = (Get-Date -Format 's'); repo = $Repo; file = $File; status = $status; seconds = [int]$sw.Elapsed.TotalSeconds; gate = $gate; speed = @($speed); deleted = $deleted }
[System.IO.File]::AppendAllText((Join-Path $dir 'results.jsonl'), (($rec | ConvertTo-Json -Depth 6 -Compress) + "`n"), $u8)

Write-Host ""
Write-Host "=== SUMMARY for $File ==="
if ($speed.Count) {
  Write-Host ("{0,-13} {1,-8} {2,12} {3,10} {4,10}  {5}" -f 'variant', 'threads', 'story-prompt', 'story-gen', 'copy-gen', 'check')
  foreach ($x in $speed) {
    if ($x.error) { Write-Host ("{0,-13} ERROR: {1}" -f $x.variant, $x.error) }
    else { Write-Host ("{0,-13} {1,-8} {2,12} {3,10} {4,10}  {5}" -f $x.variant, "$($x.applied.threads)/$($x.applied.threads_batch)", $x.story_prompt_tps, $x.story_gen_tps, $x.copy_gen_tps, $x.check) }
  }
}
Write-Host ("gate: conformance exit {0}, semantic rate {1}%, file-creation exit {2}, bare task {3} s (the 7B model took 87 to 95 s)" -f $gate.conformance_exit, $gate.semantic_rate, $gate.file_exit, $gate.file_seconds)
Write-Host "RESULT: CANDIDATE_RESULT=$status DELETED=$deleted TOTAL_SECONDS=$([int]$sw.Elapsed.TotalSeconds)"
Write-Host "=== TUNE-CANDIDATE COMPLETE ==="
try { Stop-Transcript | Out-Null } catch {}
if ($status -eq 'PASS' -or $status -eq 'SPEED_ONLY') { exit 0 } else { exit 1 }