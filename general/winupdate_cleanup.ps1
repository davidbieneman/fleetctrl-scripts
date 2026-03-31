# Name: Windows Update Cleanup
# Description: Clears Windows Update cache so the golden image starts fresh.
# Run On: on_provision
# Execution Mode: serial
# Timeout: 120

# --- Script body below ---
#Requires -RunAsAdministrator
# FleetCTRL Built-In: Windows Update Cleanup
$ErrorActionPreference = 'SilentlyContinue'
Stop-Service -Name wuauserv -Force
Stop-Service -Name bits -Force
Start-Sleep -Seconds 2
$sdPath = "$env:SystemRoot\SoftwareDistribution"
if (Test-Path $sdPath) {
    Remove-Item -Path "$sdPath\Download\*" -Recurse -Force
    Remove-Item -Path "$sdPath\DataStore\*" -Recurse -Force
}
Start-Service -Name wuauserv
Start-Service -Name bits
Write-Output "Windows Update cache cleared"