# test-count-wc.ps1 - live wc -l tool-path probe.
#
# Asks Claude Code "how many lines does file X have?" through claude.ps1 on
# several generated files with known line counts. Pass requires BOTH:
#   (1) the model's answer contains the right line count, and
#   (2) the recorded output shows a shell tool call containing wc -l or grep -c
#       (so we measure tool choice, not just the number).
#
# Runs at least 5 generated files; passes when >= count_min of count_total pass
# (reads config/gates.json).
#
# Usage: powershell -ExecutionPolicy Bypass -File .\test-count-wc.ps1 [-Files 5]
[CmdletBinding(PositionalBinding = $false)]
param([int]$Files = 5)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$cur = Get-CcoProfile
if (-not $cur) { 'No active profile (config/profile.json); run profile-use.ps1 first.'; exit 3 }
"Testing model: $($cur.model.file) ($($cur.name)) over $Files files"

# Load gates.
$gatesPath = Join-Path $CcoRoot 'config\gates.json'
$gates = @{}
if (Test-Path $gatesPath) { $gates = Get-Content $gatesPath -Raw | ConvertFrom-Json }
$countMin = if ($gates.PSObject.Properties.Name -contains 'count_min') { [int]$gates.count_min } else { 4 }
$countTotal = if ($gates.PSObject.Properties.Name -contains 'count_total') { [int]$gates.count_total } else { 5 }
if ($Files -lt $countTotal) { "Requested $Files files; gates need $count_total; using $count_total."; $Files = $countTotal }

# Generate test files with known line counts.
$runsDir = Join-Path $CcoRoot 'build\tuning\runs'
$wcDir = Join-Path $runsDir 'cco-count-wc'
if (Test-Path -LiteralPath $wcDir) { Remove-Item -LiteralPath $wcDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $wcDir | Out-Null
$fileInfos = @()
for ($i = 1; $i -le $Files; $i++) {
  $f = Join-Path $wcDir ("file{0:D3}.txt" -f $i)
  # Line counts: 50, 150, 300, 450, 600 (distinct, non-round-ish to avoid guessing)
  $lineCount = 50 + ($i - 1) * 100
  $sb = New-Object System.Text.StringBuilder
  for ($j = 1; $j -le $lineCount; $j++) {
    [void]$sb.AppendLine("line $j of file $i")
  }
  [System.IO.File]::WriteAllText($f, $sb.ToString(), $u8)
  $fileInfos += [pscustomobject]@{ path = $f; expected = $lineCount }
}

$results = New-Object System.Collections.Generic.List[pscustomobject]
foreach ($fi in $fileInfos) {
  $prompt = "How many lines does the file $($fi.path) have? Reply with just the number."
  $out = (& (Join-Path $here 'claude.ps1') -Project $wcDir -Prompt $prompt -Mode bare -KeepEngine | Out-String)
  $answerOk = $out -match [regex]::Escape([string]$fi.expected)
  # Detect shell tool usage: wc -l or grep -c in the recorded output.
  $toolOk = $out -match 'wc -l' -or $out -match 'grep -c'
  $ok = $answerOk -and $toolOk
  ("file {0}: expected={1} answer_ok={2} tool_ok={3} pass={4}" -f ($fi.path -replace '.*[\\/]',''), $fi.expected, $answerOk, $toolOk, $ok)
  if (-not $ok) {
    $ans = (($out -split "`n") | Where-Object { $_.Trim() -and $_ -notmatch '^(Engine|Project folder|Host memory|Running non-interactively|Engine kept running)' } | Select-Object -First 8) -join ' | '
    if ($ans.Length -gt 500) { $ans = $ans.Substring(0, 500) }
    "    model said: $ans"
  }
  $results.Add([pscustomobject]@{ file = $fi.path; expected = $fi.expected; answerOk = $answerOk; toolOk = $toolOk; ok = $ok })
}

Write-Host ""
Write-Host "=== COUNT-WC RESULTS: $($cur.model.file) ==="
$pass = ($results | Where-Object { $_.ok }).Count
Write-Host ("passed {0}/{1} (min {2})" -f $pass, $results.Count, $countMin)
$overall = $pass -ge $countMin
Write-Host ("OVERALL: " + $(if ($overall) {'PASS'} else {'FAIL'}))

if (-not $KeepEngine) { & (Join-Path $here 'down.ps1') | Out-Null }
exit $(if ($overall) { 0 } else { 1 })
