# catalog-probe.ps1 - Step 38: read model metadata from the Hugging Face API for the seed list (no downloads).
# Usage (normal PowerShell window, internet needed): powershell -ExecutionPolicy Bypass -File .\catalog-probe.ps1 [-Seed <file>] [-NoDiscovery] [-BandwidthGBs 26]
# The "ceiling" is an upper bound for generation speed: memory bandwidth / bytes read per token (file size x active share for MoE models).
param([string]$Seed = '', [switch]$NoDiscovery, [double]$BandwidthGBs = 26, [string[]]$Terms = @('Qwen3.5', 'Qwen3.6', 'granite-4', 'SmolLM3', 'Devstral'))
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
Start-Transcript -Path (Join-Path $here 'catalog-probe-report.txt') -Force | Out-Null
$seedFile = if ($Seed) { $Seed } else { Join-Path $CcoRoot 'config\catalog-seed.txt' }
$found = 0
function Finish([int]$code) {
  Write-Host ""
  Write-Host "RESULT: CATALOG_REPOS_FOUND=$found EXIT=$code"
  Write-Host "=== CATALOG-PROBE COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}
function Get-Json([string]$url) { try { $r = Invoke-RestMethod -Uri $url -TimeoutSec 40; return $r } catch { return $null } }
function License-Of($info) {
  $l = @($info.tags | Where-Object { $_ -like 'license:*' } | Select-Object -First 1)
  if ($l.Count -and $l[0]) { return ($l[0] -replace '^license:', '') }
  if ($info.cardData -and $info.cardData.license) { return [string]$info.cardData.license }
  return '?'
}
if (-not (Test-Path $seedFile)) {
  $defaultSeed = @(
    '# Candidate repositories probed by catalog-probe.ps1: "repository | active parameters in billions (empty = dense model) | note".',
    '# catalog-probe.ps1 reads facts (licence, size, files) from Hugging Face; nothing is downloaded.',
    '# Repository names are guesses to be verified by the probe; edit freely.',
    'unsloth/Qwen3.5-4B-GGUF | | dense 4B, Qwen3.5 generation',
    'unsloth/Qwen3.5-9B-GGUF | | dense 9B, Qwen3.5 generation',
    'ibm-granite/granite-4.2-3b-GGUF | | dense 3B, IBM Granite 4.2',
    'ibm-granite/granite-4.2-8b-GGUF | | 8B, IBM Granite 4.2',
    'unsloth/SmolLM3-3B-GGUF | | dense 3B',
    'unsloth/Qwen3.5-35B-A3B-GGUF | 3 | mixture of experts, large',
    'unsloth/Qwen3.6-35B-A3B-MTP-GGUF | 3 | mixture of experts with multi-token prediction, large'
  )
  Ensure-CcoSeedFile $seedFile $defaultSeed
}
$probe = Get-Json 'https://huggingface.co/api/models/bartowski/Qwen2.5-7B-Instruct-GGUF'
if (-not $probe) { Write-Host 'Cannot reach the Hugging Face API (internet needed).'; Finish 2 }

Write-Host "Memory bandwidth assumed: $BandwidthGBs GB/s (measured on this machine: about 26)"
$quantRe = '(Q4_K_M|Q4_K_S|Q4_0|Q4_1|IQ4_XS|IQ4_NL|MXFP4|Q3_K_M|Q3_K_L|Q5_K_M|Q6_K|Q8_0)'
foreach ($line in Get-Content $seedFile) {
  $t = $line.Trim()
  if (-not $t -or $t.StartsWith('#')) { continue }
  $parts = $t -split '\|'
  $repo = $parts[0].Trim()
  $active = 0.0
  if ($parts.Count -gt 1 -and $parts[1].Trim()) { [void][double]::TryParse($parts[1].Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$active) }
  Write-Host ""
  $info = Get-Json "https://huggingface.co/api/models/$repo"
  if (-not $info) { Write-Host "$repo : NOT FOUND (wrong name?)"; continue }
  $found++
  $gg = $info.gguf
  $totalB = if ($gg -and $gg.total) { [double]$gg.total / 1e9 } else { 0.0 }
  $arch = if ($gg -and $gg.architecture) { $gg.architecture } else { '?' }
  $ctx = if ($gg -and $gg.context_length) { $gg.context_length } else { '?' }
  Write-Host ("{0}  license={1}  arch={2}  params={3:N2}B  context={4}  downloads={5}" -f $repo, (License-Of $info), $arch, $totalB, $ctx, $info.downloads)
  $share = 1.0
  if ($active -gt 0 -and $totalB -gt 0) { $share = [math]::Min(1.0, $active / $totalB); Write-Host ("   mixture of experts: about {0:N1}B of {1:N1}B parameters active per token (share {2:P0})" -f $active, $totalB, $share) }
  $tree = @(Get-Json "https://huggingface.co/api/models/$repo/tree/main")
  $files = @($tree | Where-Object { $_.path -like '*.gguf' -and $_.lfs } | ForEach-Object { [pscustomobject]@{ Name = $_.path; GB = [double]$_.lfs.size / 1GB } })
  if (-not $files.Count) { Write-Host '   no GGUF files at the repository root (sharded into folders?)'; continue }
  $show = @($files | Where-Object { $_.Name -match $quantRe } | Sort-Object GB | Select-Object -First 6)
  if (-not $show.Count) { $show = @($files | Sort-Object GB | Select-Object -First 4) }
  foreach ($f in $show) {
    $ceil = if ($f.GB -gt 0) { $BandwidthGBs / ($f.GB * $share) } else { 0 }
    Write-Host ("   {0,-52} {1,6:N2} GB   ceiling ~{2,5:N1} t/s" -f $f.Name, $f.GB, $ceil)
  }
}

if (-not $NoDiscovery) {
  Write-Host ""
  Write-Host "=== Discovery searches (most downloaded GGUF repositories) ==="
  foreach ($term in @($Terms | ForEach-Object { $_ -split ',' } | Where-Object { $_ })) {
    $res = @(Get-Json ("https://huggingface.co/api/models?search=" + [uri]::EscapeDataString($term) + "&filter=gguf&sort=downloads&direction=-1&limit=6"))
    Write-Host "[$term]"
    foreach ($m in $res) { if ($m.id) { Write-Host ("   {0,-62} downloads={1,-9} license={2}" -f $m.id, $m.downloads, (License-Of $m)) } }
  }
}
if ($found -ge 5) { Finish 0 } else { Finish 1 }