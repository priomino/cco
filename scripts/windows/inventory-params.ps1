# inventory-params.ps1 - Step 30: capture the option surfaces of llama-server, Unsloth and Claude Code (read-only, no network).
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\inventory-params.ps1
# Raw help texts are written to build\params\ (git-ignored); the option names are printed.
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
Start-Transcript -Path (Join-Path $here 'inventory-params-report.txt') -Force | Out-Null
$out = Join-Path $CcoRoot 'build\params'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$u8 = New-Object System.Text.UTF8Encoding($false)
$script:result = 'NOT RUN'
function Finish([int]$code) {
  Write-Host ""
  Write-Host "RESULT: INVENTORY=$script:result EXIT=$code"
  Write-Host "=== INVENTORY-PARAMS COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}
function Split-Sections([string]$text) {
  $res = [ordered]@{}
  $parts = [regex]::Split($text, '(?m)^@@@FILE (\S+)@@@\r?$')
  for ($i = 1; $i -lt $parts.Count; $i += 2) { $res[$parts[$i]] = $parts[$i + 1] }
  return $res
}
function Get-Flags([string]$text) {
  $set = New-Object System.Collections.Generic.SortedSet[string]
  foreach ($line in ($text -split "`n")) {
    $t = $line.Trim().TrimStart([char]0x2502, '|', ' ', "`t")
    if (-not $t.StartsWith('-')) { continue }
    $head = if ($t.Length -gt 90) { $t.Substring(0, 90) } else { $t }
    foreach ($m in [regex]::Matches($head, '(?<![A-Za-z0-9-])--?[A-Za-z][A-Za-z0-9-]*')) { [void]$set.Add($m.Value) }
  }
  return @($set)
}
function Show-List([string]$title, [string[]]$items) {
  "$title ($($items.Count)):"
  $line = '  '
  foreach ($i in $items) {
    if (($line.Length + $i.Length + 1) -gt 112) { $line; $line = '  ' }
    $line += $i + ' '
  }
  if ($line.Trim()) { $line }
}

$cfg = Load-CcoCfg
$eimg = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$cimg = if ($cfg['CCO_CLAUDE_IMAGE']) { $cfg['CCO_CLAUDE_IMAGE'] } else { 'cco-claude' }

Section 'Preconditions'
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
$r.Text.Trim()
if ($r.TimedOut -or $r.Exit -ne 0) { 'Docker is not answering.'; $script:result = 'DOCKER_DOWN'; Finish 2 }
foreach ($t in "${eimg}:cpu", "${cimg}:cli") {
  $x = Run-Docker "image inspect --format `"{{.Id}}`" $t" 20 $null 2
  if ($x.Exit -ne 0) { "Image $t not found; run install.ps1 or the build scripts first."; $script:result = 'IMAGE_MISSING'; Finish 3 }
}

Section 'Capturing help texts (no network)'
$all = [ordered]@{}
$e = Run-Docker "run --rm -i --network none ${eimg}:cpu bash -s" 240 ((Get-Content (Join-Path $CcoRoot 'tests\params\inventory-engine.sh') -Raw) -replace "`r`n", "`n") 2
$c = Run-Docker "run --rm -i --network none ${cimg}:cli bash -s" 240 ((Get-Content (Join-Path $CcoRoot 'tests\params\inventory-claude.sh') -Raw) -replace "`r`n", "`n") 2
"engine image: exit=$($e.Exit) done=$($e.Text -match 'INVENTORY_ENGINE_DONE'); claude image: exit=$($c.Exit) done=$($c.Text -match 'INVENTORY_CLAUDE_DONE')"
foreach ($pair in @($e.Text, $c.Text)) {
  $secs = Split-Sections $pair
  foreach ($k in $secs.Keys) { $all[$k] = $secs[$k]; [System.IO.File]::WriteAllText((Join-Path $out $k), $secs[$k], $u8) }
}
"files written to build\params: $($all.Keys -join ', ')"

Section 'Versions'
foreach ($k in 'llama-server.version', 'unsloth.version', 'claude.version') { if ($all.Contains($k)) { "{0}: {1}" -f $k, (($all[$k] -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | ') } }

$summary = @()
Section 'llama-server options'
$lh = ''; if ($all.Contains('llama-server.help')) { $lh = $all['llama-server.help'] }
$lf = @(Get-Flags $lh)
$le = @([regex]::Matches($lh, 'LLAMA_ARG_[A-Z0-9_]+') | ForEach-Object { $_.Value } | Sort-Object -Unique)
Show-List 'option names' $lf
Show-List 'environment variables' $le
$summary += "llama-server: $($lf.Count) options, $($le.Count) LLAMA_ARG_* variables"

Section 'unsloth run options'
$uh = ''; if ($all.Contains('unsloth-run.help')) { $uh = $all['unsloth-run.help'] }
$uf = @(Get-Flags $uh)
Show-List 'option names' $uf
$summary += "unsloth run: $($uf.Count) options"

Section 'unsloth studio options'
$sh = ''; if ($all.Contains('unsloth-studio.help')) { $sh = $all['unsloth-studio.help'] }
$sf = @(Get-Flags $sh)
Show-List 'option names' $sf
$summary += "unsloth studio: $($sf.Count) options"

Section 'claude options'
$ch = ''; if ($all.Contains('claude.help')) { $ch = $all['claude.help'] }
$cf = @(Get-Flags $ch)
Show-List 'option names' $cf
$summary += "claude: $($cf.Count) options"

Section 'Summary'
$summary
$script:result = if ($lf.Count -ge 20 -and $uf.Count -ge 10 -and $cf.Count -ge 10) { 'OK' } else { 'THIN' }
if ($script:result -eq 'OK') { Finish 0 } else { 'One of the help texts looks empty or very short; see build\params.'; Finish 1 }