# Name: Disk Cleanup (Temp Files)
# Description: Removes temp files, caches, and logs to reduce image size.
# Run On: on_provision
# Execution Mode: serial
# Timeout: 120

# --- Script body below ---
#Requires -RunAsAdministrator
# FleetCTRL Built-In: Disk Cleanup
$ErrorActionPreference = 'SilentlyContinue'
$paths = @("$env:SystemRoot\Temp\*","$env:TEMP\*","$env:SystemRoot\Logs\CBS\*","C:\Users\*\AppData\Local\Temp\*")
$freed = 0
foreach ($p in $paths) {
    $items = Get-ChildItem -Path $p -Recurse -Force -ErrorAction SilentlyContinue
    $size = ($items | Measure-Object -Property Length -Sum).Sum
    Remove-Item -Path $p -Recurse -Force -ErrorAction SilentlyContinue
    $freed += $size
}
Write-Output "Freed $([math]::Round($freed / 1MB, 1)) MB"