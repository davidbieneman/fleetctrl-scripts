# Name: Post-Deploy BCD Repair
# Description: Repairs BCD boot configuration after sysprep on Windows 11 24H2+.
# Run On: on_provision
# Execution Mode: serial
# Timeout: 120

# --- Script body below ---
#Requires -RunAsAdministrator
# FleetCTRL Built-In: BCD Repair
$ErrorActionPreference = 'Stop'
$bcdOutput = bcdedit /enum "{current}" 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Output "BCD entry missing - rebuilding"
    bcdedit /rebuildbcd /addallsources 2>&1
    if ($LASTEXITCODE -eq 0) { Write-Output "BCD rebuilt" }
    else { Write-Output "BCD rebuild failed"; exit 1 }
} else {
    Write-Output "BCD OK"
}