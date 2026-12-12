# tune-probe.ps1 (v2) - reload the model through Unsloth's API with different settings and measure speed.
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\tune-probe.ps1 [-Variants base,tb12,...]
# Known variants: base, tb12, tb12_ub1024, tb12_ub256, base_check, ngram_simple, ngram_map_k, ngram_mod, prio2, kvq8, t8 (see tests\tuning\bench_api.py)
param([string[]]$Variants = @('base', 'tb12', 'tb12_ub1024', 'tb12_ub256', 'base_check', 'ngram_simple', 'ngram_map_k', 'ngram_mod'))
$ErrorActionPreference = 'Continue'
$Variants = @($Variants | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
Start-Transcript -Path (Join-Path $here 'tune-probe-report.txt') -Force | Out-Null
$results = New-Object System.Collections.ArrayList
function Finish([int]$code) {
  & (Join-Path $here 'down.ps1') | Out-Null
  Write-Host ""
  Write-Host "=== SUMMARY (tokens per second; story = normal text, copy = code rewrite) ==="
  Write-Host ("{0,-13} {1,-8} {2,6} {3,11} {4,10} {5,10} {6,7}  {7}" -f 'variant', 'threads', 'ubatch', 'story-prompt', 'story-gen', 'copy-gen', 'load s', 'check')
  foreach ($x in $results) {
    if ($x.error) { Write-Host ("{0,-13} ERROR: {1}" -f $x.variant, $x.error) }
    else { Write-Host ("{0,-13} {1,-8} {2,6} {3,11} {4,10} {5,10} {6,7}  {7}" -f $x.variant, "$($x.applied.threads)/$($x.applied.threads_batch)", $x.applied.n_ubatch, $x.story_prompt_tps, $x.story_gen_tps, $x.copy_gen_tps, $x.load_s, $x.check) }
  }
  $okCount = @($results | Where-Object { -not $_.error }).Count
  Write-Host "RESULT: TUNE_PROBE_VARIANTS_OK=$okCount EXIT=$code"
  Write-Host "=== TUNE-PROBE COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}
$cfg = Load-CcoCfg
$file = if ($cfg['CCO_MODEL_FILE']) { $cfg['CCO_MODEL_FILE'] } else { 'Qwen2.5-7B-Instruct-Q4_K_M.gguf' }
$ctx = if ($cfg['CCO_ENGINE_CONTEXT']) { $cfg['CCO_ENGINE_CONTEXT'] } else { '32768' }
Section 'Engine'
& (Join-Path $here 'up.ps1')
if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 4) { Write-Host 'The engine did not start.'; Finish 1 }
$py = '/home/cco/.unsloth/studio/unsloth_studio/bin/python'
$bench = (Get-Content (Join-Path $CcoRoot 'tests\tuning\bench_api.py') -Raw) -replace "`r`n", "`n"
foreach ($v in $Variants) {
  Section "Variant $v (about 2.5 minutes)"
  $r = Run-Docker "exec -i -e CCO_MODEL_PATH=/models/$file -e CCO_CTX=$ctx $CcoContainer $py - $v" 1800 $bench 1
  $txt = $r.Text -replace 'sk-unsloth-[A-Za-z0-9_\-]+', '<key>'
  Write-Host (($txt -split "`n" | Where-Object { $_ -notmatch '^RESULT_JSON ' }) -join "`n")
  foreach ($line in ($txt -split "`n")) {
    if ($line -match '^RESULT_JSON (.+)$') { try { [void]$results.Add(($Matches[1] | ConvertFrom-Json)) } catch { Write-Host "could not parse: $line" } }
  }
  Write-Host "Host memory: $(Mem)"
  Start-Sleep -Seconds 10
}
if (@($results | Where-Object { -not $_.error }).Count -ge 1) { Finish 0 } else { Finish 1 }