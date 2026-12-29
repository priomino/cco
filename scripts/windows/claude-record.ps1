# claude-record.ps1 - launch Claude Code through the replay.py record proxy.
#
# Configures a Claude Code container that shares the engine container's network
# namespace, so ANTHROPIC_BASE_URL=http://127.0.0.1:9999 reaches the record
# proxy running inside cco-engine-cpu. The proxy injects the engine's real
# Authorization header when forwarding to 127.0.0.1:8888, so Claude Code uses a
# dummy ANTHROPIC_AUTH_TOKEN and the real key never enters the container.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File .\claude-record.ps1 [-Project <folder>] [-Mode bare|lean|full] [-Prompt "<text>"]
#
#   no -Prompt : interactive Claude Code in this terminal (multi-turn, for recording)
#   -Prompt   : non-interactive single turn, prints the answer and exits
#
# Prerequisites (run once before this):
#   powershell -ExecutionPolicy Bypass -File .\test-replay.ps1 -Record
#   (leaves the record proxy + forwarder sidecar running on port 9999)
#
[CmdletBinding(PositionalBinding = $false)]
param(
  [Parameter(Position = 0)][string]$Project,
  [string]$Prompt,
  [string]$Mode,
  [switch]$KeepEngine,
  [switch]$StopEngineOnExit
)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$extra = @(); $sawDD = $false
foreach ($a in $args) { if (-not $sawDD -and "$a" -eq '--') { $sawDD = $true; continue }; $extra += "$a" }

function Resolve-Dir([string]$p) {
  if (-not (Test-Path -LiteralPath $p -PathType Container)) { Write-Host "Folder not found: $p"; return $null }
  $r = (Resolve-Path -LiteralPath $p).ProviderPath
  if ($r.StartsWith('\\') -or $r.Length -le 3) { Write-Host "Folder not allowed (network path or whole drive): $r"; return $null }
  return $r
}
function Split-ArgString([string]$s) {
  $out = New-Object System.Collections.ArrayList
  $sb = New-Object System.Text.StringBuilder
  $q = [char]0; $inTok = $false
  foreach ($ch in $s.ToCharArray()) {
    if ($q -ne [char]0) {
      if ($ch -eq $q) { $q = [char]0 } else { [void]$sb.Append($ch) }
    } elseif ($ch -eq [char]34 -or $ch -eq [char]39) { $q = $ch; $inTok = $true }
    elseif ([char]::IsWhiteSpace($ch)) { if ($inTok -or $sb.Length) { [void]$out.Add($sb.ToString()); [void]$sb.Clear(); $inTok = $false } }
    else { [void]$sb.Append($ch); $inTok = $true }
  }
  if ($q -ne [char]0) { throw 'Unbalanced quote in ClaudeArgs' }
  if ($inTok -or $sb.Length) { [void]$out.Add($sb.ToString()) }
  return $out.ToArray()
}
if (-not $Project) { $Project = (Get-Location).Path }
$Project = Resolve-Dir $Project
if (-not $Project) { exit 3 }

$cfg = @{}
if (Test-Path $CcoEnvFile) {
  foreach ($line in Get-Content $CcoEnvFile) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^#\s]*)') { $cfg[$Matches[1]] = $Matches[2] }
  }
}
$img   = if ($cfg['CCO_CLAUDE_IMAGE']) { $cfg['CCO_CLAUDE_IMAGE'] } else { 'cco-claude' }
$file  = if ($cfg['CCO_MODEL_FILE']) { $cfg['CCO_MODEL_FILE'] } else { 'Qwen2.5-7B-Instruct-Q4_K_M.gguf' }
$model = [System.IO.Path]::GetFileNameWithoutExtension($file)

# Mode (default bare)
if (-not $Mode) { $Mode = if ($cfg['CCO_CLAUDE_MODE']) { $cfg['CCO_CLAUDE_MODE'] } else { 'bare' } }
if ($Mode -notin 'bare', 'lean', 'full') { "Unknown mode '$Mode' (use bare, lean or full)."; exit 3 }
$envFile  = Join-Path $CcoRoot 'docker\claude\claude.env'
$modeFile = Join-Path $CcoRoot "docker\claude\mode-$Mode.env"
if (-not (Test-Path $modeFile)) { "Mode file not found: $modeFile"; exit 3 }

# Match the shipped launcher: context cap from the active engine profile.
$pctx = Get-CcoProfileContext
$ctxArg = "-e CLAUDE_CODE_MAX_CONTEXT_TOKENS=$(if ($pctx -gt 0) { $pctx } else { 32768 }) "

$appendBare = 'You work in /workspace. Create new files with the Bash tool (for example cat > name <<''EOF'' ... EOF) and change existing files with the Edit tool. Never only print file contents in your answer: save them, then tell the user the file path.'
$appendLean = 'You work in /workspace. To create a new file you MUST call the Write tool, and to change an existing file you MUST call the Edit tool. Never only print file contents in your answer. After saving, tell the user the file path.'
$modeAppend = switch ($Mode) { 'bare' { $appendBare } 'lean' { $appendLean } default { '' } }

$envMap = [ordered]@{}
# Protected connection vars for recording mode:
$envMap['ANTHROPIC_BASE_URL'] = 'http://127.0.0.1:9999'
$envMap['ANTHROPIC_AUTH_TOKEN'] = 'dummy'
foreach ($kv in $extra) {
  # extra stray args become Claude Code flags, not env vars; skip env parsing here.
}

# Claude Code config dir on host project folder
if (-not (Test-Path -LiteralPath (Join-Path $Project '.claude') -PathType Container)) {
  New-Item -ItemType Directory -Force -Path (Join-Path $Project '.claude') | Out-Null
  "Created $Project\.claude for Claude Code config."
}
$claudeCfgMount = "--mount `"type=bind,source=$Project\.claude,target=/home/cco/.claude-cfg`" "

# Sanity: engine must be running
"Project folder: $Project   Mode: $Mode"
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { 'Docker is not answering. Start Rancher Desktop and try again.'; exit 2 }
$r = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cli" 20 $null 2
if ($r.Exit -ne 0) { "Image ${img}:cli not found; run build-claude.ps1 first."; exit 3 }
if (-not (Ensure-CcoEngine 300)) { 'The engine is not ready; see the messages above.'; exit 1 }

# Record proxy should have been started by test-replay.ps1 -Record on port 9999.
# If it is down, Claude Code will fail to connect and surface the error.
Write-Host "ANTHROPIC_BASE_URL=http://127.0.0.1:9999 (proxy -> engine 127.0.0.1:8888)"
Write-Host "ANTHROPIC_AUTH_TOKEN=dummy (proxy injects the real engine key)"

# Start the MCP bridge so Claude Code inside the container can reach the host agent.
$bridge = 'cco-mcp-bridge-record'
$net = Run-Docker "network ls --filter name=cco_bridge --format {{.Name}}" 20 $null 2
if ($net.Text.Trim() -ne 'cco_bridge') { Run-Docker 'network create cco_bridge' 30 $null 2 | Out-Null }
$existing = (Run-Docker "ps -aq --filter name=^${bridge}$" 20 $null 2).Text.Trim()
if ($existing) { Run-Docker "rm -f $existing" 30 $null 2 | Out-Null }
$r = Run-Docker "create -it --name $bridge --network cco_net --network cco_bridge --network-alias mcp-bridge --add-host host.docker.internal:host-gateway ${img}:cli python3 /home/cco/.local/bin/mcp_bridge.py --listen :8765 --upstream host.docker.internal:8765" 30 $null 2
if ($r.Exit -ne 0) { "Could not create the MCP bridge container:`n$($r.Text)"; exit 1 }
$r = Run-Docker "start $bridge" 30 $null 2
if ($r.Exit -ne 0) { "Could not start the MCP bridge container:`n$($r.Text)"; exit 1 }
"MCP bridge started on cco_net."

# Claude Code arguments
$ca = New-Object System.Collections.ArrayList
if ($Prompt) { [void]$ca.Add('-p'); [void]$ca.Add($Prompt) }
$mcpConfigFile = Join-Path $Project '.claude.json'
if (Test-Path -LiteralPath $mcpConfigFile -PathType Leaf) {
  [void]$ca.Add('--mcp-config'); [void]$ca.Add('/workspace/.claude.json')
}
if ($modeAppend) { [void]$ca.Add('--append-system-prompt'); [void]$ca.Add($modeAppend) }
if ($Prompt) { foreach ($x in '--permission-mode', 'acceptEdits', '--max-turns', '12') { [void]$ca.Add($x) } }
foreach ($x in $extra) { [void]$ca.Add($x) }

$name = 'cco-claude-record-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
$tty = if ($Prompt) { '' } else { '-it' }

# KEY DIFFERENCE from claude.ps1: run Claude on cco_net and reach the record
# proxy via Docker DNS at cco-engine-cpu:9999 (the proxy binds 0.0.0.0:9999
# inside cco-engine-cpu, and the forwarder sidecar cco-replay-forwarder also
# publishes 0.0.0.0:9999->cco-engine-cpu:9999 on cco_net). This keeps cco_net
# available for the MCP bridge, unlike --network container: which is exclusive
# and conflicts with --add-host.
# ANTHROPIC_BASE_URL=http://cco-engine-cpu:9999 (Docker DNS -> proxy -> engine 127.0.0.1:8888)
$envMap['ANTHROPIC_BASE_URL'] = 'http://cco-engine-cpu:9999'
$createArgs = "create $tty --name $name --network cco_net --workdir /workspace " +
  "--mount `"type=bind,source=$Project,target=/workspace`" " +
  $claudeCfgMount +
  "--add-host host.docker.internal:host-gateway " +
  "--env-file `"$envFile`" --env-file `"$modeFile`" " +
  "-e ANTHROPIC_BASE_URL=http://cco-engine-cpu:9999 -e ANTHROPIC_AUTH_TOKEN=dummy " +
  $ctxArg +
  "-e ANTHROPIC_MODEL=$model -e ANTHROPIC_DEFAULT_HAIKU_MODEL=$model -e ANTHROPIC_DEFAULT_SONNET_MODEL=$model -e ANTHROPIC_DEFAULT_OPUS_MODEL=$model -e CLAUDE_CODE_SUBAGENT_MODEL=$model " +
  "--label com.claude-code-offline.project=cco ${img}:cli cco-claude-entry"
$r = Run-Docker $createArgs 60 $null 2
if ($r.Exit -ne 0) { "Could not create the Claude Code container:`n$($r.Text)"; exit 1 }

# Copy Claude Code args into the container (entrypoint reads /tmp/cco-claude-args).
$af = Join-Path $env:TEMP ('cco-args-' + [guid]::NewGuid().ToString('N'))
try {
  [System.IO.File]::WriteAllBytes($af, [System.Text.Encoding]::UTF8.GetBytes((@($ca | ForEach-Object { "$_" + [char]0 }) -join '')))
  $r = Run-Docker "cp `"$af`" ${name}:/tmp/cco-claude-args" 30 $null 2
  if ($r.Exit -ne 0) { "Could not copy the arguments into the container:`n$($r.Text)"; Run-Docker "rm -f $name" 30 $null 2 | Out-Null; exit 1 }
} finally { Remove-Item -LiteralPath $af -Force -ErrorAction SilentlyContinue }

$rc = 1
try {
  if ($Prompt) { & cmd.exe /c "docker.exe start -a $name 2>&1" } else { & docker.exe start -ai $name }
  $rc = $LASTEXITCODE
} finally {
  Run-Docker "rm -f $name" 30 $null 2 | Out-Null
  if ($KeepEngine) {
    'Engine kept running (-KeepEngine). Stop it with down.ps1.'
  } else {
    $others = (Run-Docker 'ps -q --filter name=cco-claude-' 20 $null 2).Text.Trim()
    if ($others) { 'Another Claude Code session is still running, so the engine is left running.' }
    else { 'Claude Code has exited; stopping the engine (use -KeepEngine to keep it warm next time).'; Stop-CcoEngine }
  }
}
exit $rc
