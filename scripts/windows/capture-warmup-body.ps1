# capture-warmup-body.ps1 - one-time calibration: capture the real first-turn
# request body (system prompt + tools + user message) from a real Claude Code
# turn routed through the replay record proxy, so the engine warm-up can prime
# the exact prefix the first real turn will hit.
#
# Run once, against the live CCO engine, with the model you ship as default:
#
#   powershell -ExecutionPolicy Bypass -File .\scripts\windows\capture-warmup-body.ps1
#
# Outputs config/warmup-body.json (gitignored). Replay that with Send-CcoWarmup
# at engine start; verify cache_n > 0 on the first real turn.
#
# The capture runs Claude Code through replay.py's record proxy (started on
# port 9999 inside cco-engine-cpu). The proxy logs each /v1/messages request
# body (full system prompt + tools) to a JSONL file inside the engine
# container; turn 1's request becomes the warm-up body.
#
[CmdletBinding(PositionalBinding = $false)]
param([switch]$KeepEngine)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$cur = Get-CcoProfile
if (-not $cur) { 'No active profile (config/profile.json); run profile-use.ps1 first.'; exit 3 }
"Capturing warm-up body for $($cur.model.file) ($($cur.name))"

# Scratch directory inside the repo (gitignored via build/).
$runsDir = Join-Path $CcoRoot 'build\tuning\runs'
New-Item -ItemType Directory -Force -Path $runsDir | Out-Null
$dir = Join-Path $runsDir 'cco-warmup-capture'
if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $dir | Out-Null

# One real, representative turn: asks Claude Code to list files (trivial user
# message) so we hit the full system+tools prefix without wasting compute.
$prompt = "You work in /workspace. List the files in /workspace and tell me the count."

# --- Step 1: ensure the record proxy is running on port 9999 ----------------
Section 'Record proxy'
$proxyOut = '/tmp/cco-realtime-session.jsonl'
$fwdName = 'cco-replay-forwarder'

# Stop any stale forwarder sidecar from a previous capture.
Run-Docker "rm -f $fwdName" 10 $null 2 | Out-Null

# Start the record proxy inside cco-engine-cpu if it is not already running.
$st = (Run-Docker "inspect -f `"{{.State.Status}}`" cco-engine-cpu" 20 $null 2).Text.Trim()
if ($st -ne 'running') { 'Engine container is not running; start it with up.ps1 first.'; exit 1 }
$proxySt = (Run-Docker "exec cco-engine-cpu pgrep -fc 'replay.py record'" 20 $null 2).Text.Trim()
if ($proxySt -match '^\d+$' -and [int]$proxySt -gt 0) {
  'Record proxy already running.'
} else {
  $replayPy = Join-Path $CcoRoot 'tests\tuning\replay.py'
  $c = Run-Docker ("cp `"$replayPy`" cco-engine-cpu:/tmp/replay.py") 30 $null 2
  if ($c.Exit -ne 0) { "Could not copy replay.py into container:`n$($c.Text)"; exit 6 }
  $c = Run-Docker "exec -d cco-engine-cpu /home/cco/.unsloth/studio/unsloth_studio/bin/python /tmp/replay.py record 9999 $proxyOut" 30 $null 2
  if ($c.Exit -ne 0) { "Could not start record proxy:`n$($c.Text)"; exit 7 }
  Write-Host $c.Text.Trim()
  Start-Sleep -Seconds 3
}

# Forwarder sidecar so host port 9999 reaches the container's proxy.
$fwdSrc = Join-Path $CcoRoot 'tests\tuning\port_forward.py'
$existingFwd = (Run-Docker "ps -aq --filter name=^${fwdName}$" 20 $null 2).Text.Trim()
if ($existingFwd) {
  Run-Docker "start $fwdName" 30 $null 2 | Out-Null
} else {
  $c = Run-Docker ("run --name $fwdName --network cco_net -p 0.0.0.0:9999:9999 --rm -d cco-claude:cli tail -f /dev/null") 60 $null 2
  if ($c.Exit -ne 0) { "Could not start forwarder container:`n$($c.Text)"; exit 9 }
}
$c = Run-Docker ("cp `"$fwdSrc`" ${fwdName}:/tmp/port_forward.py") 30 $null 2
if ($c.Exit -ne 0) { "Could not copy port_forward.py into forwarder:`n$($c.Text)"; exit 9 }
$c = Run-Docker ("exec -d $fwdName /usr/bin/python3 /tmp/port_forward.py 9999 9999") 30 $null 2
if ($c.Exit -ne 0) { "Could not start forwarder inside container:`n$($c.Text)"; exit 9 }
Write-Host $c.Text.Trim()
Start-Sleep -Seconds 2

Write-Host "Record proxy ready on port 9999 (recording to $proxyOut inside cco-engine-cpu)."

# --- Step 2: run one real Claude Code turn through the proxy ----------------
Section 'Capture turn'
Write-Host "ANTHROPIC_BASE_URL=http://cco-engine-cpu:9999 (proxy -> engine 127.0.0.1:8888)"
Write-Host "ANTHROPIC_AUTH_TOKEN=dummy (proxy injects the real engine key)"

# MCP bridge so Claude Code inside the container can reach the host agent.
$bridge = 'cco-mcp-bridge-record'
$net = Run-Docker "network ls --filter name=cco_bridge --format {{.Name}}" 20 $null 2
if ($net.Text.Trim() -ne 'cco_bridge') { Run-Docker 'network create cco_bridge' 30 $null 2 | Out-Null }
$existing = (Run-Docker "ps -aq --filter name=^${bridge}$" 20 $null 2).Text.Trim()
if ($existing) { Run-Docker "rm -f $existing" 30 $null 2 | Out-Null }
$img = 'cco-claude:cli'
$r = Run-Docker "create -it --name $bridge --network cco_net --network cco_bridge --network-alias mcp-bridge --add-host host.docker.internal:host-gateway $img python3 /home/cco/.local/bin/mcp_bridge.py --listen :8765 --upstream host.docker.internal:8765" 30 $null 2
if ($r.Exit -ne 0) { "Could not create the MCP bridge container:`n$($r.Text)"; exit 1 }
$r = Run-Docker "start $bridge" 30 $null 2
if ($r.Exit -ne 0) { "Could not start the MCP bridge container:`n$($r.Text)"; exit 1 }
"MCP bridge started on cco_net."

# Claude Code arguments: one non-interactive turn.
$ca = New-Object System.Collections.ArrayList
[void]$ca.Add('-p'); [void]$ca.Add($prompt)
[void]$ca.Add('--permission-mode'); [void]$ca.Add('acceptEdits'); [void]$ca.Add('--max-turns'); [void]$ca.Add('12')

$pctx = Get-CcoProfileContext
$ctxArg = "-e CLAUDE_CODE_MAX_CONTEXT_TOKENS=$(if ($pctx -gt 0) { $pctx } else { 32768 }) "
$file = if ($cur.model.file) { [System.IO.Path]::GetFileNameWithoutExtension($cur.model.file) } else { 'Qwen2.5-7B-Instruct-Q4_K_M' }

$name = 'cco-claude-capture-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
$createArgs = "create --name $name --network cco_net --workdir /workspace " +
  "--mount `"type=bind,source=$dir,target=/workspace`" " +
  "--add-host host.docker.internal:host-gateway " +
  "-e ANTHROPIC_BASE_URL=http://cco-engine-cpu:9999 -e ANTHROPIC_AUTH_TOKEN=dummy " +
  $ctxArg +
  "-e ANTHROPIC_MODEL=$file -e ANTHROPIC_DEFAULT_HAIKU_MODEL=$file -e ANTHROPIC_DEFAULT_SONNET_MODEL=$file -e ANTHROPIC_DEFAULT_OPUS_MODEL=$file -e CLAUDE_CODE_SUBAGENT_MODEL=$file " +
  "--label com.claude-code-offline.project=cco $img cco-claude-entry"
$r = Run-Docker $createArgs 60 $null 2
if ($r.Exit -ne 0) { "Could not create the Claude Code container:`n$($r.Text)"; exit 1 }

$af = Join-Path $env:TEMP ('cco-args-' + [guid]::NewGuid().ToString('N'))
try {
  [System.IO.File]::WriteAllBytes($af, [System.Text.Encoding]::UTF8.GetBytes((@($ca | ForEach-Object { "$_" + [char]0 }) -join '')))
  $r = Run-Docker "cp `"$af`" ${name}:/tmp/cco-claude-args" 30 $null 2
  if ($r.Exit -ne 0) { "Could not copy the arguments into the container:`n$($r.Text)"; Run-Docker "rm -f $name" 30 $null 2 | Out-Null; exit 1 }
} finally { Remove-Item -LiteralPath $af -Force -ErrorAction SilentlyContinue }

$rc = 1
try {
  & cmd.exe /c "docker.exe start -a $name 2>&1"
  $rc = $LASTEXITCODE
} finally {
  Run-Docker "rm -f $name" 30 $null 2 | Out-Null
}
if ($rc -ne 0) { "Claude Code capture turn exited $rc."; exit 2 }
"Capture turn complete."

# --- Step 3: extract turn 1's request body into config/warmup-body.json -----
Section 'Extract warm-up body'
$ctrRecording = $proxyOut
$hostRecording = Join-Path $env:TEMP ('cco-capture-' + [guid]::NewGuid().ToString('N') + '.jsonl')
$c = Run-Docker ("cp cco-engine-cpu:$ctrRecording `"$hostRecording`"") 30 $null 2
if ($c.Exit -ne 0) { "Could not copy recording out of container:`n$($c.Text)"; exit 4 }

# Convert turn 1 of the recording into config/warmup-body.json via an inline
# python snippet (kept in this script so the capture is self-contained).
$warmupBodyOut = Join-Path $CcoRoot 'config\warmup-body.json'
$hrEsc = $hostRecording -replace "'", "''"
$wboEsc = $warmupBodyOut -replace "'", "''"
$pyInline = @"
import json, sys
turns = []
with open(r'$hrEsc', encoding='utf-8') as f:
    for line in f:
        line = line.strip()
        if line:
            turns.append(json.loads(line))
if not turns:
    sys.exit('no turns in recording')
req = turns[0].get('request', {})
body = {
    'model': req.get('model', 'default'),
    'system': req.get('system', ''),
    'tools': req.get('tools', []),
    'messages': req.get('messages', []),
    'max_tokens': req.get('max_tokens', 256),
    'temperature': req.get('temperature', 0),
    'stream': True,
}
with open(r'$wboEsc', 'w', encoding='utf-8') as f:
    json.dump(body, f, ensure_ascii=False, indent=2)
print('system_len:', len(body['system']), 'tools:', len(body['tools']), 'messages:', len(body['messages']))
"@
$r = Run-Timeout 'python' '-I' '-c' $pyInline 30 $null 2
$r.Text
Remove-Item -LiteralPath $hostRecording -Force -ErrorAction SilentlyContinue
if ($r.Exit -ne 0) { "Could not extract warm-up body:`n$($r.Text)"; exit 5 }

if (-not (Test-Path -LiteralPath $warmupBodyOut)) { 'Warm-up body file was not written.'; exit 4 }
'Warm-up body captured to config/warmup-body.json (gitignored).'

# --- Step 4: verify cache_n > 0 on the first real turn ----------------------
Section 'Verify cache priming'
# Inline verification (self-contained: no dependency on gitignored recordings/).
$verifyPyInline = @"
import json, sys, urllib.request, urllib.error
BASE = "http://127.0.0.1:8888"
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
BODY_PATH = "/tmp/test_warmup_body.json"
key = None
import glob
for p in glob.glob(KEY_GLOB):
    import re
    m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
    if m:
        key = m.group(0)
        break
if not key:
    sys.exit("no API key found")
with open(BODY_PATH, encoding="utf-8") as f:
    body = json.load(f)
body["stream"] = False
body["max_tokens"] = 8
data = json.dumps(body).encode("utf-8")
req = urllib.request.Request(BASE + "/v1/chat/completions", data=data, method="POST",
                             headers={"Authorization": "Bearer " + key,
                                      "Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=120) as r:
        raw = r.read().decode("utf-8", "replace")
        obj = json.loads(raw) if raw.strip() else {}
except urllib.error.HTTPError as e:
    sys.exit("HTTP %s: %s" % (e.code, e.read().decode("utf-8", "replace")[:500]))
usage = obj.get("usage", {})
cache_n = usage.get("cache_read_input_tokens", usage.get("cache_read_tokens", 0))
print("cache_read_input_tokens:", cache_n)
if cache_n and cache_n > 0:
    print("WARM-UP VERIFIED: KV cache primed (cache_n = %d > 0)" % cache_n)
else:
    print("WARM-UP NOT PRIMED: cache_n = %d" % cache_n)
    sys.exit(1)
"@
$verifyPy2 = Join-Path $env:TEMP ('verify_warmup_' + [guid]::NewGuid().ToString('N') + '.py')
[System.IO.File]::WriteAllText($verifyPy2, $verifyPyInline, $u8)
$c = Run-Docker ("cp `"$verifyPy2`" cco-engine-cpu:/tmp/verify_warmup.py") 30 $null 2
if ($c.Exit -ne 0) { "Could not copy verify script:`n$($c.Text)"; exit 6 }
$r = Run-Docker "exec cco-engine-cpu /home/cco/.unsloth/studio/unsloth_studio/bin/python /tmp/verify_warmup.py" 180 $null 2
$r.Text
Remove-Item -LiteralPath $verifyPy2 -Force -ErrorAction SilentlyContinue

if (-not $KeepEngine) { & (Join-Path $here 'down.ps1') | Out-Null }
exit 0
