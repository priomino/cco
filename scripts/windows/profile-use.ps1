# profile-use.ps1 - activate an engine profile: download its model if needed, point config\.env at it, copy it to config\profile.json.
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\profile-use.ps1 -List
#                                   powershell -ExecutionPolicy Bypass -File .\profile-use.ps1 -Name fast-4b-32k [-RemoveOld]
#                                   powershell -ExecutionPolicy Bypass -File .\profile-use.ps1 -Clear
# -RemoveOld deletes the previously configured model file from the model volume (only when it differs from the profile's model).
param([string]$Name = '', [switch]$List, [switch]$Clear, [switch]$RemoveOld)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$dir = Join-Path $CcoRoot 'config\profiles'
$active = Join-Path $CcoRoot 'config\profile.json'
function Set-EnvKey([string]$key, [string]$value) {
  $raw = if (Test-Path $CcoEnvFile) { [System.IO.File]::ReadAllText($CcoEnvFile) } else { '' }
  $line = "$key=$value"
  if ($raw -match "(?m)^\s*$key\s*=.*$") { $raw = [regex]::Replace($raw, "(?m)^\s*$key\s*=.*$", $line) } else { $raw = $raw.TrimEnd() + "`n$line`n" }
  [System.IO.File]::WriteAllText($CcoEnvFile, $raw, $u8)
}
if ($Clear) {
  if (Test-Path $active) { Remove-Item -LiteralPath $active -Force; 'Active profile removed: the engine runs with its default settings.' } else { 'No active profile.' }
  exit 0
}
if ($List -or -not $Name) {
  $cur = Get-CcoProfile
  "Active profile: $(if ($cur) { $cur.name } else { '(none)' })"
  Get-ChildItem $dir -Filter *.json | ForEach-Object { $p = Get-Content $_.FullName -Raw | ConvertFrom-Json; "  {0,-14} {1}" -f $p.name, $p.description }
  exit 0
}
if ($Name -notmatch '^[A-Za-z0-9._-]+$') { 'Invalid profile name.'; exit 3 }
$src = Join-Path $dir "$Name.json"
if (-not (Test-Path $src)) { "No such profile: $src (use -List)"; exit 3 }
$p = Get-Content $src -Raw | ConvertFrom-Json
$file = [string]$p.model.file; $repo = [string]$p.model.repo; $ctx = [int]$p.context
if ($file -notmatch '^[A-Za-z0-9._-]+\.gguf$' -or $repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' -or $ctx -lt 2048) { 'The profile is invalid (model file, repository or context).'; exit 3 }
$cfg = Load-CcoCfg
$img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$oldFile = if ($cfg['CCO_MODEL_FILE']) { $cfg['CCO_MODEL_FILE'] } else { 'Qwen2.5-7B-Instruct-Q4_K_M.gguf' }
$x = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($x.TimedOut -or $x.Exit -ne 0) { 'Docker is not answering.'; exit 2 }
Section "Model $file"
$have = Run-Docker "run --rm -v cco_models:/models:ro ${img}:cpu sh -c `"stat -c %s /models/$file 2>/dev/null || echo 0`"" 60 $null 2
$sz = 0; [void][int64]::TryParse($have.Text.Trim(), [ref]$sz)
if ($sz -gt 100MB) { "Already in the model volume ($([math]::Round($sz / 1GB, 2)) GB)." }
else {
  & (Join-Path $here 'fetch-model.ps1') -Repo $repo -File $file | Out-Host
  if ($LASTEXITCODE -ne 0) { 'The model download failed; nothing was changed.'; exit 1 }
}
Section 'Configuration'
Set-EnvKey 'CCO_MODEL_REPO' $repo
Set-EnvKey 'CCO_MODEL_FILE' $file
Set-EnvKey 'CCO_MODEL_SHA256' ''
Set-EnvKey 'CCO_ENGINE_CONTEXT' "$ctx"
[System.IO.File]::WriteAllText($active, (Get-Content $src -Raw), $u8)
"config\.env: CCO_MODEL_FILE=$file, CCO_ENGINE_CONTEXT=$ctx; active profile: $($p.name)"
if ($RemoveOld -and $oldFile -ne $file) {
  $rm = Run-Docker "run --rm --user 0:0 -v cco_models:/models ${img}:cpu rm -f /models/$oldFile" 120 $null 2
  $ls = (Run-Docker "run --rm -v cco_models:/models:ro ${img}:cpu ls /models" 60 $null 2).Text.Trim()
  "Old model removal: exit $($rm.Exit). Files in the volume: $(($ls -split '\s+') -join ', ')"
} elseif ($oldFile -ne $file) { "The previous model ($oldFile) is still in the volume; add -RemoveOld to delete it." }
"Done. Start the engine with up.ps1 or claude.ps1; the profile is applied after it starts."
exit 0