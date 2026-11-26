# fetch-model.ps1 - download one GGUF file from Hugging Face into the cco_models volume and verify its SHA-256.
# Usage (normal PowerShell window, internet needed):
#   powershell -ExecutionPolicy Bypass -File .\fetch-model.ps1 -Repo bartowski/Qwen2.5-0.5B-Instruct-GGUF -File Qwen2.5-0.5B-Instruct-Q4_K_M.gguf [-Sha256 <hex>] [-Force]
# The expected checksum is taken from the Hugging Face API unless -Sha256 is given. Partial downloads are resumed.
param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][string]$File, [string]$Sha256 = '', [switch]$Force)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
Start-Transcript -Path (Join-Path $here 'fetch-model-report.txt') -Force | Out-Null
$script:result = 'NOT RUN'
function Finish([int]$code) {
  Write-Host ""
  Write-Host "RESULT: FETCH_RESULT=$script:result EXIT=$code"
  Write-Host "=== FETCH-MODEL COMPLETE ==="
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}
if ($Repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') { Write-Host 'Invalid -Repo (expected owner/name).'; $script:result = 'BAD_ARGUMENT'; Finish 3 }
if ($File -notmatch '^[A-Za-z0-9._-]+\.gguf$') { Write-Host 'Invalid -File (expected a plain .gguf file name).'; $script:result = 'BAD_ARGUMENT'; Finish 3 }
$cfg = Load-CcoCfg
$img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { Write-Host 'Docker is not answering.'; $script:result = 'DOCKER_DOWN'; Finish 2 }
$x = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cpu" 20 $null 2
if ($x.Exit -ne 0) { Write-Host "Image ${img}:cpu not found; run install.ps1 first."; $script:result = 'IMAGE_MISSING'; Finish 3 }
[void](Run-Docker 'volume create --label com.claude-code-offline.project=cco cco_models' 30 $null 2)

Section 'Expected checksum'
$expected = $Sha256.ToLower(); $expSize = 0
if (-not $expected) {
  try {
    $tree = Invoke-RestMethod -Uri "https://huggingface.co/api/models/$Repo/tree/main" -TimeoutSec 30
    $entry = @($tree | Where-Object { $_.path -eq $File }) | Select-Object -First 1
    if ($entry -and $entry.lfs) { $expected = $entry.lfs.oid.ToLower(); $expSize = [int64]$entry.lfs.size }
    elseif (-not $entry) { Write-Host "File $File not found in $Repo (check the name)."; $script:result = 'NOT_FOUND'; Finish 4 }
  } catch { Write-Host "Could not read the Hugging Face API: $($_.Exception.Message)" }
}
if ($expected) { Write-Host "expected sha256: $expected$(if ($expSize) { ", $([math]::Round($expSize / 1MB, 1)) MB" })" } else { Write-Host 'No expected checksum available; the computed one will be printed.' }

Section 'Download'
$have = Run-Docker "run --rm -v cco_models:/models:ro ${img}:cpu sh -c `"stat -c %s /models/$File 2>/dev/null || echo 0`"" 60 $null 2
$haveSize = 0; [void][int64]::TryParse($have.Text.Trim(), [ref]$haveSize)
if ($haveSize -gt 0 -and -not $Force -and (-not $expSize -or $haveSize -eq $expSize)) { Write-Host "Already in the volume ($([math]::Round($haveSize / 1MB, 1)) MB); verifying only." }
else {
  $cmd = "curl -sS -L --fail --retry 3 --retry-delay 5 -C - -o /models/$File.part https://huggingface.co/$Repo/resolve/main/$File && mv /models/$File.part /models/$File && chmod 644 /models/$File"
  $d = Run-Docker "run --rm --user 0:0 -v cco_models:/models ${img}:cpu sh -c `"$cmd`"" 3600 $null 1
  if ($d.Exit -ne 0) { Write-Host "Download failed (exit $($d.Exit)): $($d.Text)"; $script:result = 'DOWNLOAD_FAILED'; Finish 1 }
  Write-Host 'Download finished.'
}

Section 'Verify'
$h = Run-Docker "run --rm -v cco_models:/models:ro ${img}:cpu sha256sum /models/$File" 900 $null 1
$actual = ($h.Text.Trim() -split '\s+')[0].ToLower()
$sz = (Run-Docker "run --rm -v cco_models:/models:ro ${img}:cpu stat -c %s /models/$File" 60 $null 2).Text.Trim()
Write-Host "file: $File, $sz bytes, sha256 $actual"
if ($expected -and $actual -ne $expected) { Write-Host 'CHECKSUM MISMATCH.'; $script:result = 'CHECKSUM_MISMATCH'; Finish 1 }
$script:result = if ($expected) { 'OK_VERIFIED' } else { 'OK_UNVERIFIED' }
Write-Host "MODEL OK file=$File bytes=$sz verified=$(if ($expected) { 'yes' } else { 'no' }) volume=cco_models"
Finish 0