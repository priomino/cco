# wizard.ps1 - interactive shell wizard: guides through install, start, stop,
# Claude Code sessions, tests, tuning, upgrade/rollback, session viewing and uninstall
# without running individual scripts by instruction.
# Interactive:   powershell -ExecutionPolicy Bypass -File scripts\windows\wizard.ps1
# Non-interactive:
#   wizard.ps1 -Auto                    # install (if needed) -> start engine -> exit
#   wizard.ps1 -Tests                   # run validate + conformance + file-creation -> exit
#   wizard.ps1 -Component engine -Upgrade   # upgrade engine + gate -> exit
#   wizard.ps1 -Component claude -Upgrade   # upgrade Claude Code + gate -> exit
#   wizard.ps1 -RollbackList engine       # list engine snapshots -> exit
#   wizard.ps1 -RollbackList claude       # list Claude Code snapshots -> exit
#   wizard.ps1 -Session                   # show last Claude Code session -> exit
#   wizard.ps1 -Tune                      # run full tuning queue -> exit (CI/CD)
[CmdletBinding()]
param(
  [switch]$Auto,
  [switch]$Tests,
  [switch]$Upgrade,
  [ValidateSet('engine', 'claude')]
  [string]$Component = '',
  [switch]$RollbackList,
  [switch]$Session,
  [switch]$Tune
)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { 'C:\projects\claude-code-offline\scripts\windows' }
. (Join-Path $here 'common.ps1')
. (Join-Path $here 'versions.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)

function Run-Script([string]$name, [hashtable]$scriptArgs = @{}, [switch]$ShowOutput) {
  $full = Join-Path $here $name
  if (-not (Test-Path -LiteralPath $full)) { Write-Host "Script not found: $full"; return 3 }
  $scriptParams = New-Object System.Collections.ArrayList
  foreach ($k in $scriptArgs.Keys) {
    $v = $scriptArgs[$k]
    if ($v -is [bool] -and $v) {
      # switch parameter with a $true value: pass just the flag
      [void]$scriptParams.Add("-$k")
    } else {
      [void]$scriptParams.Add("-$k")
      [void]$scriptParams.Add("$v")
    }
  }
  $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $full $scriptParams 2>&1
  $code = $LASTEXITCODE
  if ($ShowOutput) { $out | ForEach-Object { Write-Host $_ } }
  else { $out | Where-Object { $_ -match 'RESULT:|FAIL|ERROR|Summary|SUMMARY|gate:' } | ForEach-Object { Write-Host $_ } }
  return $code
}

function Test-State {
  $state = @{ docker = $false; env = $false; engineImg = $false; claudeImg = $false; model = $false; engineRunning = $false; claudeContainers = 0 }
  $r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 2
  $state.docker = (-not $r.TimedOut -and $r.Exit -eq 0)
  $state.env = Test-Path $CcoEnvFile
  if ($state.docker) {
    $cfg = Load-CcoCfg
    $eimg = if ($cfg['CCO_ENGINE_IMAGE']) { $cfg['CCO_ENGINE_IMAGE'] } else { 'cco-engine' }
    $cimg = if ($cfg['CCO_CLAUDE_IMAGE']) { $cfg['CCO_CLAUDE_IMAGE'] } else { 'cco-claude' }
    $file = if ($cfg['CCO_MODEL_FILE']) { $cfg['CCO_MODEL_FILE'] } else { 'Qwen2.5-7B-Instruct-Q4_K_M.gguf' }
    $x = Run-Docker "image inspect --format `"{{.Id}}`" ${eimg}:cpu" 20 $null 2
    $state.engineImg = ($x.Exit -eq 0)
    $x = Run-Docker "image inspect --format `"{{.Id}}`" ${cimg}:cli" 20 $null 2
    $state.claudeImg = ($x.Exit -eq 0)
    $x = Run-Docker "run --rm -v cco_models:/models:ro ${eimg}:cpu sh -c `"stat -c %s /models/$file 2>/dev/null || echo 0`"" 60 $null 2
    $state.model = ($x.Text.Trim() -match '^\d{9,}$')
    $st = Run-Docker "inspect -f `"{{.State.Status}}`" $CcoContainer" 20 $null 2
    $state.engineRunning = ($st.Exit -eq 0 -and $st.Text.Trim() -eq 'running')
    $left = @((Run-Docker 'ps -aq --filter name=cco-claude-' 20 $null 2).Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $state.claudeContainers = $left.Count
  }
  return $state
}

function Show-State([hashtable]$s) {
  Write-Host ""
  Write-Host "=== Current state ==="
  Write-Host ("Docker          : {0}" -f $(if ($s.docker) { 'running' } else { 'NOT running - start Rancher Desktop / Docker first' }))
  Write-Host ("config/.env     : {0}" -f $(if ($s.env) { 'present' } else { 'missing - run Install first' }))
  if ($s.docker) {
    Write-Host ("Engine image    : {0}" -f $(if ($s.engineImg) { 'built' } else { 'missing - run Install first' }))
    Write-Host ("Claude image    : {0}" -f $(if ($s.claudeImg) { 'built' } else { 'missing - run Install first' }))
    Write-Host ("Model in volume : {0}" -f $(if ($s.model) { 'present' } else { 'missing - run Install first' }))
    Write-Host ("Engine running  : {0}" -f $(if ($s.engineRunning) { 'yes' } else { 'no' }))
    if ($s.claudeContainers -gt 0) { Write-Host ("Claude sessions : {0} still open" -f $s.claudeContainers) }
  }
  Write-Host "====================="
}

function Read-Mode([string]$default = 'bare') {
  while ($true) {
    $m = Read-Host "Mode (bare / lean / full) [$default]"
    if (-not $m) { return $default }
    $m = $m.Trim().ToLower()
    if ($m -in 'bare', 'lean', 'full') { return $m }
    Write-Host "Unknown mode '$m'. Use bare, lean or full."
  }
}

function Read-YN([string]$question, [switch]$defaultYes) {
  $suffix = if ($defaultYes) { ' [Y/n]' } else { ' [y/N]' }
  while ($true) {
    $a = Read-Host ("$question$suffix")
    if (-not $a) { return $defaultYes }
    $a = $a.Trim().ToLower()
    if ($a -in 'y', 'yes') { return $true }
    if ($a -in 'n', 'no') { return $false }
    Write-Host "Please answer yes or no."
  }
}

function Menu-Install([hashtable]$s) {
  if ($s.docker -and -not $s.env) { Write-Host "config/.env is missing; it will be created from config\.env.example." }
  $skipTests = -not (Read-YN "Run the end-to-end and conformance tests after install?" -defaultYes $true)
  $noCache = Read-YN "Rebuild images without Docker's layer cache (slower, clean rebuild)?" -defaultYes $false
  $args = @{}
  if ($skipTests) { $args['SkipTests'] = $true }
  if ($noCache) { $args['NoCache'] = $true }
  Write-Host ""
  Write-Host "=== Install ==="
  Run-Script 'install.ps1' $args -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-Start([hashtable]$s) {
  if (-not $s.engineImg) { Write-Host "Engine image is not built. Run option 1 (Install) first."; return }
  if (-not $s.model) { Write-Host "Model is not downloaded. Run option 1 (Install) first."; return }
  Write-Host ""
  Write-Host "=== Start the engine ==="
  Run-Script 'up.ps1' @{} -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-Stop([hashtable]$s) {
  if (-not $s.engineRunning) { Write-Host "The engine is not running (or Docker is not answering)."; return }
  Write-Host ""
  Write-Host "=== Stop the engine ==="
  Run-Script 'down.ps1' @{} -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-Claude([hashtable]$s) {
  if (-not $s.docker) { Write-Host "Docker is not running."; return }
  if (-not $s.claudeImg) { Write-Host "Claude image is not built. Run option 1 (Install) first."; return }
  if (-not $s.model) { Write-Host "Model is not downloaded. Run option 1 (Install) first."; return }
  if (-not $s.engineRunning) {
    $start = Read-YN "The engine is not running. Start it first?" -defaultYes $true
    if ($start) { Menu-Start $s; $s = Test-State }
    if (-not $s.engineRunning) { Write-Host "Engine is not running; cannot start Claude Code."; return }
  }
  $proj = Read-Host "Project folder (default: current folder)"
  if (-not $proj) { $proj = (Get-Location).Path }
  $proj = $proj.Trim().Trim('"')
  $mode = Read-Mode 'bare'
  $keep = Read-YN "Keep the engine running after Claude Code exits?" -defaultYes $false
  $prompt = Read-Host "Optional one-shot prompt (leave blank for an interactive session)"
  $args = @{ Project = $proj; Mode = $mode }
  if ($keep) { $args['KeepEngine'] = $true }
  if ($prompt) { $args['Prompt'] = $prompt }
  Write-Host ""
  Write-Host "=== Claude Code on '$proj' (mode $mode) ==="
  Run-Script 'claude.ps1' $args -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-Tests() {
  $choices = @(
    @{ name = 'validate-config.ps1'; label = 'Validate configuration'; args = @{} },
    @{ name = 'conformance.ps1'; label = 'Tool-calling conformance test'; args = @{} },
    @{ name = 'test-file-creation.ps1'; label = 'File-creation test'; args = @{} },
    @{ name = 'test-claude-entry.ps1'; label = 'End-to-end Claude Code entry test'; args = @{} },
    @{ name = 'verify-offline.ps1'; label = 'Offline verification'; args = @{} }
  )
  while ($true) {
    Write-Host ""
    Write-Host "=== Tests ==="
    for ($i = 0; $i -lt $choices.Count; $i++) { Write-Host (" {0}) {1}" -f ($i + 1), $choices[$i].label) }
    Write-Host " 0) Back to main menu"
    $c = Read-Host "Choose a test"
    if ($c -eq '0') { return }
    $idx = [int]::TryParse($c, [ref]0)
    if (-not $idx -or $idx -lt 1 -or $idx -gt $choices.Count) { Write-Host "Invalid choice."; continue }
    $ch = $choices[$idx - 1]
    Write-Host ""
    Write-Host ("=== {0} ===" -f $ch.label)
    Run-Script $ch.name $ch.args -ShowOutput
    Write-Host "Press Enter to return to the tests menu."; Read-Host | Out-Null
  }
}

function Menu-Tuning() {
  $choices = @(
    @{ name = 'tune-report.ps1'; label = 'Show the tuning report'; args = @{} },
    @{ name = 'probe-sparse.ps1'; label = 'Probe sparse / small candidate models'; args = @{} },
    @{ name = 'catalog-probe.ps1'; label = 'Probe the Hugging Face catalogue'; args = @{} },
    @{ name = 'tune-queue.ps1'; label = 'Run the tuning queue'; args = @{} },
    @{ name = 'tune-candidate.ps1'; label = 'Test one candidate model'; args = @{} }
  )
  while ($true) {
    Write-Host ""
    Write-Host "=== Model tuning ==="
    for ($i = 0; $i -lt $choices.Count; $i++) { Write-Host (" {0}) {1}" -f ($i + 1), $choices[$i].label) }
    Write-Host " 0) Back to main menu"
    $c = Read-Host "Choose a tuning task"
    if ($c -eq '0') { return }
    $idx = [int]::TryParse($c, [ref]0)
    if (-not $idx -or $idx -lt 1 -or $idx -gt $choices.Count) { Write-Host "Invalid choice."; continue }
    $ch = $choices[$idx - 1]
    $extraArgs = @{}
    if ($ch.name -eq 'tune-queue.ps1') {
      $q = Read-Host "Queue file (default: config\tune-queue.txt)"
      if ($q) { $extraArgs['Queue'] = $q.Trim() }
      $m = Read-Host "Max candidates to test (0 = all, default 0)"
      if ($m -match '^\d+$' -and [int]$m -gt 0) { $extraArgs['Max'] = [int]$m }
    } elseif ($ch.name -eq 'tune-candidate.ps1') {
      $repo = Read-Host "Repository (owner/name on Hugging Face)"
      $file = Read-Host "GGUF file name"
      if (-not $repo -or -not $file) { Write-Host "Repository and file are required."; continue }
      $extraArgs = @{ Repo = $repo.Trim(); File = $file.Trim() }
      $v = Read-Host "Variants (comma separated, default base,tb12,kv8_ctx16,ngram_simple)"
      if ($v) { $extraArgs['Variants'] = $v.Trim() }
    } elseif ($ch.name -eq 'catalog-probe.ps1') {
      $seed = Read-Host "Seed file (default: config\catalog-seed.txt)"
      if ($seed) { $extraArgs['Seed'] = $seed.Trim() }
    } elseif ($ch.name -eq 'probe-sparse.ps1') {
      $search = Read-Host "Search terms (semicolon separated, default built-in list)"
      if ($search) { $extraArgs['Search'] = $search.Trim() }
    }
    Write-Host ""
    Write-Host ("=== {0} ===" -f $ch.label)
    Run-Script $ch.name $extraArgs -ShowOutput
    Write-Host "Press Enter to return to the tuning menu."; Read-Host | Out-Null
  }
}

function Menu-Upgrade() {
  $choices = @(
    @{ name = 'upgrade.ps1 -Component engine'; label = 'Upgrade the engine' },
    @{ name = 'upgrade.ps1 -Component claude'; label = 'Upgrade Claude Code' },
    @{ name = 'rollback.ps1 -Component engine -List'; label = 'List engine snapshot versions' },
    @{ name = 'rollback.ps1 -Component claude -List'; label = 'List Claude Code snapshot versions' }
  )
  while ($true) {
    Write-Host ""
    Write-Host "=== Upgrade / rollback ==="
    for ($i = 0; $i -lt $choices.Count; $i++) { Write-Host (" {0}) {1}" -f ($i + 1), $choices[$i].label) }
    Write-Host " 0) Back to main menu"
    $c = Read-Host "Choose an upgrade task"
    if ($c -eq '0') { return }
    $idx = [int]::TryParse($c, [ref]0)
    if (-not $idx -or $idx -lt 1 -or $idx -gt $choices.Count) { Write-Host "Invalid choice."; continue }
    $ch = $choices[$idx - 1]
    if ($ch.name -match 'rollback.ps1.*-List') {
      Write-Host ""
      Run-Script 'rollback.ps1' @{ Component = if ($ch.name -match 'engine') { 'engine' } else { 'claude' }; List = $true } -ShowOutput
    } else {
      $comp = if ($ch.name -match 'engine') { 'engine' } else { 'claude' }
      $skip = Read-YN "Skip the gate tests?" -defaultYes $false
      $sim = Read-YN "Simulate a failure (to exercise rollback)?" -defaultYes $false
      $args = @{ Component = $comp }
      if ($skip) { $args['SkipGate'] = $true }
      if ($sim) { $args['SimulateFailure'] = $true }
      Write-Host ""
      Write-Host ("=== Upgrade $comp ===")
      Run-Script 'upgrade.ps1' $args -ShowOutput
    }
    Write-Host "Press Enter to return to the upgrade menu."; Read-Host | Out-Null
  }
}

function Menu-Automatic() {
  Write-Host ""
  Write-Host "=== Automatic mode (install -> start -> ready) ==="
  $s = Test-State
  Show-State $s
  if (-not $s.docker) {
    Write-Host "Docker is not running. Start Rancher Desktop / Docker, then re-run automatic mode."
    Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
    return
  }
  $needInstall = (-not $s.env) -or (-not $s.engineImg) -or (-not $s.claudeImg) -or (-not $s.model)
  if ($needInstall) {
    Write-Host "Missing pieces detected; running install (tests skipped, cache kept)."
    $rc = Run-Script 'install.ps1' @{ SkipTests = $true } -ShowOutput
    if ($rc -ne 0) { Write-Host "Install failed; automatic mode stopped."; Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null; return }
    $s = Test-State
  } else {
    Write-Host "Stack already installed; skipping install."
  }
  if (-not $s.engineRunning) {
    Write-Host "Starting the engine..."
    $rc = Run-Script 'up.ps1' @{} -ShowOutput
    if ($rc -ne 0 -and $rc -ne 4) { Write-Host "Engine did not become healthy; automatic mode stopped."; Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null; return }
    $s = Test-State
  } else {
    Write-Host "Engine is already running; skipping start."
  }
  Show-State $s
  if ($s.engineRunning) {
    Write-Host "Automatic setup complete. The engine is running and ready."
    Write-Host "To start Claude Code on a project, choose option 4 (Run Claude Code on a project)."
  } else {
    Write-Host "Automatic setup finished but the engine is not running."
  }
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-AutoTune() {
  Write-Host ""
  Write-Host "=== Automatic tuning queue (runs config\tune-queue.txt end-to-end) ==="
  $s = Test-State
  Show-State $s
  if (-not $s.docker) { Write-Host "Docker is not running. Start Rancher Desktop / Docker first."; Write-Host "Press Enter to return."; Read-Host | Out-Null; return }
  if (-not $s.env) { Write-Host "config\.env missing; run option 1 (Install) first."; Write-Host "Press Enter to return."; Read-Host | Out-Null; return }
  if (-not $s.engineImg) { Write-Host "Engine image not built; run option 1 (Install) first."; Write-Host "Press Enter to return."; Read-Host | Out-Null; return }
  if (-not $s.model) { Write-Host "Model not downloaded; run option 1 (Install) first."; Write-Host "Press Enter to return."; Read-Host | Out-Null; return }
  Write-Host "Running full tuning queue (may take an hour or more). Engine will restart between candidates."
  Run-Script 'tune-queue.ps1' @{} -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-Session() {
  Write-Host ""
  Write-Host "=== Show last Claude Code session ==="
  $sessions = Read-Host "How many sessions to show (default 1)"
  $max = Read-Host "Max lines per session (default 80)"
  $args = @{}
  if ($sessions -match '^\d+$') { $args['Sessions'] = [int]$sessions }
  if ($max -match '^\d+$') { $args['MaxLines'] = [int]$max }
  Run-Script 'show-last-session.ps1' $args -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

function Menu-Uninstall() {
  Write-Host ""
  Write-Host "=== Uninstall ==="
  Write-Host "This removes containers, network and volumes created by this project."
  Write-Host "Other containers and images are left alone."
  $rm = Read-YN "Also remove the model volume (4.4 GB to re-download)?" -defaultYes $false
  $rc = Read-YN "Also delete config/.env (including the engine password)?" -defaultYes $false
  $args = @{}
  if ($rm) { $args['RemoveModel'] = $true }
  if ($rc) { $args['RemoveConfig'] = $true }
  Write-Host ""
  Run-Script 'uninstall.ps1' $args -ShowOutput
  Write-Host "Press Enter to return to the menu."; Read-Host | Out-Null
}

# Non-interactive dispatch (CI/CD and testing). Prints RESULT lines and exits.
if ($Auto -or $Tests -or $Upgrade -or $RollbackList -or $Session -or $Tune) {
  $s = Test-State
  Show-State $s
  if ($Auto) {
    $needInstall = (-not $s.env) -or (-not $s.engineImg) -or (-not $s.claudeImg) -or (-not $s.model)
    if ($needInstall) {
      Write-Host "Missing pieces detected; running install (tests skipped, cache kept)."
      $rc = Run-Script 'install.ps1' @{ SkipTests = $true } -ShowOutput
      if ($rc -ne 0) { Write-Host "RESULT: WIZARD_AUTO=FAILED STEP=install"; exit 1 }
      $s = Test-State
    } else { Write-Host "Stack already installed; skipping install." }
    if (-not $s.engineRunning) {
      Write-Host "Starting the engine..."
      $rc = Run-Script 'up.ps1' @{} -ShowOutput
      if ($rc -ne 0 -and $rc -ne 4) { Write-Host "RESULT: WIZARD_AUTO=FAILED STEP=start"; exit 1 }
      $s = Test-State
    } else { Write-Host "Engine is already running; skipping start." }
    if ($s.engineRunning) { Write-Host "RESULT: WIZARD_AUTO=OK"; exit 0 }
    Write-Host "RESULT: WIZARD_AUTO=FAILED STEP=start"; exit 1
  }
  if ($Tests) {
    $rcs = @()
    foreach ($t in @('validate-config.ps1', 'conformance.ps1', 'test-file-creation.ps1')) {
      $rc = Run-Script $t @{} -ShowOutput
      $rcs += [pscustomobject]@{ Test = $t; Exit = $rc }
    }
    $fail = @($rcs | Where-Object { $_.Exit -ne 0 })
    if ($fail.Count) { Write-Host ("RESULT: WIZARD_TESTS=FAILED " + (($fail | ForEach-Object { "$($_.Test)($($_.Exit))" }) -join ',')); exit 1 }
    Write-Host "RESULT: WIZARD_TESTS=OK"; exit 0
  }
  if ($Upgrade) {
    if (-not $Component) { Write-Host "RESULT: WIZARD_UPGRADE=FAILED REASON=component required"; exit 2 }
    Write-Host "Upgrading $Component with gate tests..."
    $rc = Run-Script 'upgrade.ps1' @{ Component = $Component } -ShowOutput
    if ($rc -eq 0) { Write-Host ("RESULT: WIZARD_UPGRADE=OK COMPONENT=$Component"); exit 0 }
    Write-Host ("RESULT: WIZARD_UPGRADE=FAILED COMPONENT=$Component EXIT=$($rc)"); exit 1
  }
  if ($RollbackList) {
    if (-not $Component) { Write-Host "RESULT: WIZARD_ROLLBACK_LIST=FAILED REASON=component required"; exit 2 }
    $rc = Run-Script 'rollback.ps1' @{ Component = $Component; List = $true } -ShowOutput
    if ($rc -eq 0) { Write-Host "RESULT: WIZARD_ROLLBACK_LIST=OK"; exit 0 }
    Write-Host ("RESULT: WIZARD_ROLLBACK_LIST=FAILED COMPONENT=$Component EXIT=$($rc)"); exit 1
  }
  if ($Session) {
    $rc = Run-Script 'show-last-session.ps1' @{} -ShowOutput
    if ($rc -eq 0) { Write-Host "RESULT: WIZARD_SESSION=OK"; exit 0 }
    Write-Host ("RESULT: WIZARD_SESSION=FAILED EXIT=$($rc)"); exit 1
  }
  if ($Tune) {
    $r = Run-Docker 'version --format "server={{.Server.Version}}"' 15 $null 2
    if ($r.TimedOut -or $r.Exit -ne 0) {
      Write-Host "Docker is not running. Start Rancher Desktop / Docker, then run -Tune again."
      Write-Host "RESULT: WIZARD_TUNE=FAILED REASON=docker_down"; exit 2
    }
    Write-Host "Running full tuning queue (may take several hours). Engine will restart between candidates."
    $rc = Run-Script 'tune-queue.ps1' @{} -ShowOutput
    if ($rc -eq 0) { Write-Host "RESULT: WIZARD_TUNE=OK"; exit 0 }
    Write-Host ("RESULT: WIZARD_TUNE=FAILED EXIT=$($rc)"); exit 1
  }
}

# ---------------- main loop ----------------
while ($true) {
  $s = Test-State
  Show-State $s
  Write-Host ""
  Write-Host "=== Claude Code Offline - wizard ==="
  Write-Host " 1) Install / set up the stack"
  Write-Host " 2) Start the engine"
  Write-Host " 3) Stop the engine"
  Write-Host " 4) Run Claude Code on a project"
  Write-Host " 5) Tests (validate, conformance, file creation, entry, offline)"
  Write-Host " 6) Model tuning (report, probe, queue, candidate)"
  Write-Host " 7) Upgrade / rollback engine or Claude Code"
  Write-Host " 8) Automatic setup (install -> start -> ready)"
  Write-Host " 9) Show last Claude Code session"
  Write-Host " 10) Uninstall"
  Write-Host " 11) Tune all candidates (automatic)"
  Write-Host " 0) Exit"
  $choice = Read-Host "Choose an option"
  switch ($choice) {
    '1' { Menu-Install $s }
    '2' { Menu-Start $s }
    '3' { Menu-Stop $s }
    '4' { Menu-Claude $s }
    '5' { Menu-Tests }
    '6' { Menu-Tuning }
    '7' { Menu-Upgrade }
    '8' { Menu-Automatic }
    '9' { Menu-Session }
    '10' { Menu-Uninstall }
    '11' { Menu-AutoTune }
    '0' { Write-Host "Goodbye."; exit 0 }
    default { Write-Host "Invalid option '$choice'. Choose 0-11." }
  }
}
