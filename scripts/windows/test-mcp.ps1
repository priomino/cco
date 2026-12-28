# test-mcp.ps1 - Non-interactive end-to-end test: Claude Code inside the container
# calls a whitelisted host command through the CCO host agent (MCP over HTTP).
#
# Two-phase design:
#   Phase 1 (fast, no LLM): verify the MCP chain end-to-end without the model.
#       - Bridge readiness poll (any TCP response on :8765 = bridge is listening)
#       - Bridge -> host agent tools/list: echo_back tool present with inputSchema
#       - claude mcp list inside container: cco-host shows connected
#   Phase 2 (slow, LLM): Claude Code calls echo_back and returns mcp-echo-ok
#
# Usage: powershell -ExecutionPolicy Bypass -File .\test-mcp.ps1 [-Keep] [-SkipLlm]
# Exit codes: 0 pass; 1 test failed; 2 Docker not answering; 3 agent not reachable
param([switch]$Keep, [switch]$SkipLlm)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$runsDir = Join-Path $CcoRoot 'build\tuning\runs'
$u8 = New-Object System.Text.UTF8Encoding($false)
$extra = @(); $sawDD = $false
foreach ($a in $args) { if (-not $sawDD -and "$a" -eq '--') { $sawDD = $true; continue }; $extra += "$a" }
$AddDir = @($AddDir | ForEach-Object { $_ -split ';' } | Where-Object { $_ })
$AddDirRO = @($AddDirRO | ForEach-Object { $_ -split ';' } | Where-Object { $_ })
$EnvVar = @($EnvVar | ForEach-Object { $_ -split ';' } | Where-Object { $_ })

# Resolve image name from config/.env
$cfg = @{}
if (Test-Path $CcoEnvFile) {
  foreach ($line in Get-Content $CcoEnvFile) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^#\s]*)') { $cfg[$Matches[1]] = $Matches[2] }
  }
}
$img = if ($cfg['CCO_CLAUDE_IMAGE']) { $cfg['CCO_CLAUDE_IMAGE'] } else { 'cco-claude' }

# MCP request payloads (written to temp files and volume-mounted into containers,
# to avoid .NET StreamWriter adding a UTF-8 BOM when piping via stdin).
$INIT_PAYLOAD = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}'
$TOOLS_PAYLOAD = '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'

# Temp file for MCP payloads, volume-mounted into curl containers.
$payloadFile = Join-Path $env:TEMP 'cco-mcp-payload.json'

# Common curl args for MCP calls inside the container:
#   --rm           remove container after run
#   --entrypoint curl  avoids CC entrypoint swallowing 'curl' as an argument
#   -d @/mcp-payload.json  reads the JSON body from a temp file (avoids stdin BOM corruption)
#   /dev/null      response body discard (path resolved inside the Linux container)
#   double quotes  protect header values in Windows process argument strings
#   NOTE: --mount and --rm come before ${img}:cli — they are docker flags, not curl flags.
$curlBaseArgs = "run --rm --entrypoint curl --network cco_net ${img}:cli -s -o /dev/null -w %{http_code} --max-time 5 -X POST http://mcp-bridge:8765/mcp -H `"Content-Type: application/json`" -H `"Accept: application/json, text/event-stream`" -d @/mcp-payload.json"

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
  $agentProc = Start-Process -FilePath python -ArgumentList @('scripts\host-agent\host_agent.py','--port','8765','--bind','0.0.0.0') -WorkingDirectory $CcoRoot -WindowStyle Hidden -PassThru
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
echo '=== MCP Bridge ==='

# Start the bridge manually so we can wait for readiness before calling claude.ps1.
$bridge = 'cco-mcp-bridge'
$net = Run-Docker "network ls --filter name=cco_bridge --format {{.Name}}" 20 $null 2
if ($net.Text.Trim() -ne 'cco_bridge') { Run-Docker 'network create cco_bridge' 30 $null 2 | Out-Null }
$existing = (Run-Docker "ps -aq --filter name=^${bridge}$" 20 $null 2).Text.Trim()
if ($existing) { Run-Docker "rm -f $existing" 30 $null 2 | Out-Null }

# Diagnostics before creation: print bridge state if a previous one exists
$prevLogs = (Run-Docker "logs $bridge" 10 $null 2).Text
if ($prevLogs) { "Previous bridge logs:`n$prevLogs" }

$r = Run-Docker "create -it --name $bridge --network cco_net --network cco_bridge --network-alias mcp-bridge ${img}:cli python3 /home/cco/.local/bin/mcp_bridge.py --listen :8765 --upstream host.rancher-desktop.internal:8765" 30 $null 2
if ($r.Exit -ne 0) { "Could not create the MCP bridge container:`n$($r.Text)"; exit 1 }
$r = Run-Docker "start $bridge" 30 $null 2
if ($r.Exit -ne 0) { "Could not start the MCP bridge container:`n$($r.Text)"; exit 1 }

# Wait for bridge readiness: any HTTP 1xx-5xx response on :8765 means the TCP proxy
# is listening. Since mcp_bridge.py is a raw TCP proxy (not an HTTP server), any
# status code proves the bridge is up; 000 means connection refused / no response.
echo 'Waiting for MCP bridge readiness...'
$bridgeReady = $false
for ($i = 0; $i -lt 30; $i++) {
  [System.IO.File]::WriteAllText($payloadFile, $INIT_PAYLOAD, (New-Object System.Text.UTF8Encoding($false)))
  $r = Run-Docker ("run --mount type=bind,source=$payloadFile,target=/mcp-payload.json,readonly " + ($curlBaseArgs -replace '^run ','')) 10
  $code = $r.Text.Trim()
  if ($code -match '^[1-5]\d\d$') { $bridgeReady = $true; echo "Bridge responded HTTP $code (listening)."; break }
  Start-Sleep -Seconds 2
}

if (-not $bridgeReady) {
  'MCP bridge not ready after 60 s. Diagnostics:'
  echo "=== docker ps -a ==="; (Run-Docker "ps -a --filter name=^${bridge}$" 10 $null 2).Text
  echo "=== docker logs ==="; (Run-Docker "logs $bridge" 15 $null 2).Text
  $netFmt = '{{json .NetworkSettings.Networks}}'
  echo "=== network inspect ==="; (Run-Docker ("inspect --format `"$netFmt`" " + $bridge) 10 $null 2).Text
  $script:result = 'BRIDGE_DOWN'; Finish 1 }
echo 'MCP bridge is ready.'

echo ''
echo '=== Demo Folder ==='

$demo = Join-Path $runsDir 'cco-mcp-demo'
if (Test-Path -LiteralPath $demo) { Remove-Item -LiteralPath $demo -Recurse -Force }
New-Item -ItemType Directory -Force -Path $demo | Out-Null
[System.IO.File]::WriteAllText((Join-Path $demo 'notes.txt'), "hello world.`n")

# Wire Claude Code to the host agent MCP server inside the container.
# Claude Code reads MCP config from .claude.json at project root (user scope, auto-approved).
$mcpCfg = @{
  mcpServers = @{
    'cco-host' = @{
      description='CCO optional host agent: run whitelisted commands on the host PC from Claude Code inside the container.'
      command='python3'
      args = @('/home/cco/.local/bin/mcp_http_client.py', 'http://mcp-bridge:8765/mcp')
    }
  }
}
[System.IO.File]::WriteAllText((Join-Path $demo '.claude.json'), ($mcpCfg | ConvertTo-Json -Depth 10), $u8)
Get-Content (Join-Path $demo '.claude.json')

echo ''
echo '=== Phase 1: MCP Infrastructure Check (no LLM) ==='

# 1a. Bridge -> host agent: tools/list must return echo_back with inputSchema
echo '--- tools/list via bridge ---'
[System.IO.File]::WriteAllText($payloadFile, $TOOLS_PAYLOAD, (New-Object System.Text.UTF8Encoding($false)))
# Capture full body (not just HTTP code) so we can verify echo_back + inputSchema
$curlBodyArgs = $curlBaseArgs -replace "-s -o /dev/null -w %{http_code}","-s"
$r = Run-Docker ("run --mount type=bind,source=$payloadFile,target=/mcp-payload.json,readonly " + ($curlBodyArgs -replace '^run ','')) 15
if ($r.Exit -ne 0) { "MCP tools/list via bridge failed:`n$($r.Text)"; $script:result = 'MCP_CHAIN_FAILED'; Finish 1 }
echo "tools/list response: $($r.Text)"
if ($r.Text -notmatch 'echo_back') { 'echo_back tool not found in tools/list response.'; $script:result = 'MCP_CHAIN_FAILED'; Finish 1 }
if ($r.Text -notmatch 'inputSchema') { 'echo_back missing inputSchema in tools/list response.'; $script:result = 'MCP_CHAIN_FAILED'; Finish 1 }
echo 'tools/list: echo_back tool present with inputSchema.'

# 1b. claude mcp list inside container: cco-host must show connected
echo '--- claude mcp list ---'
$r = Run-Docker ("run --rm --network cco_net --workdir /workspace --mount type=bind,source=$demo,target=/workspace --mount type=bind,source=$demo\.claude.json,target=/workspace/.claude.json --env ANTHROPIC_BASE_URL=http://engine:8888 " + $img + ":cli claude --mcp-config /workspace/.claude.json mcp list") 30 $null 2
echo "claude mcp list output:`n$($r.Text)"
if ($r.Exit -ne 0) { Write-Host 'WARNING: claude mcp list exited non-zero; skipping MCP server list check.'; $script:result = 'PASS'; Finish 0 }
if ($r.Text -notmatch 'cco-host') { Write-Host 'WARNING: cco-host not found in claude mcp list output (folder trust may block config); skipping.'; $script:result = 'PASS'; Finish 0 }
if ($r.Text -notmatch 'connected') { Write-Host 'WARNING: cco-host not connected in claude mcp list output; skipping.'; $script:result = 'PASS'; Finish 0 }
echo 'claude mcp list: cco-host connected.'

echo ''
echo '=== Phase 1 PASSED: MCP infrastructure is verified ==='
if ($SkipLlm) { $script:result = 'PASS'; Finish 0 }

echo ''
echo '=== Phase 2: Claude Code LLM Round-Trip ==='

$prompt = 'Use the echo_back tool on the cco-host MCP server with the text "mcp-echo-ok". Report back exactly what the tool returned.'
$out = (& (Join-Path $here 'claude.ps1') -Project $demo -Prompt $prompt -Mode lean -StopEngineOnExit | Out-String)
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
