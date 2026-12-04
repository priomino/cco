# test-mcp.ps1 - Non-interactive end-to-end test: Claude Code inside the container
# calls a whitelisted host command through the CCO host agent (MCP over HTTP).
# Usage: powershell -ExecutionPolicy Bypass -File .\test-mcp.ps1 [-Keep]
# Exit codes: 0 pass; 1 test failed; 2 Docker not answering; 3 agent not reachable
param([switch]$Keep)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
Start-Transcript -Path (Join-Path $here 'test-mcp-report.txt') -Force | Out-Null
$script:result = 'NOT RUN'
function Finish([int]$code) {
  & (Join-Path $here 'down.ps1') | Out-Null
  Write-Host ""
  Write-Host ("RESULT: MCP_TEST=$script:result EXIT=$code")
  Write-Host '=== TEST-MCP COMPLETE ==='
  try { Stop-Transcript | Out-Null } catch {}
  exit $code
}

echo '=== Host agent ==='

$agentPort = 8765
$agentUrl = "http://127.0.0.1:$agentPort/mcp"

# Start the host agent if it is not already answering
$alreadyUp = $false
try {
  $r = Invoke-RestMethod -Uri $agentUrl -Method Post -Body ('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}') -ContentType 'application/json' -TimeoutSec 5
  $alreadyUp = $true
} catch { $alreadyUp = $false }

$agentProc = $null
if (-not $alreadyUp) {
  echo 'Starting host agent on port 8765...'
  $agentProc = Start-Process -FilePath python -ArgumentList @('scripts\host-agent\host_agent.py','--port','8765','--bind','127.0.0.1') -WorkingDirectory $CcoRoot -WindowStyle Hidden -PassThru
  Start-Sleep -Seconds 3
  try {
    $r = Invoke-RestMethod -Uri $agentUrl -Method Post -Body ('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}') -ContentType 'application/json' -TimeoutSec 10
    $alreadyUp = $true
  } catch { $alreadyUp = $false }
}
if (-not $alreadyUp) { 'Host agent is not answering on port 8765. Start it and run again.'; $script:result = 'AGENT_DOWN'; Finish 3 }
echo 'Host agent is answering.'

echo ''
echo '=== Stack ==='

$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { 'Docker is not answering.'; $script:result = 'DOCKER_DOWN'; Finish 2 }

if (-not (Test-Path $CcoEnvFile)) { 'config\.env missing; run install first.'; $script:result = 'ENV_MISSING'; Finish 3 }

# Ensure engine is running with the model loaded
if (-not (Ensure-CcoEngine 300)) { 'The engine did not start.'; $script:result = 'ENGINE_FAILED'; Finish 1 }

echo ''
echo '=== Claude Code non-interactive MCP test ==='

$demo = Join-Path (Split-Path $CcoRoot -Parent) 'cco-mcp-demo'
if (Test-Path -LiteralPath $demo) { Remove-Item -LiteralPath $demo -Recurse -Force }
New-Item -ItemType Directory -Force -Path $demo | Out-Null
[System.IO.File]::WriteAllText((Join-Path $demo 'notes.txt'), "hello world.`n")

$prompt = 'Use the echo_back tool on the cco-host MCP server with the text "mcp-echo-ok". Report back exactly what the tool returned.'
$out = (& (Join-Path $here 'claude.ps1') -Project $demo -Prompt $prompt -Mode bare -StopEngineOnExit | Out-String)
$rc = $LASTEXITCODE
echo "$out"

echo ''
echo '=== Verification ==='

# The agent should have echoed back 'mcp-echo-ok'
$echoOk = $out -match 'mcp-echo-ok'
$notesOk = $false
if (Test-Path (Join-Path $demo 'notes.txt')) { $notes = Get-Content (Join-Path $demo 'notes.txt') -Raw; $notesOk = $true }

"echo_back returned mcp-echo-ok: $echoOk"
"claude.ps1 exit code: $rc"

if ($rc -eq 0 -and $echoOk) { $script:result = 'PASS'; Finish 0 } else { $script:result = 'FAIL'; Finish 1 }
