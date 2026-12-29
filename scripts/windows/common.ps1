# common.ps1 - shared helpers for scripts\windows. Dot-source it: . (Join-Path $here 'common.ps1')
$CcoRoot      = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$CcoEnvFile   = Join-Path $CcoRoot 'config\.env'
$CcoCompose   = Join-Path $CcoRoot 'docker\compose.yaml'
$CcoContainer = 'cco-engine-cpu'

function Section($t) { Write-Host ""; Write-Host "=== $t ===" }

function Run-Timeout([string]$exe, [string]$argline, [int]$sec, [string]$stdin = $null) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe; $psi.Arguments = $argline
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.RedirectStandardInput = ($null -ne $stdin)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if ($null -ne $stdin) { $p.StandardInput.Write($stdin); $p.StandardInput.Close() }
    if (-not $p.WaitForExit($sec * 1000)) {
      try { $p.Kill() } catch {}
      return [pscustomobject]@{ Exit = -1; TimedOut = $true; Secs = [int]$sw.Elapsed.TotalSeconds; Text = "TIMEOUT after ${sec}s" }
    }
    $p.WaitForExit()
    return [pscustomobject]@{ Exit = $p.ExitCode; TimedOut = $false; Secs = [int]$sw.Elapsed.TotalSeconds; Text = (($o.Result + $e.Result) -replace "`0", '') }
  } catch { return [pscustomobject]@{ Exit = -2; TimedOut = $false; Secs = 0; Text = "could not run ${exe}: $_" } }
}

function Mem {
  $o = Get-CimInstance Win32_OperatingSystem
  return ("free RAM {0:N1} GiB, free commit {1:N1} GiB" -f ($o.FreePhysicalMemory / 1MB), ($o.FreeVirtualMemory / 1MB))
}

# Runs docker.exe; retries when the Windows docker client itself crashed with a Go memory error.
function Run-Docker([string]$argline, [int]$sec, [string]$stdin = $null, [int]$tries = 4) {
  for ($i = 1; $i -le $tries; $i++) {
    $r = Run-Timeout 'docker.exe' $argline $sec $stdin
    $crashed = ($r.Text -match 'fatal error') -and ($r.Text -match 'goroutine|runtime\.')
    if (-not $crashed -or $i -eq $tries) { return $r }
    Write-Host "  (docker client crashed with a memory error; retry $i in 5 s; $(Mem))"
    Start-Sleep -Seconds 5
  }
}

function Compose([string]$sub, [int]$sec, [int]$tries = 3) {
  Run-Docker ("compose --project-directory `"$CcoRoot`" --env-file `"$CcoEnvFile`" -f `"$CcoCompose`" --profile cpu $sub") $sec $null $tries
}

function Stop-CcoEngine {
  # Claude Code containers left behind (for example by an interrupted session) keep the network "in use": remove them first.
  $left = @((Run-Docker 'ps -aq --filter name=cco-claude-' 20 $null 2).Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  foreach ($id in $left) { Write-Host "Removing leftover Claude Code container $id"; Run-Docker "rm -f $id" 30 $null 2 | Out-Null }
  Write-Host "Stopping the stack (compose down)..."
  $d = Compose 'down' 120 3
  Write-Host $d.Text
  $failed = ($d.Exit -ne 0) -or (($d.Text -match 'fatal error') -and ($d.Text -match 'goroutine|runtime\.'))
  if ($failed) {
    Write-Host 'compose down failed; removing our own container and network directly.'
    Write-Host (Run-Docker "rm -f $CcoContainer" 60 $null 4).Text
    Write-Host (Run-Docker 'network rm cco_net' 30 $null 4).Text
  }
}

# Starts the stack and waits until the model is loaded. Returns $true or $false.
function Start-CcoEngine([int]$WaitSec = 300) {
  Ensure-CcoEnv | Out-Null
  if (-not (Wait-CcoCommit 8.0 300)) { return $false }
  Compose 'down' 120 3 | Out-Null
  $r = Compose 'up -d' 180 4
  Write-Host $r.Text
  if ($r.Exit -ne 0) { Write-Host 'compose up failed'; return $false }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $WaitSec) {
    $st = (Run-Docker "inspect -f `"{{.State.Status}}`" $CcoContainer" 20).Text.Trim()
    if ($st -ne 'running') { Write-Host "container state: $st"; break }
    $logs = (Run-Docker "logs --tail 200 $CcoContainer" 60).Text
    if ($logs -match 'Loaded GGUF model via llama-server') {
      Write-Host ("Model loaded after about {0} s. ({1})" -f [int]$sw.Elapsed.TotalSeconds, (Mem))
      [void](Assert-CcoSingleServer "after engine start")
      return $true
    }
    Write-Host ("[{0,4}s] waiting for the model to load... ({1})" -f [int]$sw.Elapsed.TotalSeconds, (Mem))
    Start-Sleep -Seconds 10
  }
  Write-Host 'Model did not load. Last 60 log lines:'
  Write-Host (Run-Docker "logs --tail 60 $CcoContainer" 30).Text
  return $false
}

# Returns the engine API key (string) or $null. Never prints it.
function Get-CcoKey {
  $fileList = (Run-Docker "exec $CcoContainer sh -c `"find /home/cco -xdev -name '.cli_api_key*' 2>/dev/null`"" 30).Text.Trim()
  if (-not $fileList) { return $null }
  $first = ($fileList -split "`n")[0].Trim()
  $c = (Run-Docker "exec $CcoContainer cat $first" 20).Text.Trim()
  if ($c -match 'sk-unsloth-[A-Za-z0-9_\-]+') { return $Matches[0] }
  return $null
}

# Starts the engine only if it is not already running with the model loaded. Returns $true or $false.
function Ensure-CcoEngine([int]$WaitSec = 300) {
  $st = Run-Docker "inspect -f `"{{.State.Status}}`" $CcoContainer" 20 $null 2
  if ($st.Exit -eq 0 -and $st.Text.Trim() -eq 'running') {
    # Container is running — if the load log line rotated out (long-running engine),
    # fall back to the health check so we don't wait 300 s for nothing.
    $health = Get-CcoHealth
    if ($health -eq 'healthy') {
      Write-Host 'Engine is running and healthy.'
      [void](Assert-CcoSingleServer "after engine start")
      return $true
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $WaitSec) {
      $logs = (Run-Docker "logs --tail 5000 $CcoContainer" 90).Text
      if ($logs -match 'Loaded GGUF model via llama-server') { Write-Host 'Engine is running with the model loaded.'; return $true }
      Write-Host ("[{0,4}s] engine is running, waiting for the model to load..." -f [int]$sw.Elapsed.TotalSeconds)
      Start-Sleep -Seconds 10
    }
    Write-Host 'Engine is running but the model did not finish loading.'
    return $false
  }
  $ok = Start-CcoEngine $WaitSec
  if ($ok) {
    [void](Apply-CcoProfile)
    [void](Assert-CcoSingleServer "after profile apply")
    [void](Send-CcoWarmup)
  }
  return $ok
}

# Returns the engine container's health status: starting, healthy, unhealthy, none (no check) or the docker error text.
function Get-CcoHealth {
  $r = Run-Docker "inspect -f `"{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}`" $CcoContainer" 20 $null 2
  return $r.Text.Trim()
}

# Counts llama-server processes inside the engine container. Returns the count (int).
function Get-CcoServerCount {
  $r = Run-Docker "exec $CcoContainer pgrep -fc llama-server" 30 $null 2
  if ($r.Exit -eq 0 -and $r.Text -match '^\s*(\d+)\s*$') { return [int]$Matches[1] }
  return 0
}

# Asserts exactly one llama-server is running inside the engine container.
# Returns $true if exactly one, $false otherwise. Logs a warning if not.
function Assert-CcoSingleServer([string]$where = "") {
  $count = Get-CcoServerCount
  if ($count -eq 1) {
    if ($where) { Write-Host "Single-server OK at $where (1 llama-server)." }
    return $true
  }
  $label = if ($where) { " at $where" } else { "" }
  Write-Host "WARNING: expected exactly 1 llama-server, found $count$label."
  return $false
}

# Sends one warm-up request to the engine right after the model loads so the KV
# cache slot is primed with the real system prompt + tools before the first user
# turn. A "pong" request only caches a few tokens, so this reads a calibration
# body captured once from the user's own Claude Code
# (scripts/windows/capture-warmup-body.ps1 -> config/warmup-body.json, gitignored)
# and replays it with a trivial user message.
# Returns $true or $false. CCO_SKIP_WARMUP=1 disables it; a missing body file
# is not fatal (prints a calibration hint and skips).
function Send-CcoWarmup {
  if ($env:CCO_SKIP_WARMUP -eq '1') { return $true }
  $key = Get-CcoKey
  if (-not $key) { Write-Host 'Warm-up: no engine API key; skipping.'; return $false }
  $bodyFile = Join-Path $CcoRoot 'config\warmup-body.json'
  if (-not (Test-Path -LiteralPath $bodyFile)) {
    Write-Host 'Warm-up: config\warmup-body.json not found; run scripts\windows\capture-warmup-body.ps1 once to calibrate, then the first real turn will reuse the primed prefix.'
    return $true
  }
  $json = Get-Content -LiteralPath $bodyFile -Raw
  $tmpReq = Join-Path $env:TEMP ('cco-warmup-' + [guid]::NewGuid().ToString('N') + '.json')
  $tmpKey = Join-Path $env:TEMP ('cco-warmup-key-' + [guid]::NewGuid().ToString('N') + '.txt')
  $tmpSh  = Join-Path $env:TEMP ('cco-warmup-' + [guid]::NewGuid().ToString('N') + '.sh')
  try {
    [System.IO.File]::WriteAllText($tmpReq, $json, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($tmpKey, $key, (New-Object System.Text.UTF8Encoding($false)))
    $sh = @(
      'cat /tmp/cco-warmup-key > /tmp/cco-warmup-key.txt',
      'KEY=$(cat /tmp/cco-warmup-key.txt)',
      'curl -sf --max-time 120 -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -d @/tmp/cco-warmup.json http://127.0.0.1:8888/v1/messages > /tmp/cco-warmup-resp.txt'
    ) -join "`n"
    [System.IO.File]::WriteAllText($tmpSh, $sh, (New-Object System.Text.UTF8Encoding($false)))
    $r = Run-Docker ("cp `"$tmpReq`" ${CcoContainer}:/tmp/cco-warmup.json") 30 $null 2
    if ($r.Exit -ne 0) { Write-Host "Warm-up: could not copy request: $($r.Text)"; return $false }
    $r = Run-Docker ("cp `"$tmpKey`" ${CcoContainer}:/tmp/cco-warmup-key") 30 $null 2
    if ($r.Exit -ne 0) { Write-Host "Warm-up: could not copy key: $($r.Text)"; return $false }
    $r = Run-Docker ("cp `"$tmpSh`" ${CcoContainer}:/tmp/cco-warmup.sh") 30 $null 2
    if ($r.Exit -ne 0) { Write-Host "Warm-up: could not copy script: $($r.Text)"; return $false }
    $r = Run-Docker ("exec $CcoContainer sh /tmp/cco-warmup.sh") 120 $null 2
    if ($r.Exit -eq 0) { Write-Host 'Warm-up request sent with real system prompt + tools (KV slot primed).' } else { Write-Host "Warm-up request failed: $($r.Text)"; return $false }
  } finally { Remove-Item -LiteralPath $tmpReq, $tmpKey, $tmpSh -Force -ErrorAction SilentlyContinue }
  return $true
}

# Creates config\.env from the example when missing and generates CCO_STUDIO_PASSWORD when absent. Returns $true if anything was created.
function Ensure-CcoEnv {
  $changed = $false
  if (-not (Test-Path $CcoEnvFile)) {
    $ex = Join-Path $CcoRoot 'config\.env.example'
    if (-not (Test-Path $ex)) { Write-Host 'config\.env.example is missing.'; return $false }
    Copy-Item $ex $CcoEnvFile
    Write-Host 'Created config\.env from .env.example'
    $changed = $true
  }
  $raw = Get-Content $CcoEnvFile -Raw
  if ($raw -notmatch '(?m)^\s*CCO_STUDIO_PASSWORD\s*=\s*\S+') {
    $bytes = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $pw = ([Convert]::ToBase64String($bytes)).Replace('+', 'A').Replace('/', 'B').Replace('=', '')
    $prefix = if ($raw.Length -eq 0 -or $raw.EndsWith("`n")) { '' } else { "`n" }
    [System.IO.File]::AppendAllText($CcoEnvFile, $prefix + "CCO_STUDIO_PASSWORD=$pw`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host 'Generated CCO_STUDIO_PASSWORD in config\.env (value not shown; the file is git-ignored).'
    $changed = $true
  }
  return $changed
}

# Creates a default operational file (tuning queue, catalog seed) when missing.
# These files are operational state - scripts populate them, they are not committed.
# Returns $true if anything was created.
function Ensure-CcoSeedFile([string]$file, [string[]]$defaultLines) {
  if (Test-Path $file) { return $false }
  $dir = Split-Path $file -Parent
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $content = ($defaultLines -join "`n") + "`n"
  [System.IO.File]::WriteAllText($file, $content, (New-Object System.Text.UTF8Encoding($false)))
  Write-Host "Created $file (edit to customize)."
  return $true
}

# Free Windows commit (physical memory plus page file not yet promised) in GiB.
function Get-CcoFreeCommitGiB {
  $o = Get-CimInstance Win32_OperatingSystem
  return [math]::Round($o.FreeVirtualMemory / 1MB, 1)
}

# Waits until the free Windows commit is at least MinGiB (loading the model needs about 9 GiB of headroom). Returns $true or $false.
# CCO_SKIP_COMMIT_CHECK=1 disables the check.
function Wait-CcoCommit([double]$MinGiB = 8.0, [int]$WaitSec = 300) {
  if ($env:CCO_SKIP_COMMIT_CHECK -eq '1') { return $true }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $free = Get-CcoFreeCommitGiB
    if ($free -ge $MinGiB) { return $true }
    if ($sw.Elapsed.TotalSeconds -ge $WaitSec) {
      Write-Host ("Free Windows commit is only {0} GiB; at least {1} GiB are needed to load the model safely. Close heavy applications, wait a few minutes (the Docker VM gives memory back slowly), or set CCO_SKIP_COMMIT_CHECK=1 to start anyway at your own risk." -f $free, $MinGiB)
      return $false
    }
    Write-Host ("[{0,4}s] waiting for Windows memory: free commit {1} GiB, need {2} GiB" -f [int]$sw.Elapsed.TotalSeconds, $free, $MinGiB)
    Start-Sleep -Seconds 20
  }
}

# Best effort: drops the Linux page cache inside the Rancher Desktop VM so that the next model load reuses that memory.
function Drop-CcoVmCache {
  try {
    $names = @(& wsl.exe -l -q 2>$null | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ })
    $d = $names | Where-Object { $_ -eq 'rancher-desktop' } | Select-Object -First 1
    if (-not $d) { return $false }
    & wsl.exe -d $d -u root sh -c "sync; echo 3 > /proc/sys/vm/drop_caches" 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
  } catch { return $false }
}

# One line describing the host state that decides benchmark quality: CPU load and clock, power plan, AC or battery, busiest processes.
function Get-CcoHostSnapshot {
  try {
    $p = Get-CimInstance Win32_Processor | Select-Object -First 1
    $plan = (& powercfg /getactivescheme 2>$null) -replace '^.*\(', '' -replace '\).*$', ''
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    $power = if ($bat) { if (@(1, 4, 5) -contains [int]$bat.BatteryStatus) { 'ON BATTERY' } else { 'AC' } } else { 'no battery' }
    $top = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne '_Total' -and $_.Name -ne 'Idle' } | Sort-Object PercentProcessorTime -Descending | Select-Object -First 5 | ForEach-Object { '{0} {1}%' -f ($_.Name -replace '#\d+$', ''), $_.PercentProcessorTime })
    return ('CPU load {0}%, clock {1} of {2} MHz, power plan [{3}], {4}; busiest: {5}' -f $p.LoadPercentage, $p.CurrentClockSpeed, $p.MaxClockSpeed, $plan.Trim(), $power, ($top -join ', '))
  } catch { return "host snapshot unavailable: $($_.Exception.Message)" }
}

# Waits until the host is quiet enough for a valid speed measurement: average CPU load over about 12 s at most MaxLoadPct.
# Returns $true or $false. CCO_SKIP_QUIET_CHECK=1 disables the check.
function Wait-CcoQuietHost([double]$MaxLoadPct = 35, [int]$WaitSec = 300) {
  if ($env:CCO_SKIP_QUIET_CHECK -eq '1') { return $true }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $vals = @()
    for ($i = 0; $i -lt 6; $i++) {
      $l = (Get-CimInstance Win32_Processor | Select-Object -First 1).LoadPercentage
      $vals += [double]$l
      Start-Sleep -Seconds 2
    }
    $avg = [math]::Round(($vals | Measure-Object -Average).Average, 0)
    if ($avg -le $MaxLoadPct) { Write-Host "host is quiet: average CPU load $avg% (limit $MaxLoadPct%)"; return $true }
    Write-Host "host is busy: average CPU load $avg% (limit $MaxLoadPct%): $(Get-CcoHostSnapshot)"
    if ($sw.Elapsed.TotalSeconds -ge $WaitSec) {
      Write-Host 'Close the busy applications (browsers, editors, desktop apps) and run again, or set CCO_SKIP_QUIET_CHECK=1 to measure anyway (the numbers will not be valid).'
      return $false
    }
    Start-Sleep -Seconds 30
  }
}

# CPUs the engine container actually sees (Rancher VM config, not the host's
# logical count). Reads nproc inside cco-engine-cpu; falls back to host logical
# CPUs when the container is not reachable, then to 1 (safe single-thread).
function Get-CcoContainerCpuCount {
  try {
    $r = Run-Docker "exec $CcoContainer nproc" 20 $null 2
    if ($r.Exit -eq 0 -and $r.Text -match '^\s*(\d+)\s*$') {
      $n = [int]$Matches[1]
      if ($n -gt 0) { return $n }
    }
  } catch {}
  try {
    $n = (Get-CimInstance Win32_Processor | Select-Object -First 1).NumberOfLogicalProcessors
    if ($n -and $n -gt 0) { return [int]$n }
  } catch {}
  return 1
}

# Engine thread pair derived from container CPU count. Prefers physical cores
# (halves an even count, a hyperthreading heuristic) and caps at the tested
# maximum (-t 8 -tb 8). A hard-coded -t 8 oversubscribes smaller hosts; this
# derives it per machine instead.
function Get-CcoThreadPair {
  $n = Get-CcoContainerCpuCount
  # Cap at the tested maximum (-t 8 -tb 8, from the clean thread grid); below
  # that we match the container CPU count so a small host is never oversubscribed.
  $t = if ($n -ge 8) { 8 } elseif ($n -ge 1) { $n } else { 1 }
  @{ threads = $t; threads_batch = $t }
}

# Reads a GGUF header (no weights loaded) through the model_traits detector and
# returns an object with .traits, .errors, .warnings plus a one-line summary.
# Refuses unsafe flag combinations before any model is loaded.
function Get-CcoModelTraits([string]$ModelFile, [string]$ProfilePath = $null) {
  $traitsPy = Join-Path $CcoRoot 'tests\tuning\model_traits.py'
  $tmpPy = Join-Path $env:TEMP ('cco-model-traits-' + [guid]::NewGuid().ToString('N') + '.py')
  $tmpOut = Join-Path $env:TEMP ('cco-model-traits-' + [guid]::NewGuid().ToString('N') + '.json')
  try {
    [System.IO.File]::Copy($traitsPy, $tmpPy, $true)
    $r = Run-Docker ("cp `"$tmpPy`" ${CcoContainer}:/tmp/cco-model-traits.py") 30 $null 2
    if ($r.Exit -ne 0) { Write-Host "model_traits: could not copy detector: $($r.Text)"; return $null }
    $modelPath = "/models/" + $ModelFile
    $ctrOut = "/tmp/cco-model-traits-out.json"
    $args = "`"$modelPath`" `"$ctrOut`""
    if ($ProfilePath) {
      $ctrProfile = "/tmp/cco-profile-traits.json"
      $rc = Run-Docker ("cp `"$ProfilePath`" ${CcoContainer}:$ctrProfile") 30 $null 2
      if ($rc.Exit -ne 0) { Write-Host "model_traits: could not copy profile: $($rc.Text)"; return $null }
      $args += " `"$ctrProfile`""
    }
    $r = Run-Docker ("exec $CcoContainer /home/cco/.unsloth/studio/unsloth_studio/bin/python /tmp/cco-model-traits.py " + $args) 60 $null 2
    if ($r.Exit -ne 0) { Write-Host "model_traits: detector failed: $($r.Text)"; return $null }
    $c = Run-Docker ("cp `"${CcoContainer}:$ctrOut`" `"$tmpOut`"") 30 $null 2
    if ($c.Exit -ne 0) { Write-Host "model_traits: could not read detector output: $($c.Text)"; return $null }
    $raw = Get-Content -LiteralPath $tmpOut -Raw
    $out = $raw | ConvertFrom-Json
    if ($out.warnings) { $out.warnings | ForEach-Object { Write-Host "model_traits: $_" } }
    if ($out.errors) { $out.errors | ForEach-Object { Write-Host "model_traits ERROR: $_" } }
    Write-Host ("model_traits: " + $out.summary_line)
    $out
  } finally { Remove-Item -LiteralPath $tmpPy, $tmpOut -Force -ErrorAction SilentlyContinue }
}

# The active engine profile (config\profile.json) or $null.
function Get-CcoProfile {
  $f = Join-Path $CcoRoot 'config\profile.json'
  if (-not (Test-Path $f)) { return $null }
  try { return (Get-Content $f -Raw | ConvertFrom-Json) } catch { Write-Host "config\profile.json is not valid JSON: $($_.Exception.Message)"; return $null }
}

# Context size of the active profile (0 when there is none).
function Get-CcoProfileContext {
  $p = Get-CcoProfile
  if ($p -and $p.context) { return [int]$p.context }
  return 0
}

# Applies the active profile to the running engine through Unsloth's API (one reload). Returns $true or $false.
# CCO_NO_PROFILE=1 skips it.
function Apply-CcoProfile {
  if ($env:CCO_NO_PROFILE -eq '1') { return $false }
  $p = Get-CcoProfile
  if (-not $p) { return $false }
  Write-Host "Applying engine profile '$($p.name)' ..."
  $modelFile = $p.model.file
  # Build the profile file first so model_traits can evaluate its flag
  # combinations against the GGUF header before anything is loaded.
  $py = (Get-Content (Join-Path $CcoRoot 'tests\tuning\apply_profile.py') -Raw) -replace "`r`n", "`n"
  $tmp = Join-Path $env:TEMP ('cco-profile-' + [guid]::NewGuid().ToString('N') + '.json')
  try {
    # Derive thread count from host CPU count unless the profile explicitly sets
    # -t/-tb (opt-in reference-machine profile). A hard-coded -t 8 oversubscribes
    # smaller hosts (e.g. 4-core/8-thread); fast-4b-32k ships only -tb 12 and gets
    # its -t from the host here.
    $hasThreads = ($p.extra_args | Where-Object { $_ -eq '-t' -or $_ -eq '--threads' }).Count -gt 0
    $hasTb = ($p.extra_args | Where-Object { $_ -eq '-tb' -or $_ -eq '--threads-batch' }).Count -gt 0
    if (-not $hasThreads -or -not $hasTb) {
      $tp = Get-CcoThreadPair
      if (-not $hasThreads) { $p.extra_args += @('-t', [string]$tp.threads) }
      if (-not $hasTb) { $p.extra_args += @('-tb', [string]$tp.threads_batch) }
      Write-Host "Container-derived threads: -t $($tp.threads) -tb $($tp.threads_batch) (container sees $(Get-CcoContainerCpuCount) CPUs)"
    }
    [System.IO.File]::WriteAllText($tmp, ($p | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    # Read the GGUF header (no weights loaded) and refuse unsafe flag combinations
    # before anything is loaded.
    $traits = Get-CcoModelTraits $modelFile $tmp
    if (-not $traits) { Write-Host 'model_traits detector unavailable; profile apply proceeds without trait checks.' }
    elseif ($traits.errors) {
      Write-Host 'Profile apply aborted: model_traits reported errors above.'
      return $false
    }
    $c = Run-Docker "cp `"$tmp`" ${CcoContainer}:/tmp/cco-profile.json" 30 $null 2
    if ($c.Exit -ne 0) { Write-Host "Could not copy the profile into the engine: $($c.Text)"; return $false }
  } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  $r = Run-Docker "exec -i $CcoContainer /home/cco/.unsloth/studio/unsloth_studio/bin/python - /tmp/cco-profile.json" 900 $py 1
  $txt = ($r.Text -replace 'sk-unsloth-[A-Za-z0-9_\-]+', '<key>').Trim()
  Write-Host $txt
  if ($r.Exit -eq 0 -and $txt -match 'PROFILE_APPLIED') { return $true }
  Write-Host 'The profile could not be applied; the engine keeps its default settings.'
  return $false
}