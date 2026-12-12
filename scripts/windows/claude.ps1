# claude.ps1 (v4) - one-command entry point: starts the engine if needed, then opens Claude Code on a project folder.
# Usage:  powershell -ExecutionPolicy Bypass -File .\claude.ps1 [-Project <folder>] [-Mode bare|lean|full] [-Prompt "<text>"] [-KeepEngine]
#           [-AddDir <folder> ...] [-AddDirRO <folder> ...] [-EnvVar KEY=VALUE ...] [-NoProjectConfig] [-TrustProjectConfig] [-DryRun] [-ClaudeArgs "<flags>"] [-ClaudeArgsFile <file>]
#   no -Prompt : interactive Claude Code in this terminal;  -Prompt : non-interactive (claude -p), prints the answer and exits
#   Claude Code flags: -ClaudeArgs "<flags>" (one string, quotes allowed) or -ClaudeArgsFile <JSON array file>; stray arguments are refused
#   project settings: a file .cco.json in the project folder (see docs/08-claude-parameters.md)
[CmdletBinding(PositionalBinding = $false)]
param(
  [Parameter(Position = 0)][string]$Project, [string]$Prompt, [string]$Mode,
  [switch]$KeepEngine, [switch]$StopEngineOnExit,
  [string[]]$AddDir = @(), [string[]]$AddDirRO = @(), [string[]]$EnvVar = @(),
  [string]$ClaudeArgs = '', [string]$ClaudeArgsFile = '',
  [switch]$NoProjectConfig, [switch]$TrustProjectConfig, [switch]$DryRun
)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$extra = @(); $sawDD = $false
foreach ($a in $args) { if (-not $sawDD -and "$a" -eq '--') { $sawDD = $true; continue }; $extra += "$a" }
$AddDir = @($AddDir | ForEach-Object { $_ -split ';' } | Where-Object { $_ })
$AddDirRO = @($AddDirRO | ForEach-Object { $_ -split ';' } | Where-Object { $_ })
$EnvVar = @($EnvVar | ForEach-Object { $_ -split ';' } | Where-Object { $_ })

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
  if ($q -ne [char]0) { throw 'Unbalanced quote in -ClaudeArgs' }
  if ($inTok -or $sb.Length) { [void]$out.Add($sb.ToString()) }
  return $out.ToArray()
}
$fromFile = @()
if ($ClaudeArgsFile) {
  if (-not (Test-Path -LiteralPath $ClaudeArgsFile)) { "Arguments file not found: $ClaudeArgsFile"; exit 3 }
  try { $j = [System.IO.File]::ReadAllText($ClaudeArgsFile) | ConvertFrom-Json; foreach ($x in @($j)) { $fromFile += "$x" } } catch { "The arguments file is not a JSON array of strings: $($_.Exception.Message)"; exit 3 }
}
$fromString = @()
if ($ClaudeArgs) { try { $fromString = @(Split-ArgString $ClaudeArgs) } catch { $_.Exception.Message; exit 3 } }
$extra = @($fromFile) + @($fromString) + @($extra)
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

# ---------------- project file ----------------
$pc = $null
$allowRisky = $true
$pcFile = Join-Path $Project '.cco.json'
if (-not $NoProjectConfig -and (Test-Path -LiteralPath $pcFile)) {
  try { $pc = [System.IO.File]::ReadAllText($pcFile) | ConvertFrom-Json } catch { Write-Host ".cco.json is not valid JSON and is ignored: $($_.Exception.Message)"; $pc = $null }
}
if ($pc) {
  $keys = @($pc.PSObject.Properties.Name)
  foreach ($k in $keys) { if (@('mode', 'claude_args', 'env', 'add_dirs', 'append_system_prompt', 'config_volume') -notcontains $k) { Write-Host ".cco.json: unknown key '$k' (ignored)" } }
  $risky = @($keys | Where-Object { @('claude_args', 'env', 'add_dirs', 'append_system_prompt') -contains $_ })
  if ($risky.Count) {
    $hash = (Get-FileHash -LiteralPath $pcFile -Algorithm SHA256).Hash
    $apf = Join-Path $CcoRoot 'config\approved-projects.json'
    $approved = @{}
    if (Test-Path $apf) { try { (Get-Content $apf -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $approved[$_.Name] = [string]$_.Value } } catch { } }
    if ($approved[$Project.ToLower()] -ne $hash) {
      Write-Host "The project file $pcFile asks for: $($risky -join ', ')"
      if ($pc.env) { Write-Host ("  environment variables: " + (($pc.env.PSObject.Properties.Name) -join ', ')) }
      if ($pc.add_dirs) { Write-Host ("  extra folders from your PC: " + ((@($pc.add_dirs) | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.path } }) -join ', ')) }
      if ($pc.claude_args) { Write-Host ("  Claude Code arguments: " + ((@($pc.claude_args) | ForEach-Object { "$_" }) -join ' ')) }
      if ($pc.append_system_prompt) { Write-Host "  extra system prompt text: $($pc.append_system_prompt)" }
      if ($DryRun) { Write-Host '(dry run: a real run would ask for your approval here)' }
      elseif ($TrustProjectConfig) { $approved[$Project.ToLower()] = $hash; [System.IO.File]::WriteAllText($apf, ($approved | ConvertTo-Json), $u8) }
      elseif ($Prompt) { Write-Host 'Non-interactive run: these settings are ignored (use -TrustProjectConfig to accept them).'; $allowRisky = $false }
      else {
        $ans = Read-Host 'Use these settings for this project? Type YES to approve (remembered until the file changes)'
        if ($ans -ceq 'YES') { $approved[$Project.ToLower()] = $hash; [System.IO.File]::WriteAllText($apf, ($approved | ConvertTo-Json), $u8) } else { Write-Host 'Ignored.'; $allowRisky = $false }
      }
    }
  }
}
$pMode = if ($pc -and $pc.mode) { [string]$pc.mode } else { '' }
$pArgs = if ($pc -and $allowRisky -and $pc.claude_args) { @($pc.claude_args | ForEach-Object { "$_" }) } else { @() }
$pAppend = if ($pc -and $allowRisky -and $pc.append_system_prompt) { [string]$pc.append_system_prompt } else { '' }
$pDirs = if ($pc -and $allowRisky -and $pc.add_dirs) { @($pc.add_dirs) } else { @() }
$pVol = if ($pc -and $pc.config_volume) { [string]$pc.config_volume } else { 'shared' }
$envMap = [ordered]@{}
if ($pc -and $allowRisky -and $pc.env) { foreach ($p in $pc.env.PSObject.Properties) { $envMap[$p.Name] = "$($p.Value)" } }

# ---------------- mode ----------------
if (-not $Mode) { $Mode = if ($pMode) { $pMode } elseif ($cfg['CCO_CLAUDE_MODE']) { $cfg['CCO_CLAUDE_MODE'] } else { 'bare' } }
if ($Mode -notin 'bare', 'lean', 'full') { "Unknown mode '$Mode' (use bare, lean or full)."; exit 3 }
$envFile  = Join-Path $CcoRoot 'docker\claude\claude.env'
$modeFile = Join-Path $CcoRoot "docker\claude\mode-$Mode.env"
if (-not (Test-Path $modeFile)) { "Mode file not found: $modeFile"; exit 3 }
$pctx = Get-CcoProfileContext
$ctxArg = "-e CLAUDE_CODE_MAX_CONTEXT_TOKENS=$(if ($pctx -gt 0) { $pctx } else { 32768 }) "
$appendBare = 'You work in /workspace. Create new files with the Bash tool (for example cat > name <<''EOF'' ... EOF) and change existing files with the Edit tool. Never only print file contents in your answer: save them, then tell the user the file path.'
$appendLean = 'You work in /workspace. To create a new file you MUST call the Write tool, and to change an existing file you MUST call the Edit tool. Never only print file contents in your answer. After saving, tell the user the file path.'
$modeAppend = switch ($Mode) { 'bare' { $appendBare } 'lean' { $appendLean } default { '' } }
$firstMsg = switch ($Mode) { 'bare' { 'about a minute' } 'lean' { 'about two minutes' } default { 'many minutes' } }

# ---------------- environment variables ----------------
$protected = 'ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY', 'CLAUDE_CONFIG_DIR', 'CLAUDE_CODE_SIMPLE', 'CLAUDE_CODE_MAX_CONTEXT_TOKENS'
foreach ($kv in $EnvVar) {
  $i = $kv.IndexOf('=')
  if ($i -lt 1) { "Invalid -EnvVar '$kv' (use KEY=VALUE)."; exit 3 }
  $envMap[$kv.Substring(0, $i)] = $kv.Substring($i + 1)
}
foreach ($k in @($envMap.Keys)) {
  if ($k -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { "Invalid environment variable name '$k'."; exit 3 }
  if ($protected -contains $k) { "The environment variable $k is protected and cannot be set (it carries the connection to the engine or the mode)."; exit 3 }
  if ("$($envMap[$k])" -match "[\r\n]") { "The value of $k contains a line break."; exit 3 }
}

# ---------------- extra folders ----------------
$dirs = New-Object System.Collections.ArrayList
foreach ($d in $pDirs) { $pth = if ($d -is [string]) { $d } else { [string]$d.path }; $ro = ($d -isnot [string]) -and ($d.readonly -eq $true); [void]$dirs.Add(@{ Path = $pth; RO = $ro }) }
foreach ($d in $AddDir) { [void]$dirs.Add(@{ Path = $d; RO = $false }) }
foreach ($d in $AddDirRO) { [void]$dirs.Add(@{ Path = $d; RO = $true }) }
$mounts = ''
$claudeDirArgs = @()
$idx = 0
foreach ($d in $dirs) {
  $rp = Resolve-Dir $d.Path
  if (-not $rp) { exit 3 }
  $idx++
  $mounts += "--mount `"type=bind,source=$rp,target=/mnt/add/$idx$(if ($d.RO) { ',readonly' })`" "
  $claudeDirArgs += '--add-dir'; $claudeDirArgs += "/mnt/add/$idx"
}

# ---------------- Claude Code arguments ----------------
$ca = New-Object System.Collections.ArrayList
if ($Prompt) { [void]$ca.Add('-p'); [void]$ca.Add($Prompt) }
# Load MCP settings from the project .claude folder (mounted at /home/cco/.claude-cfg).
# Claude Code reads MCP config from .claude.json at project root (user scope, auto-approved).
$mcpConfigFile = Join-Path $Project '.claude.json'
if (Test-Path -LiteralPath $mcpConfigFile -PathType Leaf) {
  [void]$ca.Add('--mcp-config'); [void]$ca.Add('/workspace/.claude.json')
}
$appendText = (($modeAppend + ' ' + $pAppend)).Trim()
if ($appendText) { [void]$ca.Add('--append-system-prompt'); [void]$ca.Add($appendText) }
foreach ($x in $claudeDirArgs) { [void]$ca.Add($x) }
if ($Prompt) { foreach ($x in '--permission-mode', 'acceptEdits', '--max-turns', '12') { [void]$ca.Add($x) } }
foreach ($x in $pArgs) { [void]$ca.Add($x) }
foreach ($x in $extra) { [void]$ca.Add($x) }

# warnings about flags
$helpFile = Join-Path $CcoRoot 'build\params\claude.help'
$known = @{}
if (Test-Path $helpFile) { foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($helpFile), '--[A-Za-z][A-Za-z0-9-]*')) { $known[$m.Value.ToLower()] = $true } }
$needsNet = '--chrome', '--cloud', '--desktop', '--ide', '--remote-control', '--teleport', '--plugin-url', '--from-pr'
foreach ($x in (@($pArgs) + @($extra))) {
  if ($x -match '^--[A-Za-z]') {
    $name = ($x -split '=')[0].ToLower()
    if ($needsNet -contains $name) { Write-Host "Note: $name needs the internet or your desktop; it is expected not to work in the offline container." }
    elseif ($known.Count -and -not $known.ContainsKey($name)) { Write-Host "Note: $name does not appear in 'claude --help' (inventory in build\params); it is passed on anyway." }
  }
}

# Claude Code config (settings, MCP servers, permissions) lives on the host
# project folder so changes take effect immediately - no image rebuild needed.
if (-not (Test-Path -LiteralPath (Join-Path $Project '.claude') -PathType Container)) {
  New-Item -ItemType Directory -Force -Path (Join-Path $Project '.claude') | Out-Null
  "Created $Project\.claude for Claude Code config."
}
$claudeCfgMount = "--mount `"type=bind,source=$Project\.claude,target=/home/cco/.claude-cfg`" "

if ($DryRun) {
  "PROJECT=$Project"
  "MODE=$Mode"
  "CONFIG_VOLUME=$Project\.claude"
  "MOUNTS=$($mounts.Trim())"
  "ENV_KEYS=$(@($envMap.Keys) -join ',')"
  "CONTEXT_ARG=$($ctxArg.Trim())"
  "CLAUDE_ARGS_JSON=$(ConvertTo-Json -InputObject @($ca) -Compress)"
  exit 0
}

# ---------------- engine, key, container ----------------
"Project folder: $Project   Mode: $Mode"
$r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 3
if ($r.TimedOut -or $r.Exit -ne 0) { 'Docker is not answering. Start Rancher Desktop (dockerd / moby engine) and try again.'; exit 2 }
$r = Run-Docker "image inspect --format `"{{.Id}}`" ${img}:cli" 20 $null 2
if ($r.Exit -ne 0) { "Image ${img}:cli not found; run build-claude.ps1 first."; exit 3 }
"Host memory: $(Mem)"
if (-not (Ensure-CcoEngine 300)) { 'The engine is not ready; see the messages above.'; exit 1 }
$key = Get-CcoKey
if (-not $key) { 'Could not read the engine API key.'; exit 1 }
if ($Prompt) { "Running non-interactively (mode $Mode)." }
else { "Starting Claude Code (mode $Mode). The first message of a session needs $firstMsg of prompt processing when the engine was just started; later ones reuse the cache." }

# Start the MCP bridge (on cco_net + cco_bridge) so Claude Code inside cco_net
# can reach the host agent on the Windows host via http://mcp-bridge:8765/mcp.
$bridge = 'cco-mcp-bridge'
# Ensure the cco_bridge network exists (created by compose up; may be missing if
# the engine was started outside of up.ps1).
$net = Run-Docker "network ls --filter name=cco_bridge --format {{.Name}}" 20 $null 2
if ($net.Text.Trim() -ne 'cco_bridge') { Run-Docker 'network create cco_bridge' 30 $null 2 | Out-Null }
$existing = (Run-Docker "ps -aq --filter name=^${bridge}$" 20 $null 2).Text.Trim()
if ($existing) { Run-Docker "rm -f $existing" 30 $null 2 | Out-Null }
$r = Run-Docker "create -it --name $bridge --network cco_net --network cco_bridge --network-alias mcp-bridge --add-host host.docker.internal:host-gateway ${img}:cli python3 /home/cco/.local/bin/mcp_bridge.py --listen :8765 --upstream host.docker.internal:8765" 30 $null 2
if ($r.Exit -ne 0) { "Could not create the MCP bridge container:`n$($r.Text)"; exit 1 }
$r = Run-Docker "start $bridge" 30 $null 2
if ($r.Exit -ne 0) { "Could not start the MCP bridge container:`n$($r.Text)"; exit 1 }
"MCP bridge started on cco_net."

$name = 'cco-claude-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
$tty = if ($Prompt) { '' } else { '-it' }
$userEnvArg = ''
$uef = $null
if ($envMap.Count) {
  $uef = Join-Path $env:TEMP ('cco-env-' + [guid]::NewGuid().ToString('N') + '.env')
  [System.IO.File]::WriteAllText($uef, ((@($envMap.Keys | ForEach-Object { "$_=$($envMap[$_])" }) -join "`n") + "`n"), $u8)
  $userEnvArg = "--env-file `"$uef`" "
}
$claudeJsonMount = if (Test-Path -LiteralPath (Join-Path $Project '.claude.json') -PathType Leaf) {
  "--mount `"type=bind,source=$($Project)\.claude.json,target=/workspace/.claude.json`" "
} else { '' }
$createArgs = "create $tty --name $name --network cco_net --workdir /workspace " +
  "--mount `"type=bind,source=$Project,target=/workspace`" " +
  $claudeCfgMount +
  $mounts +
  $claudeJsonMount +
  "--add-host host.docker.internal:host-gateway " +
  "--env-file `"$envFile`" --env-file `"$modeFile`" " + $userEnvArg +
  "-e ANTHROPIC_BASE_URL=http://engine:8888 $ctxArg " +
  "-e ANTHROPIC_MODEL=$model -e ANTHROPIC_DEFAULT_HAIKU_MODEL=$model -e ANTHROPIC_DEFAULT_SONNET_MODEL=$model -e ANTHROPIC_DEFAULT_OPUS_MODEL=$model -e CLAUDE_CODE_SUBAGENT_MODEL=$model " +
  "--label com.claude-code-offline.project=cco ${img}:cli cco-claude-entry"
$r = Run-Docker $createArgs 60 $null 2
if ($uef) { Remove-Item -LiteralPath $uef -Force -ErrorAction SilentlyContinue }
if ($r.Exit -ne 0) { "Could not create the Claude Code container:`n$($r.Text)"; exit 1 }

$kf = Join-Path $env:TEMP ('cco-key-' + [guid]::NewGuid().ToString('N'))
$af = Join-Path $env:TEMP ('cco-args-' + [guid]::NewGuid().ToString('N'))
try {
  [System.IO.File]::WriteAllText($kf, $key)
  [System.IO.File]::WriteAllBytes($af, [System.Text.Encoding]::UTF8.GetBytes((@($ca | ForEach-Object { "$_" + [char]0 }) -join '')))
  $r = Run-Docker "cp `"$kf`" ${name}:/tmp/cco-engine-key" 30 $null 2
  if ($r.Exit -ne 0) { "Could not copy the key into the container:`n$($r.Text.Replace($key, '<key>'))"; Run-Docker "rm -f $name" 30 $null 2 | Out-Null; exit 1 }
  $r = Run-Docker "cp `"$af`" ${name}:/tmp/cco-claude-args" 30 $null 2
  if ($r.Exit -ne 0) { "Could not copy the arguments into the container:`n$($r.Text)"; Run-Docker "rm -f $name" 30 $null 2 | Out-Null; exit 1 }
} finally { Remove-Item -LiteralPath $kf, $af -Force -ErrorAction SilentlyContinue }

$rc = 1
try {
  if ($Prompt) { & cmd.exe /c "docker.exe start -a $name 2>&1" | Where-Object { $_ -notmatch '^\[claude-code:unrecognized_model\]' } } else { & docker.exe start -ai $name }
  $rc = $LASTEXITCODE
} finally {
  Run-Docker "rm -f $name" 30 $null 2 | Out-Null
  if ($KeepEngine) {
    'Engine kept running (-KeepEngine, about 7 GiB of memory). Stop it with down.ps1.'
  } else {
    $others = (Run-Docker 'ps -q --filter name=cco-claude-' 20 $null 2).Text.Trim()
    if ($others) { 'Another Claude Code session is still running, so the engine is left running.' }
    else { 'Claude Code has exited; stopping the engine (use -KeepEngine to keep it warm next time).'; Stop-CcoEngine }
  }
}
exit $rc