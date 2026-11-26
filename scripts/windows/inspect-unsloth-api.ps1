# inspect-unsloth-api.ps1 - Step 33: Unsloth's load request schema and extra-argument handling (read-only, no network, no engine).
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\inspect-unsloth-api.ps1
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
$cfg = Load-CcoCfg
$img = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { 'Docker is not answering.'; exit 2 }
$x = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cpu" 20 $null 2
if ($x.Exit -ne 0) { "Image ${img}:cpu not found."; exit 3 }
$scan = Run-Docker "run --rm -i --network none ${img}:cpu bash -s" 120 ((Get-Content (Join-Path $CcoRoot 'tests\params\inspect-unsloth-load.sh') -Raw) -replace "`r`n", "`n") 2
$scan.Text
$dir = Join-Path $CcoRoot 'build\params'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
[System.IO.File]::WriteAllText((Join-Path $dir 'unsloth-load-schema.txt'), $scan.Text, (New-Object System.Text.UTF8Encoding($false)))
$ok = $scan.Text -match 'SCHEMA_SCAN_DONE'
"RESULT: SCHEMA_SCAN=$(if ($ok) { 'OK' } else { 'INCOMPLETE' })"
if ($ok) { exit 0 } else { exit 1 }