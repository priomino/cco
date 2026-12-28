# test-claude-params.ps1 (v3) - tests of the Claude Code parameter layer. claude.ps1 is called as a child "powershell -File" (like a user does)
# with -ClaudeArgs / -ClaudeArgsFile, and once in-session with the "--" marker.
# Usage (normal PowerShell window): powershell -ExecutionPolicy Bypass -File .\test-claude-params.ps1 [-SkipReal]
param([switch]$SkipReal)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
$claude = Join-Path $here 'claude.ps1'
$runsDir = Join-Path $CcoRoot 'build\tuning\runs'
$proj = Join-Path $runsDir 'cco-params-test'
$extra = Join-Path $runsDir 'cco-params-extra'
$script:fails = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if (-not $ok) { $script:fails++ }
  "{0,-62} {1}  {2}" -f $name, $(if ($ok) { 'OK' } else { 'FAIL' }), $detail
}
function RunF([string[]]$cargs) { return (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $claude @cargs 2>&1 | Out-String -Width 8192) }
function Args-Of([string]$out) {
  $m = [regex]::Match($out, 'CLAUDE_ARGS_JSON=(.+)')
  if (-not $m.Success) { return @() }
  try { return @($m.Groups[1].Value.Trim() | ConvertFrom-Json) } catch { return @() }
}
function Show-Head([string]$out, [int]$n = 12) { ($out -split "`n" | Where-Object { $_.Trim() } | Select-Object -First $n) | ForEach-Object { "      | " + $_.TrimEnd() } }
foreach ($d in $proj, $extra) { if (Test-Path $d) { Remove-Item -LiteralPath $d -Recurse -Force }; New-Item -ItemType Directory -Force -Path $d | Out-Null }

"=== dry runs through powershell -File ==="
$o = RunF @('-Project', $proj, '-DryRun', '-ClaudeArgs', "--model foo --append-system-prompt 'hello world' --verbose")
$a = Args-Of $o
Check '-ClaudeArgs: a quoted value with spaces stays one token' ($a -contains 'hello world')
Check '-ClaudeArgs: --model and its value are passed' (($a -contains '--model') -and ($a -contains 'foo'))
Check '-ClaudeArgs: --verbose is passed' ($a -contains '--verbose')
if ($script:fails) { "   output of that call:"; Show-Head $o 14 }

$jf = Join-Path $proj 'args.json'
[System.IO.File]::WriteAllText($jf, '["--effort","low","--name","my project"]', (New-Object System.Text.UTF8Encoding($false)))
$o = RunF @('-Project', $proj, '-DryRun', '-ClaudeArgsFile', $jf)
$a = Args-Of $o
Check '-ClaudeArgsFile: exact tokens, including a value with a space' (($a -contains '--effort') -and ($a -contains 'low') -and ($a -contains 'my project'))
Remove-Item $jf -Force

$o = RunF @('-Project', $proj, '-DryRun', '-AddDir', $extra, '-AddDirRO', $extra, '-EnvVar', 'FOO=bar baz;OTHER=1')
$a = Args-Of $o
Check 'extra folders mounted at /mnt/add/1 and /mnt/add/2 (read-only)' (($o -match '/mnt/add/1') -and ($o -match '/mnt/add/2,readonly'))
Check '--add-dir arguments created' (($a -contains '--add-dir') -and ($a -contains '/mnt/add/1'))
Check 'environment keys listed (FOO and OTHER)' ($o -match 'ENV_KEYS=FOO,OTHER')

$o = RunF @('-Project', $proj, '-DryRun', '-EnvVar', 'ANTHROPIC_BASE_URL=http://x')
Check 'a protected environment variable is refused' ($o -match 'protected')

$o = RunF @('-Project', $proj, '-DryRun', '-Prompt', 'fix the bug in main.py', '-ClaudeArgs', '--max-turns 3')
$a = Args-Of $o
Check 'a prompt with spaces stays one token' ($a -contains 'fix the bug in main.py')
Check 'print-mode defaults are present' (($a -contains '--permission-mode') -and ($a -contains '--allowedTools'))
$iDefault = [array]::IndexOf($a, '--allowedTools'); $iUser = [array]::LastIndexOf($a, '--max-turns')
Check 'user flags come after the defaults' (($iDefault -ge 0) -and ($iUser -gt $iDefault)) "positions $iDefault / $iUser"

$o = RunF @('-Project', $proj, '-DryRun', '-ClaudeArgs', "--append-system-prompt 'broken")
Check 'an unbalanced quote is refused' ($o -match 'Unbalanced quote')

$pj = '{ "mode": "lean", "claude_args": ["--verbose"], "env": { "FOO": "1" }, "append_system_prompt": "Use tabs.", "add_dirs": [ { "path": "' + ($extra -replace '\\', '\\') + '", "readonly": true } ], "config_volume": "project" }'
[System.IO.File]::WriteAllText((Join-Path $proj '.cco.json'), $pj, (New-Object System.Text.UTF8Encoding($false)))
$o = RunF @('-Project', $proj, '-DryRun')
$a = Args-Of $o
Check 'project file: mode lean' ($o -match 'MODE=lean')
Check 'project file: arguments and appended text' (($a -contains '--verbose') -and (@($a | Where-Object { $_ -like '*Use tabs.*' }).Count -ge 1))
Check 'project file: the read-only extra folder is mounted' ($o -match 'readonly')
Check 'project file: per-project config volume' ($o -match 'CONFIG_VOLUME=cco_claude_p_[0-9a-f]{10}')
Check 'project file: the approval request is announced' ($o -match 'asks for')
$o = RunF @('-Project', $proj, '-DryRun', '-NoProjectConfig')
Check '-NoProjectConfig ignores the file' (($o -match 'MODE=') -and ($o -notmatch 'CONFIG_VOLUME=cco_claude_p_'))
Remove-Item (Join-Path $proj '.cco.json') -Force

"=== stray arguments and positional project ==="
$o = ''
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Stop'
try { $o = (& $claude -Project $proj -DryRun foo *>&1 | Out-String -Width 8192) } catch { $o = 'REFUSED: ' + $_.Exception.Message }
$ErrorActionPreference = $prevEap
Check 'a stray argument is refused (nothing runs)' (($o -notmatch 'CLAUDE_ARGS_JSON') -and ($o -match 'foo'))
$o = (& $claude $proj -DryRun *>&1 | Out-String -Width 8192)
Check 'the project folder works as the first positional argument' ($o -match 'PROJECT=')
if (-not $SkipReal) {
  "=== real run: --output-format json passed through to Claude Code (about 2 minutes) ==="
  $out = RunF @('-Project', $proj, '-Prompt', 'Reply with the single word ready.', '-ClaudeArgs', '--output-format json --max-turns 2')
  $okJson = ($out -match '"type":"result"') -or ($out -match '"type": "result"')
  Check 'Claude Code returned a JSON result' $okJson
  Check 'the answer is not an error' (($out -notmatch '"is_error":true') -and $okJson)
  if (-not $okJson) {
    "   output of the real run (last 40 lines):"
    ($out -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 40) | ForEach-Object { "      | " + $_.TrimEnd() }
  }
}
foreach ($d in $proj, $extra) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
""
"RESULT: CLAUDE_PARAMS_TEST=$(if ($script:fails -eq 0) { 'PASS' } else { 'FAIL' }) FAILED_CHECKS=$script:fails"
if ($script:fails -eq 0) { exit 0 } else { exit 1 }