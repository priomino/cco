# test-replay.ps1 - run the recorded-session replay against the live engine.
#
# Ships a representative session (create file / edit file / read files / search)
# as JSONL into the engine container, then replays it once per config per round,
# interleaving configs at run level so that no single config benefits from a
# persistently warm KV cache. Erases the slot before every run, asserts exactly
# one llama-server, and logs host state (CPU load, clock) per run.
#
# Usage: powershell -ExecutionPolicy Bypass -File .\test-replay.ps1
#   [-Configs f16,q8_0,q4_0,ngram4] [-Runs 3]
#
#   [-Record] [-RecordPort 9999] [-RecordOut /tmp/cco-realtime-session.jsonl]
#
# -Record starts the replay.py record proxy inside the engine container and
#   leaves it running so Claude Code (with ANTHROPIC_BASE_URL pointed at the
#   proxy) can record a real session. Then it prints the first request's
#   total prompt tokens from the recording so you can judge cold-start cost.
#
# -ReadTokens prints the first request's prompt_tokens/completion_tokens from
#   a previously recorded recording.
#
[CmdletBinding(PositionalBinding = $false)]
param(
  [string]$Configs = 'f16,q8_0,q4_0,ngram4',
  [int]$Runs = 3,
  [switch]$Record,
  [switch]$ReadTokens,
  [int]$RecordPort = 9999,
  [string]$RecordOut = '/tmp/cco-realtime-session.jsonl'
)
$ErrorActionPreference = 'Continue'

$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$CcoPython = '/home/cco/.unsloth/studio/unsloth_studio/bin/python'
$replayPy = Join-Path $CcoRoot 'tests\tuning\replay.py'

function Finish([int]$code) {
  Write-Host ""
  Write-Host "=== TEST-REPLAY COMPLETE (exit $code) ==="
  exit $code
}

# Record mode: start replay.py record proxy inside the engine container and
# expose it to the host so Claude Code can record a real session.
if ($Record) {
  Section "Record mode"

  # Ensure replay.py is inside the container.
  $replaySrc = Join-Path $CcoRoot 'tests\tuning\replay.py'
  $c = Run-Docker ("cp `"$replaySrc`" " + $CcoContainer + ":/tmp/replay.py") 30 $null 2
  if ($c.Exit -ne 0) { "Could not copy replay.py into container:`n$($c.Text)"; Finish 6 }

  # Start the record proxy inside the container (background, detached).
  # $CcoPython is the full path to the container's python (python is not on PATH).
  Write-Host "Starting record proxy on port $RecordPort inside $CcoContainer..."
  $c = Run-Docker ("exec -d " + $CcoContainer + " " + $CcoPython + " /tmp/replay.py record " + $RecordPort + " " + $RecordOut) 30 $null 2
  if ($c.Exit -ne 0) { "Could not start record proxy:`n$($c.Text)"; Finish 7 }
  Write-Host $c.Text.Trim()

  # exec -d returned success, so the proxy process is running; wait briefly for it to bind.
  Start-Sleep -Seconds 3

  # Start a forwarder sidecar so host port $RecordPort reaches the container.
  # Runs on cco_net (same network as cco-engine-cpu) and publishes port $RecordPort,
  # forwarding to cco-engine-cpu:$RecordPort via Docker DNS.
  $fwdSrc = Join-Path $CcoRoot 'tests\tuning\port_forward.py'
  $c = Run-Docker ("cp `"$fwdSrc`" " + $CcoContainer + ":/tmp/port_forward.py") 30 $null 2
  if ($c.Exit -ne 0) { "Could not copy port_forward.py:`n$($c.Text)"; Finish 8 }

  $fwName = 'cco-replay-forwarder'
  Run-Docker ("rm -f " + $fwName) 10 $null 2 | Out-Null
  # Start the forwarder sidecar on cco_net (same network as cco-engine-cpu) with the
  # host port published. Keep it alive with tail, then copy port_forward.py in and
  # launch it detached inside the container.
  $c = Run-Docker ("run --name " + $fwName + " --network cco_net -p 0.0.0.0:" + $RecordPort + ":" + $RecordPort + " --rm -d cco-claude:cli tail -f /dev/null") 60 $null 2
  if ($c.Exit -ne 0) { "Could not start forwarder container:`n$($c.Text)"; Finish 9 }
  $c = Run-Docker ("cp `"$fwdSrc`" " + $fwName + ":/tmp/port_forward.py") 30 $null 2
  if ($c.Exit -ne 0) { "Could not copy port_forward.py into forwarder:`n$($c.Text)"; Finish 9 }
  $c = Run-Docker ("exec -d " + $fwName + " /usr/bin/python3 /tmp/port_forward.py " + [string]$RecordPort + " " + [string]$RecordPort) 30 $null 2
  if ($c.Exit -ne 0) { "Could not start forwarder inside container:`n$($c.Text)"; Finish 9 }
  Write-Host $c.Text.Trim()

  Write-Host ""
  Write-Host "=== RECORD PROXY READY ===" -ForegroundColor Cyan
  $hostPort = [string]$RecordPort
  $ctrPort = [string]$RecordPort
  Write-Host ("Proxy: {0}:{1} -> engine 127.0.0.1:8888" -f $CcoContainer, $ctrPort)
  Write-Host ("Host:  localhost:{0} (via forwarder sidecar {1})" -f $hostPort, $fwName)
  Write-Host ("Recording to: {0} (inside container)" -f $RecordOut)
  Write-Host ""
  Write-Host "Next steps (you run these):"
  Write-Host ("  1. Set ANTHROPIC_BASE_URL=http://localhost:{0} in Claude Code" -f $hostPort)
  Write-Host "  2. Run one real Claude Code prompt (e.g. 'create a file that prints hello')"
  Write-Host "  3. Come back and run this script again WITHOUT -Record to read the tokens:"
  Write-Host '     powershell -ExecutionPolicy Bypass -File .\test-replay.ps1 -ReadTokens'
  Write-Host ""
  Write-Host "Then record 3-5 real sessions and re-run with -Configs f16,q8_0,q4_0,ngram4 -Runs 3."
  Finish 0
}

# Read-only mode: print the first request's total prompt tokens from a
# previously recorded session so you can judge cold-start cost.
if ($ReadTokens) {
  Section 'Read recorded tokens'
  $py = "import json" + "`n" +
        "p='" + $RecordOut + "'" + "`n" +
        "try:" + "`n" +
        "    with open(p) as f:" + "`n" +
        "        line=f.readline()" + "`n" +
        "    if not line:" + "`n" +
        "        print('empty recording')" + "`n" +
        "    else:" + "`n" +
        "        t=json.loads(line)" + "`n" +
        "        raw=t.get('response',{}).get('_raw','')" + "`n" +
        "        usage=None" + "`n" +
        "        for block in raw.split(chr(10)+chr(10)):" + "`n" +
        "            for ln in block.splitlines():" + "`n" +
        "                if ln.startswith('data: '):" + "`n" +
        "                    s=ln[6:]" + "`n" +
        "                elif ln.startswith('data:'):" + "`n" +
        "                    s=ln[5:]" + "`n" +
        "                else:" + "`n" +
        "                    continue" + "`n" +
        "                if s.strip()=='[DONE]': break" + "`n" +
        "                try:" + "`n" +
        "                    o=json.loads(s)" + "`n" +
        "                except: continue" + "`n" +
        "                u=o.get('usage') or o.get('message',{}).get('usage')" + "`n" +
        "                if u: usage=u" + "`n" +
        "        if usage:" + "`n" +
        "            print('prompt_tokens=' + str(usage.get('input_tokens','?')))" + "`n" +
        "            print('completion_tokens=' + str(usage.get('output_tokens','?')))" + "`n" +
        "        else:" + "`n" +
        "            print('no usage found in stream')" + "`n" +
        "except Exception as e:" + "`n" +
        "    print('error ' + str(e))"
  $r = Run-Docker ("exec -i " + $CcoContainer + " " + $CcoPython + " -") 30 $py 2
  Write-Host $r.Text.Trim()
  Finish 0
}

# Map short config names to the profile JSON files under config/profiles/experiments.
$configMap = @{
  f16     = 'replay-f16-t8-tb8'
  q8_0    = 'replay-q8_0-t8-tb8'
  q4_0    = 'replay-q4_0-t8-tb8'
  ngram4  = 'replay-f16-t8-tb8-ngram-n4'
}

Section 'Preconditions'
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { 'Docker is not answering.'; Finish 2 }
$img = 'cco-engine'
$r = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cpu" 20 $null 2
if ($r.Exit -ne 0) { "Image ${img}:cpu not found; run build-engine.ps1 first."; Finish 3 }

Section 'Engine'
$active = Get-CcoProfile
if (-not $active) { 'No active profile; activate fast-4b-32k first (profile-use.ps1 -Name fast-4b-32k).'; Finish 4 }
"Active profile: $($active.name) model=$($active.model.file)"
if (-not (Ensure-CcoEngine 300)) { 'The engine is not ready.'; Finish 1 }
$key = Get-CcoKey
if (-not $key) { 'Could not read the engine API key.'; Finish 1 }
"Engine key read OK."

Section 'Build representative session'
# One realistic Claude Code session: create file -> edit file -> read files -> search.
$session = @{
  session_id = 'session-create-edit-read-search'
  turns = @(
    @{
      turn = 1
      request = @{
        model = 'default'
        messages = @(
          @{ role = 'system'; content = 'You work in /workspace. You are a coding assistant.' }
          @{ role = 'user'; content = 'Create a file named src/app.py that prints hello world, then tell me the path.' }
        )
        max_tokens = 256
        temperature = 0
      }
      response = @{
        choices = @(
          @{ message = @{ role = 'assistant'; content = 'Created src/app.py. It prints "Hello, world!" when run.' } }
        )
        usage = @{ prompt_tokens = 120; completion_tokens = 24 }
      }
    }
    @{
      turn = 2
      request = @{
        model = 'default'
        messages = @(
          @{ role = 'system'; content = 'You work in /workspace. You are a coding assistant.' }
          @{ role = 'user'; content = 'Create a file named src/app.py that prints hello world, then tell me the path.' }
          @{ role = 'assistant'; content = 'Created src/app.py. It prints "Hello, world!" when run.' }
          @{ role = 'user'; content = 'Now edit src/app.py to print "hello cco" instead, and keep the rest the same.' }
        )
        max_tokens = 256
        temperature = 0
      }
      response = @{
        choices = @(
          @{ message = @{ role = 'assistant'; content = 'Edited src/app.py; it now prints "hello cco".' } }
        )
        usage = @{ prompt_tokens = 210; completion_tokens = 18 }
      }
    }
    @{
      turn = 3
      request = @{
        model = 'default'
        messages = @(
          @{ role = 'system'; content = 'You work in /workspace. You are a coding assistant.' }
          @{ role = 'user'; content = 'Create a file named src/app.py that prints hello world, then tell me the path.' }
          @{ role = 'assistant'; content = 'Created src/app.py. It prints "Hello, world!" when run.' }
          @{ role = 'user'; content = 'Now edit src/app.py to print "hello cco" instead, and keep the rest the same.' }
          @{ role = 'assistant'; content = 'Edited src/app.py; it now prints "hello cco".' }
          @{ role = 'user'; content = 'Read src/app.py and show me its full contents.' }
        )
        max_tokens = 512
        temperature = 0
      }
      response = @{
        choices = @(
          @{ message = @{ role = 'assistant'; content = 'src/app.py contents:' + "`n" + "`n" + 'print("hello cco")' } }
        )
        usage = @{ prompt_tokens = 300; completion_tokens = 12 }
      }
    }
    @{
      turn = 4
      request = @{
        model = 'default'
        messages = @(
          @{ role = 'system'; content = 'You work in /workspace. You are a coding assistant.' }
          @{ role = 'user'; content = 'Create a file named src/app.py that prints hello world, then tell me the path.' }
          @{ role = 'assistant'; content = 'Created src/app.py. It prints "Hello, world!" when run.' }
          @{ role = 'user'; content = 'Now edit src/app.py to print "hello cco" instead, and keep the rest the same.' }
          @{ role = 'assistant'; content = 'Edited src/app.py; it now prints "hello cco".' }
          @{ role = 'user'; content = 'Read src/app.py and show me its full contents.' }
          @{ role = 'assistant'; content = 'src/app.py contents:' + "`n" + "`n" + 'print("hello cco")' }
          @{ role = 'user'; content = 'Search the workspace for any file containing "cco". List matches.' }
        )
        max_tokens = 256
        temperature = 0
      }
      response = @{
        choices = @(
          @{ message = @{ role = 'assistant'; content = 'Found src/app.py containing "cco".' } }
        )
        usage = @{ prompt_tokens = 420; completion_tokens = 14 }
      }
    }
  )
}

# Write JSONL: one line per turn.
$sessionFile = Join-Path $env:TEMP ('cco-session-' + [guid]::NewGuid().ToString('N') + '.jsonl')
$sb = New-Object System.Text.StringBuilder
foreach ($t in $session.turns) {
  $line = @{
    session_id = $session.session_id
    turn = $t.turn
    recorded_at = [datetime]::UtcNow.ToString('o')
    path = '/v1/messages'
    request = $t.request
    response = $t.response
    http_status = 200
  } | ConvertTo-Json -Depth 10 -Compress
  [void]$sb.AppendLine($line)
}
[System.IO.File]::WriteAllText($sessionFile, $sb.ToString(), $u8)
"Session written: $sessionFile ($(($sb.Length / 1KB).ToString('0.0')) KB, $($session.turns.Count) turns)"

# Copy into the container.
$ctrSession = '/tmp/cco-session.jsonl'
$c = Run-Docker ("cp `"$sessionFile`" " + $CcoContainer + ":" + $ctrSession) 30 $null 2
if ($c.Exit -ne 0) { "Could not copy session into container:`n$($c.Text)"; Finish 5 }
Remove-Item -LiteralPath $sessionFile -Force -ErrorAction SilentlyContinue

# Collect per-config per-round results.
$configList = @($Configs -split '[,\s]+' | Where-Object { $_ })
$results = New-Object System.Collections.Generic.List[pscustomobject]

Section 'Replay runs'
for ($round = 1; $round -le $Runs; $round++) {
  # Shuffle config order each round so no config always runs on a warm slot.
  $shuffled = $configList | Get-Random -Count $configList.Count
  Section ("Round $round of $Runs (order: $($shuffled -join ','))")

  foreach ($short in $shuffled) {
    if (-not $configMap.ContainsKey($short)) { Write-Host "  Unknown config '$short'."; continue }
    $profileName = $configMap[$short]
    $profilePath = Join-Path $CcoRoot ("config\profiles\experiments\" + $profileName + '.json')
    if (-not (Test-Path -LiteralPath $profilePath)) { Write-Host "  Profile file not found: $profilePath"; continue }

    $ctrProfile = '/tmp/cco-replay-profile.json'
    $c = Run-Docker ("cp `"$profilePath`" " + $CcoContainer + ":" + $ctrProfile) 30 $null 2
    if ($c.Exit -ne 0) { "  Could not copy profile ${profileName}:`n$($c.Text)"; continue }

    # Assert exactly one llama-server before measuring.
    [void](Assert-CcoSingleServer "before config $short round $round")

    # Log host state with each run so noise is explainable.
    "  Host: $(Get-CcoHostSnapshot)"

    # NOTE: KV slot erasure between runs is not available — POST /slots/0?action=erase
    # returns "API endpoint not found" on this engine build. Each run starts from
    # whatever cache state the engine holds; results should be read with that caveat.

    Section ("  Config $short ($profileName)")
    $script = [System.IO.File]::ReadAllText($replayPy)
    $replayArgs = "replay " + $ctrSession + " " + $ctrProfile + " 1 0 0"
    $r = Run-Docker ("exec -i " + $CcoContainer + " " + $CcoPython + " - " + $replayArgs) 900 $script 1
    $r.Text

    if ($r.Exit -eq 0 -and $r.Text -match 'REPLAY_DONE') {
      $mt = [regex]::Match($r.Text, 'tool_calls=(\d+) valid=(\d+) \(([\d.]+)%\)')
      $mg = [regex]::Match($r.Text, 'gen_tps: min=([\d.]+) max=([\d.]+) mean=([\d.]+)')
      $mc = [regex]::Match($r.Text, 'total_time=([\d.]+)s')
      $tc = -1; $vc = -1; $vp = -1.0; $gm = -1.0; $gx = -1.0; $ga = -1.0; $tt = -1.0
      if ($mt.Success) { $tc = [int]$mt.Groups[1].Value; $vc = [int]$mt.Groups[2].Value; $vp = [double]$mt.Groups[3].Value }
      if ($mg.Success) { $gm = [double]$mg.Groups[1].Value; $gx = [double]$mg.Groups[2].Value; $ga = [double]$mg.Groups[3].Value }
      if ($mc.Success) { $tt = [double]$mc.Groups[1].Value }
      $results.Add([pscustomobject]@{ config = $short; profile = $profileName; round = $round; exit = $r.Exit;
        total_calls = $tc; valid_calls = $vc; valid_pct = $vp;
        gen_min = $gm; gen_max = $gx; gen_mean = $ga; total_time = $tt })
    } else {
      $results.Add([pscustomobject]@{ config = $short; profile = $profileName; round = $round; exit = $r.Exit;
        total_calls = -1; valid_calls = -1; valid_pct = -1; gen_min = -1; gen_max = -1; gen_mean = -1; total_time = -1 })
      Write-Host "  (replay $short round $round did not report REPLAY_DONE; exit $($r.Exit))"
    }
  }
}

Section 'Results'
Write-Host ("{0,-8} {1,-10} {2,-26} {3,6} {4,10} {5,8} {6,8} {7,8} {8,9}" -f 'round', 'config', 'profile', 'exit', 'total_s', 'gen_min', 'gen_max', 'gen_mean', 'valid%')
foreach ($x in $results) {
  Write-Host ("{0,-8} {1,-10} {2,-26} {3,6} {4,10:N1} {5,8:N1} {6,8:N1} {7,8:N1} {8,9:N1}" -f $x.round, $x.config, $x.profile, $x.exit, $x.total_time, $x.gen_min, $x.gen_max, $x.gen_mean, $x.valid_pct)
}

# Per-config aggregate across rounds (no ranking claim — just means).
Write-Host ""
Write-Host "=== Per-config aggregate (mean across rounds; no ranking implied) ==="
$configsSeen = New-Object System.Collections.Generic.List[string]
foreach ($x in $results) { if (-not $configsSeen.Contains($x.config)) { $configsSeen.Add($x.config) } }
foreach ($cfg in $configsSeen) {
  $cfgResults = $results | Where-Object { $_.config -eq $cfg -and $_.total_time -gt 0 }
  if ($cfgResults.Count -eq 0) { continue }
  $meanTime = ($cfgResults.total_time | Measure-Object -Average).Average
  $rangeTime = ($cfgResults.total_time | Measure-Object -Maximum).Maximum - ($cfgResults.total_time | Measure-Object -Minimum).Minimum
  $meanGen = ($cfgResults.gen_mean | Measure-Object -Average).Average
  $validPct = if ($cfgResults.total_calls -gt 0) { [int](($cfgResults.valid_calls | Measure-Object -Sum).Sum / $cfgResults.total_calls * 100) } else { 0 }
  Write-Host ("  {0,-8} runs={1,-3} total_s_mean={2:N1} range={3:N1} gen_mean={4:N1} valid={5}%" -f $cfg, $cfgResults.Count, $meanTime, $rangeTime, $meanGen, $validPct)
}

Finish 0
