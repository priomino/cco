# steering-test.ps1 - Steering experiment with separate scoring.
#
# Same data.txt as test-heavy-read (~10-12K token tool result). The prompt
# steers Claude Code to read a narrow line range around line 0150, ask for
# retrieval inside that range, and let the count come from a tool (wc -l /
# grep -c) rather than a whole-file count from a slice.
#
# Scores count_ok, payload_ok and tool_used SEPARATELY per run (no ANDing
# into a single pass/fail), implementing the principle: "no whole-file count
# from a slice."
#
# Usage: powershell -ExecutionPolicy Bypass -File .\steering-test.ps1 [-Runs 5] [-KeepEngine]
param([int]$Runs = 5, [switch]$KeepEngine)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$runsDir = Join-Path $CcoRoot 'build\tuning\runs'
New-Item -ItemType Directory -Force -Path $runsDir | Out-Null
$cur = Get-CcoProfile
if (-not $cur) { 'No active profile (config/profile.json); run profile-use.ps1 first.'; exit 3 }
"Testing model: $($cur.model.file) ($($cur.name)) over $Runs runs"

# Large file content: ~300 lines = ~41K chars, ~10-12K tokens as tool result
$contentBuilder = New-Object System.Text.StringBuilder
for ($i = 1; $i -le 300; $i++) {
  [void]$contentBuilder.AppendLine("Record $($i.ToString('0000')): alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega.")
}
$fileContent = $contentBuilder.ToString()

# Pre-create all project dirs with data.txt
$dirs = @()
for ($run = 1; $run -le $Runs; $run++) {
  $dir = Join-Path $runsDir ("cco-steering-run" + $run)
  if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $dir 'data.txt'), $fileContent, $u8)
  $dirs += $dir
}

# Steered prompt: targeted read around line 0150 (retrieval) + tool-based count.
# Count comes from a shell tool (wc -l / grep -c), not a whole-file count from a slice.
$prompt = "Read data.txt lines 140-160 and tell me exactly what line 0150 says. Then use a shell tool (wc -l or grep -c) to count how many lines start with Record and give me that number."

$results = New-Object System.Collections.Generic.List[pscustomobject]
for ($i = 0; $i -lt $Runs; $i++) {
  $dir = $dirs[$i]; $run = $i + 1
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $out = (& (Join-Path $here 'claude.ps1') -Project $dir -Prompt $prompt -Mode bare -KeepEngine | Out-String)
  $secs = [int]$sw.Elapsed.TotalSeconds

  # Separate scoring: payload (line 0150 text), count (standalone 300), tool used.
  $payloadOk = $out -match 'Record 0150:'
  $countOk = $out -match [regex]::Escape('300')
  $toolUsed = $out -match 'wc -l' -or $out -match 'grep -c'
  $ok = $payloadOk -and $countOk -and $toolUsed

  ("  run {0}: {1}s  pass={2} payload={3} count={4} tool={5}" -f $run, $secs, $ok, $payloadOk, $countOk, $toolUsed)
  if (-not $ok) {
    $ans = (($out -split "`n") | Where-Object { $_.Trim() -and $_ -notmatch '^(Engine|Project folder|Host memory|Running non-interactively|Engine kept running)' } | Select-Object -First 10) -join ' | '
    if ($ans.Length -gt 600) { $ans = $ans.Substring(0, 600) }
    "    model said: $ans"
  }
  $results.Add([pscustomobject]@{ run = $run; secs = $secs; ok = $ok; payloadOk = $payloadOk; countOk = $countOk; toolUsed = $toolUsed })
}

Write-Host ""
Write-Host "=== STEERING RESULTS: $($cur.model.file) ==="
Write-Host ("{0,-6} {1,7} {2,6} {3,8} {4,6} {5,6}" -f 'run', 'secs', 'pass', 'payload', 'count', 'tool')
foreach ($x in $results) {
  Write-Host ("{0,-6} {1,7}s {2,6} {3,8} {4,6} {5,6}" -f $x.run, $x.secs, $(if ($x.ok){'PASS'}else{'FAIL'}), $(if ($x.payloadOk){'OK'}else{'--'}), $(if ($x.countOk){'OK'}else{'--'}), $(if ($x.toolUsed){'OK'}else{'--'}))
}
$pass = ($results | Where-Object { $_.ok }).Count
$payloadPass = ($results | Where-Object { $_.payloadOk }).Count
$countPass = ($results | Where-Object { $_.countOk }).Count
$toolPass = ($results | Where-Object { $_.toolUsed }).Count
Write-Host ("{0}/{1} passed overall  payload={2}/{3} count={4}/{5} tool={6}/{7}" -f $pass, $results.Count, $payloadPass, $results.Count, $countPass, $results.Count, $toolPass, $results.Count)

if (-not $KeepEngine) { & (Join-Path $here 'down.ps1') | Out-Null }
exit 0
