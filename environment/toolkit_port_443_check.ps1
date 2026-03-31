# Name: Port 443 Connectivity Check
# Description: Tests TCP 443 connectivity to AVD broker endpoints. If blocked, agent cannot register or maintain heartbeat (Event 3703).
# Category: Environment
# Run On: on_demand
# Execution Mode: serial
# Timeout: 30

# --- Script body below ---
#Requires -RunAsAdministrator
$ErrorActionPreference = 'SilentlyContinue'

$endpoints = @(
    'rdbroker.wvd.microsoft.com',
    'rdweb.wvd.microsoft.com',
    'rddiagnostics.wvd.microsoft.com'
)
$results = @{}
$allOk = $true
foreach ($ep in $endpoints) {
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $tcp.Connect($ep, 443)
        $results[$ep] = 'reachable'
        $tcp.Close()
    } catch {
        $results[$ep] = "blocked: $($_.Exception.Message)"
        $allOk = $false
    }
}
@{ success = $allOk; endpoints = $results } | ConvertTo-Json -Depth 3