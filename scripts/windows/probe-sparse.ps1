# probe-sparse.ps1 - read-only look for candidates that could reach a higher generation speed (sparse models with few active parameters, MTP files,
# small draft models) and for the speculation options of the engine's llama-server. No downloads; nothing is changed.
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\probe-sparse.ps1 [-SkipEngine]
param([switch]$SkipEngine, [switch]$OnlyEngine, [string]$Search = '')
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
function Get-Json([string]$url) { try { return (Invoke-RestMethod -Uri $url -TimeoutSec 40 -UseBasicParsing) } catch { return $null } }

$queries = if ($OnlyEngine) { @() } elseif ($Search) { @($Search -split ';') } else { @('Granite-4.0-H-Tiny', 'LFM2-8B-A1B', 'SmallThinker-4BA0.6B', 'Qwen3.5-4B-MTP', 'Qwen3-0.6B', 'Qwen3.8') }
foreach ($q in $queries) {
  Write-Host ""
  Write-Host "=== search: $q ==="
  $u = 'https://huggingface.co/api/models?search=' + [uri]::EscapeDataString($q) + '&filter=gguf&sort=downloads&direction=-1&limit=5'
  $res = Get-Json $u
  if (-not $res) { 'no answer from the Hugging Face API'; continue }
  $top = @()
  foreach ($m in @($res)) {
    $lic = (@($m.tags) | Where-Object { $_ -like 'license:*' } | Select-Object -First 1) -replace '^license:', ''
    '{0,-58} downloads {1,9}  licence {2}' -f $m.id, $m.downloads, $lic
    $top += [string]$m.id
  }
  foreach ($id in ($top | Select-Object -First 2)) {
    $d = Get-Json ("https://huggingface.co/api/models/$id" + '?blobs=true')
    if (-not $d) { continue }
    "  files of ${id}:"
    $files = @($d.siblings | Where-Object { $_.rfilename -like '*.gguf' -and $_.rfilename -match '(Q4_K_M|Q4_0|IQ4_XS|Q3_K_M|MXFP4|Q8_0|BF16|F16)' -and $_.rfilename -notmatch 'mmproj' })
    foreach ($fl in ($files | Select-Object -First 8)) { '    {0,-62} {1,7:N2} GB' -f $fl.rfilename, ($fl.size / 1GB) }
    "    gguf total parameters: $($d.gguf.total)"
  }
}

if (-not $SkipEngine) {
  Write-Host ""
  Write-Host "=== speculation options of the engine's llama-server ==="
  $cfg = Load-CcoCfg
  $img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
  $sh = @(
    'bin=$(find / -xdev -name llama-server -type f 2>/dev/null | head -1)',
    'echo "BIN=$bin"',
    '"$bin" --version 2>&1 | head -3',
    '"$bin" --help 2>&1 | grep -n -i -E ''spec|draft|-md |lookup|ngram|mtp'' | head -70'
  ) -join "`n"
  $r = Run-Docker "run --rm -i --entrypoint sh ${img}:cpu -s" 180 $sh 1
  if ($r.TimedOut) { 'The engine image did not answer in time.' } else { $r.Text.Trim() }
}
""
"RESULT: PROBE_SPARSE=DONE"
exit 0