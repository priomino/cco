# test-env-passthrough.ps1 (v3) - do LLAMA_ARG_* and UNSLOTH_CPU_THREADS reach llama-server through Unsloth, and which survive?
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\test-env-passthrough.ps1 [-Only threads8,broad] [-SkipSourceScan]
# Scenarios: baseline, llama, unsloth, threads8, broad. Each starts the engine image in a throwaway container on a temporary internal network.
param([string[]]$Only = @('threads8', 'broad'), [switch]$SkipSourceScan)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
Start-Transcript -Path (Join-Path $here 'test-env-passthrough-report.txt') -Force | Out-Null
$net = 'cco_envtest'; $cn = 'cco-envtest'
$script:done = 0
$script:out = @{}
$scenarios = [ordered]@{
  baseline = @()
  llama    = @('LLAMA_ARG_THREADS=7', 'LLAMA_ARG_BATCH=1536', 'LLAMA_ARG_UBATCH=384', 'LLAMA_ARG_CACHE_TYPE_K=q8_0', 'LLAMA_ARG_CACHE_TYPE_V=q8_0', 'LLAMA_ARG_N_PARALLEL=3')
  unsloth  = @('UNSLOTH_CPU_THREADS=6')
  threads8 = @('UNSLOTH_CPU_THREADS=8')
  broad    = @('LLAMA_ARG_THREADS=5', 'LLAMA_ARG_N_PARALLEL=3', 'LLAMA_ARG_CTX_SIZE=16384', 'LLAMA_ARG_FLASH_ATTN=off', 'LLAMA_ARG_CACHE_RAM=777', 'LLAMA_ARG_CTX_CHECKPOINTS=5', 'LLAMA_ARG_CACHE_REUSE=64', 'LLAMA_ARG_THREADS_HTTP=3', 'LLAMA_ARG_DEFRAG_THOLD=0.3')
}
function Finish([int]$code) {
  Run-Docker "rm -f $cn" 60 $null 2 | Out-Null
  Run-Docker "network rm $net" 30 $null 2 | Out-Null
  Write-Host ""
  Write-Host "RESULT: ENVTEST_SCENARIOS_DONE=$script:done EXIT=$code"
  Write-Host "=== TEST-ENV-PASSTHROUGH COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}

Section 'Preconditions'
[void](Ensure-CcoEnv)
Write-Host "Host memory: $(Mem)"
$cfg = Load-CcoCfg
$img  = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$file = if ($cfg['CCO_MODEL_FILE']) { $cfg['CCO_MODEL_FILE'] } else { 'Qwen2.5-7B-Instruct-Q4_K_M.gguf' }
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { Write-Host 'Docker is not answering.'; Finish 2 }
$x = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cpu" 20 $null 2
if ($x.Exit -ne 0) { Write-Host "Image ${img}:cpu not found; run install.ps1 first."; Finish 3 }

if (-not $SkipSourceScan) {
  Section 'Static scan of Unsloth code (no engine started)'
  $scan = Run-Docker "run --rm -i --network none ${img}:cpu bash -s" 120 ((Get-Content (Join-Path $CcoRoot 'tests\params\inspect-unsloth-source.sh') -Raw) -replace "`r`n", "`n") 2
  Write-Host $scan.Text
}

Section 'llama-server help excerpts (from build\params\llama-server.help)'
$hp = Join-Path $CcoRoot 'build\params\llama-server.help'
if (Test-Path $hp) {
  foreach ($p in '--spec-type', '--poll ', '--prio ', '--cpu-mask ', '--cache-ram', '--threads-batch', '--cache-type-k ') {
    $m = Select-String -Path $hp -SimpleMatch $p -Context 0, 5 | Select-Object -First 1
    if ($m) { Write-Host "[$p]"; Write-Host $m.Line.Trim(); $m.Context.PostContext | ForEach-Object { Write-Host ('    ' + $_.Trim()) } } else { Write-Host "[$p] not found" }
  }
} else { Write-Host 'build\params\llama-server.help missing; run inventory-params.ps1 first.' }

Write-Host 'Making sure the normal stack is down (memory) ...'
& (Join-Path $here 'down.ps1') | Out-Null
Run-Docker "rm -f $cn" 60 $null 2 | Out-Null
Run-Docker "network rm $net" 30 $null 2 | Out-Null
$x = Run-Docker "network create --internal --label com.claude-code-offline.project=cco $net" 30 $null 2
if ($x.Exit -ne 0) { Write-Host "Could not create the temporary network: $($x.Text)"; Finish 1 }
$inspect = (Get-Content (Join-Path $CcoRoot 'tests\params\inspect-llama.sh') -Raw) -replace "`r`n", "`n"

function Run-Scenario([string]$name, [string[]]$extraEnv) {
  Section "Scenario: $name"
  Write-Host ("extra environment: " + $(if ($extraEnv.Count) { $extraEnv -join ' ' } else { '(none)' }))
  Run-Docker "rm -f $cn" 60 $null 2 | Out-Null
  $envFile = Join-Path $env:TEMP ('cco-envtest-' + [guid]::NewGuid().ToString('N') + '.env')
  $pw = (Load-CcoCfg)['CCO_STUDIO_PASSWORD']
  $lines = @('PATH=/home/cco/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
    'HF_HUB_DISABLE_TELEMETRY=1', 'UNSLOTH_STUDIO_DISABLE_PUBLIC_CHECK=1', 'UNSLOTH_HELPER_MODEL_DISABLE=1',
    'UNSLOTH_DISABLE_UPDATE_CHECK=1', 'UNSLOTH_DISABLE_STATISTICS=1', "UNSLOTH_STUDIO_PASSWORD=$pw") + $extraEnv
  [System.IO.File]::WriteAllText($envFile, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  $runArgs = "run -d --name $cn --user 1000:1000 --network $net --label com.claude-code-offline.project=cco --env-file `"$envFile`" -v cco_models:/models:ro ${img}:cpu unsloth run -hf /models/$file --context-length 32768 --parallel 1 --host 0.0.0.0 --port 8888 --api-only --disable-tools --speculative-type off --temperature 0.7"
  $r = $null
  try { $r = Run-Docker $runArgs 60 $null 2 } finally { Remove-Item -LiteralPath $envFile -Force -ErrorAction SilentlyContinue }
  if ($r.Exit -ne 0) { Write-Host "Could not start the container (exit $($r.Exit)):"; Write-Host $r.Text; return }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $loaded = $false
  while ($sw.Elapsed.TotalSeconds -lt 300) {
    $st = (Run-Docker "inspect -f `"{{.State.Status}}`" $cn" 20 $null 2).Text.Trim()
    if ($st -ne 'running') { Write-Host "container state: $st"; break }
    $lg = (Run-Docker "logs --tail 300 $cn" 60 $null 2).Text
    if ($lg -match 'Loaded GGUF model via llama-server') { $loaded = $true; break }
    Start-Sleep -Seconds 8
  }
  if (-not $loaded) {
    Write-Host 'The model did not load.'
    Write-Host ((Run-Docker "inspect -f `"exit={{.State.ExitCode}} oom={{.State.OOMKilled}} status={{.State.Status}}`" $cn" 20 $null 2).Text.Trim())
    Write-Host 'last 40 log lines:'
    Write-Host ((Run-Docker "logs --tail 40 $cn" 30 $null 2).Text -replace 'sk-unsloth-[A-Za-z0-9_\-]+', '<key>')
    Run-Docker "rm -f $cn" 60 $null 2 | Out-Null
    return
  }
  Write-Host "Model loaded after about $([int]$sw.Elapsed.TotalSeconds) s."
  $ins = Run-Docker "exec -i $cn bash -s" 60 $inspect 1
  Write-Host (($ins.Text -split "`n" | Where-Object { $_ -notmatch '^ARGS:' }) -join "`n")
  $script:out[$name] = $ins.Text
  Run-Docker "rm -f $cn" 60 $null 2 | Out-Null
  $script:done++
}

foreach ($name in $Only) {
  if (-not $scenarios.Contains($name)) { Write-Host "Unknown scenario '$name' (known: $($scenarios.Keys -join ', '))"; continue }
  Run-Scenario $name $scenarios[$name]
}

Section 'Verdicts'
function Has($t, [string]$pat) { return [bool]($t -and ($t -match $pat)) }
$t8 = $script:out['threads8']
if ($t8) { Write-Host "UNSLOTH_CPU_THREADS=8 gives threads = 8 in the log: $(Has $t8 'n_threads\s*=\s*8')   (OMP_NUM_THREADS=8 visible: $(Has $t8 'OMP_NUM_THREADS=8'))" }
$bd = $script:out['broad']
if ($bd) {
  Write-Host 'LLAMA_ARG_* variables that reached the llama-server process (set: THREADS, N_PARALLEL, CTX_SIZE, FLASH_ATTN, CACHE_RAM, CTX_CHECKPOINTS, CACHE_REUSE, THREADS_HTTP, DEFRAG_THOLD):'
  ($bd -split "`n" | Where-Object { $_ -match '^\s+LLAMA_ARG_' }) | ForEach-Object { Write-Host $_ }
}
if ($script:done -ge 1) { Finish 0 } else { Finish 1 }