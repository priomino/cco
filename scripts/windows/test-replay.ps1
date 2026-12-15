# test-replay.ps1 - run the recorded-session replay against the live engine.
# Ships a representative session (create file / edit file / read files / search)
# as JSONL into the engine container, then runs replay.py once per engine config
# and prints a comparison table.
#
# Usage: powershell -ExecutionPolicy Bypass -File .\test-replay.ps1 [-Configs f16,q8_0,ngram4,q4_0] [-Runs 1]
#
[CmdletBinding(PositionalBinding = $false)]
param(
  [string]$Configs = 'q4_0,ngram4',
  [int]$Runs = 1
)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$replayPy = Join-Path $CcoRoot 'tests\tuning\replay.py'
$CcoPython = '/home/cco/.unsloth/studio/unsloth_studio/bin/python'

function Finish([int]$code) {
  Write-Host ""
  Write-Host "=== TEST-REPLAY COMPLETE (exit $code) ==="
  exit $code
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

Section 'Replay runs'
$configList = @($Configs -split '[,\s]+' | Where-Object { $_ })
$results = New-Object System.Collections.Generic.List[pscustomobject]
foreach ($short in $configList) {
  if (-not $configMap.ContainsKey($short)) { Write-Host "Unknown config '$short' (known: $($configMap.Keys -join ', '))."; continue }
  $profileName = $configMap[$short]
  $profilePath = Join-Path $CcoRoot ("config\profiles\experiments\" + $profileName + '.json')
  if (-not (Test-Path -LiteralPath $profilePath)) { Write-Host "Profile file not found: $profilePath"; continue }
  $ctrProfile = '/tmp/cco-replay-profile.json'
  $c = Run-Docker ("cp `"$profilePath`" " + $CcoContainer + ":" + $ctrProfile) 30 $null 2
  if ($c.Exit -ne 0) { "Could not copy profile ${profileName}:`n$($c.Text)"; continue }

  $replayArgs = "replay " + $ctrSession + " " + $ctrProfile + " " + $Runs + " 0 0"
  Section ("Config $short ($profileName)")
  $script = [System.IO.File]::ReadAllText($replayPy)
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
    $results.Add([pscustomobject]@{ config = $short; profile = $profileName; exit = $r.Exit;
      total_calls = $tc; valid_calls = $vc; valid_pct = $vp;
      gen_min = $gm; gen_max = $gx; gen_mean = $ga; total_time = $tt })
  } else {
    $results.Add([pscustomobject]@{ config = $short; profile = $profileName; exit = $r.Exit; total_calls = -1; valid_calls = -1; valid_pct = -1; gen_min = -1; gen_max = -1; gen_mean = -1 })
    Write-Host "  (replay $short did not report REPLAY_DONE; exit $($r.Exit))"
  }
}

Section 'Results'
Write-Host ("{0,-10} {1,-26} {2,6} {3,12} {4,10} {5,8} {6,8} {7,8} {8,9}" -f 'config', 'profile', 'exit', 'tool_calls', 'valid%', 'gen_min', 'gen_max', 'gen_mean', 'total_s')
foreach ($x in $results) {
  Write-Host ("{0,-10} {1,-26} {2,6} {3,12} {4,10:N1} {5,8:N1} {6,8:N1} {7,8:N1} {8,9:N1}" -f $x.config, $x.profile, $x.exit, $x.total_calls, $x.valid_pct, $x.gen_min, $x.gen_max, $x.gen_mean, $x.total_time)
}

# Pick a baseline (f16 if present, else first) and compare.
$base = $null
foreach ($x in $results) { if ($x.config -eq 'f16') { $base = $x; break } }
if (-not $base -and $results.Count -gt 0) { $base = $results[0] }
Write-Host ""
if ($base) {
  Write-Host ("Baseline: {0} (total {1} s, gen mean {2} t/s, valid {3}%)" -f $base.config, $base.total_time, $base.gen_mean, $base.valid_pct)
  foreach ($x in $results) {
    if ($x.config -eq $base.config) { continue }
    $dTot = if ($x.total_time -gt 0 -and $base.total_time -gt 0) { ([math]::Round(100 * ($x.total_time / $base.total_time - 1), 1)).ToString() + '%' } else { 'n/a' }
    $dGen = if ($x.gen_mean -gt 0 -and $base.gen_mean -gt 0) { ([math]::Round(100 * ($x.gen_mean / $base.gen_mean - 1), 1)).ToString() + '%' } else { 'n/a' }
    Write-Host ("  {0} vs {1}: total {2}, gen {3}, valid {4}% vs {5}%" -f $x.config, $base.config, $dTot, $dGen, $x.valid_pct, $base.valid_pct)
  }
} else {
  Write-Host 'No results to compare.'
}

Finish 0
