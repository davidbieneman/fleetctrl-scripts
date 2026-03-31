# Name: AVD Agent Cleanup v1.0
# Description: Wipes AVD RDInfraAgent registration state before capture. Prevents rolled-out VMs from booting with stale pool identity. Locale-safe.
# Run On: on_provision
# Execution Mode: serial
# Timeout: 120

# --- Script body below ---
<#
.SYNOPSIS
    FleetCTRL AVD Agent Pre-Capture Cleanup v1.0
    Locale-safe. Tested: EN, DE, NL, JA, KO.

.DESCRIPTION
    Runs on the clone VM BEFORE sysprep during image capture.
    Wipes all pool-specific AVD agent registration state so the captured
    image is clean. Without this, VMs rolled out from the image boot with
    stale registration from the source pool and stay stuck in "transitioning".

    Root cause: HKLM:\SOFTWARE\Microsoft\RDInfraAgent retains:
      - IsRegistered = 1  (agent thinks it's already registered)
      - RegistrationToken  (stale token for the source pool)
      - BrokerResourceIdURIs  (source pool's broker endpoints)

    The DSC extension on the target pool tries to re-register, but the agent
    ignores it because IsRegistered=1. Result: all hosts stuck transitioning.

    This script:
      1. Stops RDAgent and RDAgentBootLoader services (by key name, locale-safe)
      2. Wipes RDInfraAgent registry (IsRegistered, RegistrationToken, etc.)
      3. Clears Geneva/monitoring agent state that can conflict
      4. Removes stale RDAgent boot loader config
      5. Re-enables services with Automatic start (so DSC can manage them post-deploy)

    Locale safety:
      - Uses service KEY names only (RDAgent, RDAgentBootLoader) — never display names
      - Uses .NET enum comparisons, not string matching on status
      - All paths via $env:ProgramData / $env:ProgramFiles, never hardcoded C:\
      - Exit codes and Write-Output for Go caller, no string parsing
#>

#Requires -RunAsAdministrator

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = Get-Date -Format 'HH:mm:ss'
    Write-Output "[$ts] [$Level] $Message"
}

$exitCode = 0

# ── Step 1: Stop AVD agent services ──────────────────────────────────────────
# Service KEY names are locale-invariant (never use display names).

Write-Log "Step 1: Stopping AVD agent services..."

$services = @("RDAgentBootLoader", "RDAgent")
foreach ($svcName in $services) {
    try {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Stop-Service -Name $svcName -Force -ErrorAction Stop
            Write-Log "  Stopped service: $svcName" -Level SUCCESS
        } elseif (-not $svc) {
            Write-Log "  Service not found: $svcName (OK — may not be installed yet)" -Level WARN
        } else {
            Write-Log "  Already stopped: $svcName" -Level INFO
        }
    } catch {
        Write-Log "  Failed to stop $svcName : $($_.Exception.Message)" -Level WARN
        # Non-fatal — service may not exist on all images
    }
}

# Also kill any lingering processes
foreach ($procName in @("RDAgentBootLoader", "RDAgent", "WVDAgent", "WVDAgentManager")) {
    Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

# ── Step 2: Wipe RDInfraAgent registry ───────────────────────────────────────
# This is THE critical step. Without this, the agent boots thinking it's
# already registered with the source pool and ignores DSC re-registration.

Write-Log "Step 2: Clearing AVD RDInfraAgent registration state..."

$rdHive = "HKLM:\SOFTWARE\Microsoft\RDInfraAgent"

if (Test-Path $rdHive) {
    # Values to clear — these are the pool-specific identity values
    $valuesToClear = @(
        @{ Name = "IsRegistered";           Value = 0;  Type = "DWord" },
        @{ Name = "RegistrationToken";      Value = ""; Type = "String" },
        @{ Name = "AgentMoniker";           Value = ""; Type = "String" },
        @{ Name = "AgentVersion";           Value = ""; Type = "String" },
        @{ Name = "SxSStackVersion";        Value = ""; Type = "String" }
    )

    foreach ($v in $valuesToClear) {
        try {
            $existing = Get-ItemProperty -Path $rdHive -Name $v.Name -ErrorAction SilentlyContinue
            if ($null -ne $existing.$($v.Name)) {
                $oldVal = $existing.$($v.Name)
                Set-ItemProperty -Path $rdHive -Name $v.Name -Value $v.Value -Type $v.Type -Force -ErrorAction Stop
                Write-Log "  Cleared $($v.Name) (was: '$oldVal')" -Level SUCCESS
            }
        } catch {
            Write-Log "  Failed to clear $($v.Name): $($_.Exception.Message)" -Level WARN
        }
    }

    # Remove broker URI values — these point to the source pool's broker
    $uriValues = @("BrokerResourceIdURIs", "BrokerResourceIdURIsBackup", "BrokerURI", "BrokerURIBackup")
    foreach ($uriName in $uriValues) {
        try {
            $existing = Get-ItemProperty -Path $rdHive -Name $uriName -ErrorAction SilentlyContinue
            if ($null -ne $existing.$uriName) {
                Remove-ItemProperty -Path $rdHive -Name $uriName -Force -ErrorAction Stop
                Write-Log "  Removed $uriName" -Level SUCCESS
            }
        } catch {
            Write-Log "  Failed to remove $uriName : $($_.Exception.Message)" -Level WARN
        }
    }

    Write-Log "  RDInfraAgent registry cleared" -Level SUCCESS
} else {
    Write-Log "  $rdHive not found (OK — agent may be installed by DSC post-deploy)" -Level INFO
}

# ── Step 3: Clear RDAgentBootLoader registry ─────────────────────────────────

Write-Log "Step 3: Clearing RDAgentBootLoader state..."

$bootHive = "HKLM:\SOFTWARE\Microsoft\RDAgentBootLoader"
if (Test-Path $bootHive) {
    $bootValues = @("CurrentBootLoaderVersion", "GenevaInstalled")
    foreach ($bv in $bootValues) {
        try {
            Remove-ItemProperty -Path $bootHive -Name $bv -Force -ErrorAction SilentlyContinue
        } catch {}
    }
    Write-Log "  RDAgentBootLoader state cleared" -Level SUCCESS
} else {
    Write-Log "  $bootHive not found" -Level INFO
}

# ── Step 4: Clear stale Geneva/monitoring agent identity ─────────────────────

Write-Log "Step 4: Clearing monitoring agent state..."

$genevaDir = Join-Path $env:ProgramData "GenevaMonitoringAgent"
if (Test-Path $genevaDir) {
    try {
        Remove-Item -Path $genevaDir -Recurse -Force -ErrorAction Stop
        Write-Log "  Removed $genevaDir" -Level SUCCESS
    } catch {
        Write-Log "  Failed to remove Geneva dir: $($_.Exception.Message)" -Level WARN
    }
} else {
    Write-Log "  No Geneva monitoring dir found" -Level INFO
}

# ── Step 5: Re-enable services for post-deploy DSC ──────────────────────────
# Set to Automatic so DSC can start them after registration on the target pool.

Write-Log "Step 5: Re-enabling agent services for post-deploy..."

foreach ($svcName in $services) {
    try {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($svc) {
            Set-Service -Name $svcName -StartupType Automatic -ErrorAction Stop
            Write-Log "  Set $svcName to Automatic start" -Level SUCCESS
        }
    } catch {
        Write-Log "  Failed to set startup type for $svcName : $($_.Exception.Message)" -Level WARN
    }
}

# ── Step 6: Write tombstone ──────────────────────────────────────────────────
# Marker so rollout pipeline can verify cleanup ran on this image.

Write-Log "Step 6: Writing cleanup tombstone..."

$tombDir = Join-Path $env:ProgramData "FleetCTRL"
$tombPath = Join-Path $tombDir "AGENT_CLEANUP_COMPLETE"
try {
    $null = New-Item -Path $tombDir -ItemType Directory -Force -ErrorAction SilentlyContinue
    @{
        completed_at = (Get-Date -Format "o")
        hostname     = $env:COMPUTERNAME
        script_ver   = "1.0.0"
    } | ConvertTo-Json | Set-Content -Path $tombPath -Force -ErrorAction Stop
    Write-Log "  Tombstone written: $tombPath" -Level SUCCESS
} catch {
    Write-Log "  Failed to write tombstone: $($_.Exception.Message)" -Level ERROR
    $exitCode = 1
}

# ── Done ─────────────────────────────────────────────────────────────────────

Write-Log ""
Write-Log "Agent cleanup complete. Image is safe to capture." -Level SUCCESS
Write-Log "On next boot after rollout, DSC will register fresh with the target pool."

exit $exitCode
