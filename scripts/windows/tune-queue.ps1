# tune-queue.ps1 - run the candidates of config\tune-queue.txt one after another (download, speed variants, gate, delete).
# Usage (normal PowerShell window; do not use the computer meanwhile): powershell -ExecutionPolicy Bypass -File .\tune-queue.ps1 [-Max 2] [-Queue <file>]
# The full output of each candidate goes to build\tuning\log-<file>.txt; only its summary is shown here.
param([int]$Max = 0, [string]$Queue = '')
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$qf = if ($Queue) { $Queue } else { Join-Path $CcoRoot 'config\tune-queue.txt' }
if (-not (Test-Path $qf)) {
  $defaultQueue = @(
    '# Candidate queue for tune-queue.ps1: "repository | file". One per line; each candidate is downloaded, tested and deleted again.',
    '# MoE/MTP candidates first: few active params (3B) read less per token, the only route past the ~11 t/s dense-model ceiling.',
    'unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF | Qwen3-Coder-30B-A3B-Instruct-UD-TQ1_0.gguf',
    'unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF | Qwen3-Coder-30B-A3B-Instruct-UD-IQ1_M.gguf',
    'unsloth/Qwen3.6-35B-A3B-MTP-GGUF | Qwen3.6-35B-A3B-UD-IQ1_M.gguf',
    'unsloth/Qwen3.5-35B-A3B-GGUF | Qwen3.5-35B-A3B-UD-IQ2_XXS.gguf',
    'empero-ai/Qwen3.8-35B-A3B-Distill-GGUF | Qwen3.8-35B-A3B-IQ2_M.gguf',
    'unsloth/Qwen3.5-4B-GGUF | Qwen3.5-4B-Q4_K_M.gguf',
    'ibm-granite/granite-4.2-3b-GGUF | granite-4.2-3b-Q4_K_M.gguf',
    'unsloth/SmolLM3-3B-GGUF | SmolLM3-3B-Q4_K_M.gguf',
    'unsloth/Qwen3-1.7B-GGUF | Qwen3-1.7B-Q4_K_M.gguf',
    'unsloth/Qwen3-4B-Instruct-2507-GGUF | Qwen3-4B-Instruct-2507-IQ4_XS.gguf'
  )
  Ensure-CcoSeedFile $qf $defaultQueue
}
$items = @(Get-Content $qf | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') } | ForEach-Object {
    $p = $_ -split '\|'
    if ($p.Count -ge 2) { [pscustomobject]@{ Repo = $p[0].Trim(); File = $p[1].Trim() } }
  })
if ($Max -gt 0) { $items = @($items | Select-Object -First $Max) }
$logDir = Join-Path $CcoRoot 'build\tuning'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$startAll = Get-Date
Write-Host "Queue: $($items.Count) candidate(s), started $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Free commit $(Get-CcoFreeCommitGiB) GiB."
$i = 0
foreach ($it in $items) {
  $i++
  Write-Host ""
  Write-Host "=== Candidate $i of $($items.Count): $($it.File)  (started $(Get-Date -Format 'HH:mm')) ==="
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $out = (& (Join-Path $here 'tune-candidate.ps1') -Repo $it.Repo -File $it.File *>&1 | Out-String)
  $code = $LASTEXITCODE
  $log = Join-Path $logDir ("log-" + $it.File + ".txt")
  [System.IO.File]::WriteAllText($log, $out, $u8)
  $lines = @($out -split "`n")
  $idx = -1
  for ($k = 0; $k -lt $lines.Count; $k++) { if ($lines[$k] -match '^=== SUMMARY for ') { $idx = $k } }
  if ($idx -ge 0) { $lines[$idx..($lines.Count - 1)] | Where-Object { $_.Trim() } | ForEach-Object { Write-Host $_.TrimEnd() } }
  else { Write-Host 'No summary found; last lines:'; $lines | Select-Object -Last 12 | ForEach-Object { Write-Host $_.TrimEnd() } }
  Write-Host ("exit code {0}, {1} min; full output: {2}" -f $code, [int]($sw.Elapsed.TotalMinutes), $log)
  Start-Sleep -Seconds 20
}
Write-Host ""
Write-Host ("Queue finished after {0} minutes." -f [int]((Get-Date) - $startAll).TotalMinutes)
& (Join-Path $here 'tune-report.ps1') -Since $startAll.ToString('s')