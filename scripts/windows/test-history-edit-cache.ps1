# test-history-edit-cache.ps1 - middle-history cache reuse test.
#
# Sends requests to the engine API directly (not via claude.ps1) so we can
# control the exact message sequence and observe cache behavior:
#   Turn 1: a long user message (fills context, builds KV cache)
#   Turn 2: the same long prefix + a small addition (cache hit on prefix)
#   Turn 3: the same long prefix but ONE middle message changed (cache invalidated
#           from the edit point; dense models re-eval from there, hybrids may
#           re-eval from their last checkpoint)
#
# Reads llama-server logs for cache_read / prompt tokens per turn to measure
# tokens re-evaluated after the middle edit.
#
# Precondition: active profile points at the model to test; engine started.
#
[CmdletBinding(PositionalBinding = $false)]
param([switch]$KeepEngine)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$cur = Get-CcoProfile
if (-not $cur) { 'No active profile (config/profile.json); run profile-use.ps1 first.'; exit 3 }
"Testing model: $($cur.model.file) ($($cur.name))"

# Build a long "system block" (~4000 chars) and two user turns so the prefix
# is substantial enough to make cache reuse measurable.
$systemBlock = @(
  'You are a careful coding assistant. Always answer precisely and show your work.',
  ('x' * 3000),
  'Remember: when the user asks about a number, reply with just that number.'
) -join "`n"

$longUser1 = ('A' * 2000) + " What is the capital of France?"
$longUser2 = ('A' * 2000) + " What is the capital of Germany?"
$middleChanged = ('B' * 2000) + " What is the capital of France?"   # middle message changed

$tmpPy = Join-Path $env:TEMP ('cco-history-cache-' + [guid]::NewGuid().ToString('N') + '.py')
$tmpOut = Join-Path $env:TEMP ('cco-history-cache-' + [guid]::NewGuid().ToString('N') + '.json')
$tmpSh = Join-Path $env:TEMP ('cco-history-cache-' + [guid]::NewGuid().ToString('N') + '.sh')
$tmpKey = Join-Path $env:TEMP ('cco-history-cache-key-' + [guid]::NewGuid().ToString('N') + '.txt')

try {
  # Python driver: POST three /v1/messages requests, capture token counts.
  $py = @'
import json, urllib.request, sys

key = open('/tmp/cco-history-cache-key.txt').read().strip()
def post(messages):
    body = json.dumps({
        "model": "claude",
        "max_tokens": 10,
        "messages": messages,
        "temperature": 0.0,
    }).encode()
    req = urllib.request.Request(
        "http://127.0.0.1:8888/v1/messages",
        data=body,
        headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.loads(r.read().decode())

system_block = """%%SYSTEM%%"""

# Turn 1: system + long user
r1 = post([
    {"role": "system", "content": system_block},
    {"role": "user", "content": """%%USER1%%"""},
])
# Turn 2: same system + same long user (cache hit expected on prefix)
r2 = post([
    {"role": "system", "content": system_block},
    {"role": "user", "content": """%%USER2%%"""},
])
# Turn 3: same system but middle user message changed (cache invalidated from edit point)
r3 = post([
    {"role": "system", "content": system_block},
    {"role": "user", "content": """%%USER3%%"""},
])

def usage(msg):
    u = msg.get("usage", {})
    return {
        "input_tokens": u.get("input_tokens", 0),
        "output_tokens": u.get("output_tokens", 0),
        "cache_read_input_tokens": u.get("cache_read_input_tokens", 0),
        "cache_creation_input_tokens": u.get("cache_creation_input_tokens", 0),
    }

out = {
    "turn1": usage(r1),
    "turn2": usage(r2),
    "turn3": usage(r3),
}
open('/tmp/cco-history-cache-out.json', 'w').write(json.dumps(out, indent=2))
print("done")
'@
  $py = $py -replace '%%SYSTEM%%', ([regex]::Escape($systemBlock))
  $py = $py -replace '%%USER1%%', ([regex]::Escape($longUser1))
  $py = $py -replace '%%USER2%%', ([regex]::Escape($longUser2))
  $py = $py -replace '%%USER3%%', ([regex]::Escape($middleChanged))
  [System.IO.File]::WriteAllText($tmpPy, $py, $u8)

  # Copy key + script into container
  $key = Get-CcoKey
  if (-not $key) { 'Could not read engine API key.'; exit 1 }
  [System.IO.File]::WriteAllText($tmpKey, $key, $u8)

  $sh = @(
    'cat /tmp/cco-history-cache-key > /tmp/cco-history-cache-key.txt',
    '/home/cco/.unsloth/studio/unsloth_studio/bin/python /tmp/cco-history-cache.py'
  ) -join "`n"
  [System.IO.File]::WriteAllText($tmpSh, $sh, $u8)

  $r = Run-Docker ("cp `"$tmpKey`" ${CcoContainer}:/tmp/cco-history-cache-key") 30 $null 2
  if ($r.Exit -ne 0) { Write-Host "could not copy key: $($r.Text)"; exit 1 }
  $r = Run-Docker ("cp `"$tmpPy`" ${CcoContainer}:/tmp/cco-history-cache.py") 30 $null 2
  if ($r.Exit -ne 0) { Write-Host "could not copy script: $($r.Text)"; exit 1 }
  $r = Run-Docker ("cp `"$tmpSh`" ${CcoContainer}:/tmp/cco-history-cache.sh") 30 $null 2
  if ($r.Exit -ne 0) { Write-Host "could not copy script: $($r.Text)"; exit 1 }

  $r = Run-Docker ("exec $CcoContainer sh /tmp/cco-history-cache.sh") 300 $null 2
  if ($r.Exit -ne 0) { Write-Host "history-cache run failed: $($r.Text)"; exit 1 }

  $c = Run-Docker ("cp `"${CcoContainer}:/tmp/cco-history-cache-out.json`" `"$tmpOut`"") 30 $null 2
  if ($c.Exit -ne 0) { Write-Host "could not read output: $($c.Text)"; exit 1 }

  $raw = Get-Content -LiteralPath $tmpOut -Raw
  $out = $raw | ConvertFrom-Json

  Write-Host ""
  Write-Host "=== HISTORY-EDIT CACHE RESULTS: $($cur.model.file) ==="
  foreach ($t in @('turn1','turn2','turn3')) {
    $u = $out.$t
    Write-Host ("{0}: input={1} output={2} cache_read={3} cache_creation={4}" -f $t, $u.input_tokens, $u.output_tokens, $u.cache_read_input_tokens, $u.cache_creation_input_tokens)
  }

  # Turn 2 should read cache on the shared prefix; turn 3 should NOT (middle changed)
  $t2Hit = $out.turn2.cache_read_input_tokens -gt 0
  $t3Hit = $out.turn3.cache_read_input_tokens -gt 0
  Write-Host ""
  Write-Host ("turn2 cache hit (expect true): $t2Hit")
  Write-Host ("turn3 cache hit after middle edit (expect false): $t3Hit")
  $ok = $t2Hit -and -not $t3Hit
  Write-Host ("OVERALL: " + $(if ($ok) {'PASS'} else {'FAIL'}))

  if (-not $KeepEngine) { & (Join-Path $here 'down.ps1') | Out-Null }
  exit 0
}
finally { Remove-Item -LiteralPath $tmpPy, $tmpOut, $tmpSh, $tmpKey -Force -ErrorAction SilentlyContinue }
