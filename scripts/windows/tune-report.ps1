# tune-report.ps1 - one table from build\tuning\results.jsonl.
# Usage: powershell -ExecutionPolicy Bypass -File .\tune-report.ps1 [-Since 2026-10-24T00:00:00]
param([string]$Since = '')
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$f = Join-Path $CcoRoot 'build\tuning\results.jsonl'
if (-not (Test-Path $f)) { 'No results yet.'; exit 0 }
$recs = @(Get-Content $f | Where-Object { $_.Trim() } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
if ($Since) { $recs = @($recs | Where-Object { [string]$_.date -ge $Since }) }
"=== TUNING REPORT (tokens per second; story = normal text, copy = code rewrite) ==="
"{0,-40} {1,-12} {2,5} {3,7} | {4,8} {5,9} {6,9} {7,10} {8,9}" -f 'candidate file', 'status', 'sem%', 'task s', 'base gen', 'tb12 prm', 'kv8c16 gn', 'ngram copy', 'ngram gen'
foreach ($r in $recs) {
  $sp = @{}
  foreach ($s in @($r.speed)) { if ($s.variant) { $sp[$s.variant] = $s } }
  function Pick($v, $prop) { if ($sp.ContainsKey($v) -and -not $sp[$v].error) { return $sp[$v].$prop } else { return '-' } }
  $sem = if ($null -ne $r.gate.semantic_rate) { $r.gate.semantic_rate } else { '-' }
  $tsk = if ($null -ne $r.gate.file_seconds) { $r.gate.file_seconds } else { '-' }
  "{0,-40} {1,-12} {2,5} {3,7} | {4,8} {5,9} {6,9} {7,10} {8,9}" -f $r.file, $r.status, $sem, $tsk, (Pick 'base' 'story_gen_tps'), (Pick 'tb12' 'story_prompt_tps'), (Pick 'kv8_ctx16' 'story_gen_tps'), (Pick 'ngram_simple' 'copy_gen_tps'), (Pick 'ngram_simple' 'story_gen_tps')
}