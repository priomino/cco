# mem-report.ps1 - read-only memory report: Windows commit and kernel counters (language independent), biggest process groups,
# Docker VM memory, disks and .wslconfig. Usage: powershell -ExecutionPolicy Bypass -File .\mem-report.ps1
$ErrorActionPreference = 'Continue'
$o = Get-CimInstance Win32_OperatingSystem
"=== Windows memory ({0}) ===" -f (Get-Date -Format 's')
"free commit {0:N1} GiB of a limit of {1:N1} GiB; free RAM {2:N1} GiB of {3:N1} GiB" -f ($o.FreeVirtualMemory / 1MB), ($o.TotalVirtualMemorySize / 1MB), ($o.FreePhysicalMemory / 1MB), ($o.TotalVisibleMemorySize / 1MB)
$m = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory
if ($m) {
  foreach ($p in 'CommittedBytes', 'CommitLimit', 'PoolNonpagedBytes', 'PoolPagedBytes', 'CacheBytes', 'ModifiedPageListBytes', 'StandbyCacheNormalPriorityBytes', 'StandbyCacheReserveBytes', 'FreeAndZeroPageListBytes') {
    if ($m.PSObject.Properties.Name -contains $p) { "{0,-34} {1,8:N2} GiB" -f $p, ([double]$m.$p / 1GB) }
  }
}
$all = Get-Process
"sum of private bytes of all {0} processes: {1:N1} GiB" -f $all.Count, (($all | Measure-Object PrivateMemorySize64 -Sum).Sum / 1GB)
"=== biggest process groups (private bytes) ==="
$all | Group-Object Name | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Count = $_.Count; PrivateGiB = [math]::Round((($_.Group | Measure-Object PrivateMemorySize64 -Sum).Sum) / 1GB, 2) } } | Sort-Object PrivateGiB -Descending | Select-Object -First 14 | Format-Table -AutoSize | Out-String -Width 120
"=== Docker VM (rancher-desktop) ==="
wsl -d rancher-desktop -u root sh -c "grep -E 'MemTotal|MemFree|MemAvailable|^Cached|SwapTotal|SwapFree' /proc/meminfo"
"=== disks ==="
Get-PSDrive -PSProvider FileSystem | Select-Object Name, @{ n = 'FreeGiB'; e = { [math]::Round($_.Free / 1GB, 1) } }, @{ n = 'UsedGiB'; e = { [math]::Round($_.Used / 1GB, 1) } } | Format-Table -AutoSize | Out-String -Width 120
if (Test-Path "$env:USERPROFILE\.wslconfig") { "=== .wslconfig ==="; Get-Content "$env:USERPROFILE\.wslconfig" } else { '.wslconfig: none' }