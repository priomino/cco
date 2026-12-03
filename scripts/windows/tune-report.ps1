# tune-report.ps1 (v2) - one table from build\tuning\results.jsonl with the best speeds per candidate and the verdict against config\tune-target.json.
# Usage: powershell -ExecutionPolicy Bypass -File .\tune-report.ps1 [-Since 2026-10-24T00:00:00]
param([string]$Since = '')
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$f = Join-Path $CcoRoot 'build\tuning\results.jsonl'
if (-not (Test-Path $f)) { 'No results yet.'; exit 0 }
$target = 10.0
$tf = Join-Path $CcoRoot 'config\tune-target.json'
if (Test-Path $tf) { try { $tj = Get-Content $tf -Raw | ConvertFrom-Json; if ($tj.generation_tps) { $target = [double]$tj.generation_tps } } catch { } }
$recs = @(Get-Content $f | Where-Object { $_.Trim() } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
if ($Since) { $recs = @($recs | Where-Object { [string]$_.date -ge $Since }) }
"=== TUNING REPORT (tokens per second; best = highest over the speed variants; target for normal-text generation: $target) ==="
"{0,-42} {1,-10} {2,5} {3,6} | {4,8} {5,10} {6,9} | {7}" -f 'candidate file', 'status', 'sem%', 'task s', 'gen best', 'prompt best', 'code best', 'target'
$passing = @()
foreach ($r in $recs) {
  $g = 0.0; $p = 0.0; $c = 0.0
  foreach ($s in @($r.speed)) {
    if ($s.variant -and -not $s.error) {
      if ($null -ne $s.story_gen_tps -and [double]$s.story_gen_tps -gt $g) { $g = [double]$s.story_gen_tps }
      if ($null -ne $s.story_prompt_tps -and [double]$s.story_prompt_tps -gt $p) { $p = [double]$s.story_prompt_tps }
      if ($null -ne $s.copy_gen_tps -and [double]$s.copy_gen_tps -gt $c) { $c = [double]$s.copy_gen_tps }
    }
  }
  $sem = if ($null -ne $r.gate.semantic_rate) { $r.gate.semantic_rate } else { '-' }
  $tsk = if ($null -ne $r.gate.file_seconds) { $r.gate.file_seconds } else { '-' }
  $meets = ($g -ge $target)
  "{0,-42} {1,-10} {2,5} {3,6} | {4,8} {5,10} {6,9} | {7}" -f $r.file, $r.status, $sem, $tsk, [math]::Round($g, 1), [math]::Round($p, 1), [math]::Round($c, 1), $(if ($meets) { 'meets' } else { 'below' })
  if ($r.status -eq 'PASS') { $passing += [pscustomobject]@{ File = $r.file; Gen = $g; Meets = $meets } }
}
""
$ok = @($passing | Where-Object { $_.Meets })
if ($ok.Count) { "Passing the gate and meeting the target of ${target}: " + (($ok | ForEach-Object { "$($_.File) ($([math]::Round($_.Gen, 1)) t/s)" }) -join ', ') }
elseif ($passing.Count) { $b = $passing | Sort-Object Gen -Descending | Select-Object -First 1; "Target of $target t/s NOT met by any candidate that passes the gate. Best passing: $($b.File) with $([math]::Round($b.Gen, 1)) t/s." }
else { 'No candidate has passed the gate yet.' }