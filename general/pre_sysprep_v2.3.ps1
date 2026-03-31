# Name: Pre-Sysprep Remediation v2.3 (WMI)
# Description: Universal pre-sysprep hardening using WMI (locale-independent): BitLocker teardown, AppX cleanup, registry fixes, BCD repair. Handles Win10 through Win11 25H2+ and Server 2022/2025.
# Run On: on_provision
# Execution Mode: serial
# Timeout: 900

# --- Script body below ---
<#
.SYNOPSIS
    Universal Pre-Sysprep Remediation Script v2.3 (WMI / Locale-Independent)
    Battle-tested against Windows 11 25H2 (build 26200.8037) clone VMs.

.DESCRIPTION
    FleetCTRL Golden Image Lifecycle - Pre-Sysprep Phase

    Runs on a golden master VM BEFORE sysprep /generalize. Detects OS version,
    tears down BitLocker, fixes registry state, cleans AppX, and plants post-deploy
    BCD repair scripts as needed per OS version.

    WHY WMI INSTEAD OF Get-BitLockerVolume:
    ─────────────────────────────────────────────────────────────────────────────────
    Get-BitLockerVolume requires the BitLocker PowerShell module, which may be
    absent on: Win10/11 Home (Device Encryption only), Server Core without the
    feature, stripped VDI images, or broken module states. It also returns .NET
    enum *names* which, while not localized, still depend on the module loading.

    Win32_EncryptableVolume WMI class is the lowest-level API. Both manage-bde
    and Get-BitLockerVolume are wrappers around it. It returns pure integers:
      ConversionStatus: 0=FullyDecrypted 1=FullyEncrypted 2=EncryptionInProgress
                        3=DecryptionInProgress 4=EncryptionPaused 5=DecryptionPaused
      ProtectionStatus: 0=Off 1=On 2=Unknown
      KeyProtectorType: 0=Unknown 1=TPM 2=ExternalKey 3=NumericalPassword
                        4=TPMAndPIN 5=TPMAndStartupKey 6=TPMAndPINAndStartupKey
                        7=PublicKey 8=Passphrase

    Zero locale dependency. Zero module dependency. Works on every Windows edition
    and every display language (Dutch, Japanese, Korean, German, etc.).
    ─────────────────────────────────────────────────────────────────────────────────

    What this script handles:
    ─────────────────────────────────────────────────────────────────────────────────
    [OK] BitLocker full teardown (suspend → delete protectors → clear autounlock → off)
    [OK] Nuclear protector cleanup (parse remaining GUIDs and delete individually)
    [OK] OS-version-specific branching (Win10 through Win11 25H2+, Server 2022/2025)
    [OK] PreventDeviceEncryption registry key (24H2+)
    [OK] BDESVC service disable (LTSC 2024 / stubborn cases)
    [OK] Post-deploy BCD repair script via SetupComplete.cmd (24H2+)
    [OK] CryptoSysPrep_Specialize patch (22H2 domain-join hang)
    [OK] Orphaned AppX package removal (blocks sysprep 0x80073cf2)
    [OK] SkipRearm registry fix (sysprep 3-run limit bypass)
    [OK] Reserved Storage via DISM + registry (ShippedWithReserves, ActiveScenario)
    [OK] Upgraded OS / CleanupState / GeneralizationState cleanup
    [OK] Pending reboot detection (warns before you waste a sysprep attempt)
    [OK] Network adapter disable (25H2+ Store app update prevention)
    ─────────────────────────────────────────────────────────────────────────────────

    OS-Specific Behavior:
    ─────────────────────────────────────────────────────────────────────────────────
    Windows 10 (any)       → Full BL teardown + AppX + SkipRearm + ReservedStorage.
    Windows 11 22H2        → Full BL teardown + CryptoSysPrep_Specialize patch.
    Windows 11 23H2        → Full BL teardown + AppX + SkipRearm + ReservedStorage.
    Windows 11 24H2/LTSC   → Full BL teardown + PreventDeviceEncryption + BDESVC
                              disable (LTSC) + post-deploy BCD repair script.
    Windows 11 25H2+       → Same as 24H2 + all-volume decrypt + network warning.
    Windows Server 2022/25 → Full BL teardown. No auto-encrypt extras.
    ─────────────────────────────────────────────────────────────────────────────────

    CLONE VM LESSON LEARNED:
    On clone VMs (different vTPM), manage-bde -off silently fails unless you first:
    (1) suspend protectors, (2) delete all protectors, (3) clear auto-unlock keys.

.PARAMETER SkipDecryptionWait
    Initiate decryption but don't wait for completion.

.PARAMETER PlantPostDeployScript
    Plant SetupComplete.cmd for post-deploy BCD repair. Default: $true for 24H2+.

.PARAMETER DisableNetworkAdapter
    Disable all network adapters before sysprep. Recommended for 25H2+.

.PARAMETER SkipAppxCleanup
    Skip orphaned AppX package detection and removal.

.PARAMETER DryRun
    Report what WOULD be done without making changes.

.NOTES
    Author:  Liquidware / FleetCTRL
    Version: 2.3.0
    Date:    2026-03-15

    Tested: Win11 25H2 (10.0.26200.8037) clone VM, TPM+RecoveryPassword, UsedSpaceOnly
    Locale: Works on any Windows display language (NL, JA, KO, DE, FR, etc.)

    IMPORTANT: Run as Administrator. Run BEFORE sysprep /generalize /oobe /shutdown.
    IMPORTANT: For 24H2+, install June 2025+ cumulative update on the golden image first.
#>

[CmdletBinding()]
param(
    [switch]$SkipDecryptionWait,
    [switch]$PlantPostDeployScript = $true,
    [switch]$DisableNetworkAdapter,
    [switch]$SkipAppxCleanup,
    [switch]$DryRun
)

#Requires -RunAsAdministrator

# ============================================================================
# CONSTANTS: WMI BITLOCKER STATUS CODES
# ============================================================================
# These are integers returned by Win32_EncryptableVolume methods.
# They are NEVER localized -- same on every Windows language.

# ConversionStatus (from GetConversionStatus method)
$CS_FULLY_DECRYPTED       = 0
$CS_FULLY_ENCRYPTED       = 1
$CS_ENCRYPTION_IN_PROGRESS = 2
$CS_DECRYPTION_IN_PROGRESS = 3
$CS_ENCRYPTION_PAUSED     = 4
$CS_DECRYPTION_PAUSED     = 5

# ProtectionStatus (from GetProtectionStatus method)
$PS_OFF     = 0
$PS_ON      = 1
$PS_UNKNOWN = 2

# KeyProtectorType (from GetKeyProtectors method)
$KP_UNKNOWN                   = 0
$KP_TPM                       = 1
$KP_EXTERNAL_KEY              = 2
$KP_NUMERICAL_PASSWORD        = 3   # = RecoveryPassword
$KP_TPM_AND_PIN               = 4
$KP_TPM_AND_STARTUP_KEY       = 5
$KP_TPM_AND_PIN_AND_STARTUP   = 6
$KP_PUBLIC_KEY                = 7
$KP_PASSPHRASE                = 8

# Lookup tables for human-readable logging (English -- log output only, not logic)
$ConversionStatusName = @{
    0 = "FullyDecrypted"
    1 = "FullyEncrypted"
    2 = "EncryptionInProgress"
    3 = "DecryptionInProgress"
    4 = "EncryptionPaused"
    5 = "DecryptionPaused"
}
$ProtectionStatusName = @{
    0 = "Off"
    1 = "On"
    2 = "Unknown"
}
$KeyProtectorTypeName = @{
    0 = "Unknown"
    1 = "TPM"
    2 = "ExternalKey"
    3 = "RecoveryPassword"
    4 = "TPMAndPIN"
    5 = "TPMAndStartupKey"
    6 = "TPMAndPINAndStartupKey"
    7 = "PublicKey"
    8 = "Passphrase"
}

# WMI Namespace
$WMI_BL_NAMESPACE = "root\CIMV2\Security\MicrosoftVolumeEncryption"

# ============================================================================
# CONFIGURATION
# ============================================================================
$ErrorActionPreference = "Stop"
$Script:LogFile = Join-Path $env:WINDIR "Temp\FleetCTRL-PreSysprep-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
$Script:ExitCode = 0

# ============================================================================
# LOGGING
# ============================================================================
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR", "SUCCESS", "ACTION", "SKIP")]
        [string]$Level = "INFO"
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $prefix = switch ($Level) {
        "INFO"    { "[INFO]   " }
        "WARN"    { "[WARN]   " }
        "ERROR"   { "[ERROR]  " }
        "SUCCESS" { "[OK]     " }
        "ACTION"  { "[ACTION] " }
        "SKIP"    { "[SKIP]   " }
    }
    $line = "$timestamp $prefix $Message"
    Write-Host $line -ForegroundColor $(switch ($Level) {
        "INFO"    { "White" }
        "WARN"    { "Yellow" }
        "ERROR"   { "Red" }
        "SUCCESS" { "Green" }
        "ACTION"  { "Cyan" }
        "SKIP"    { "Gray" }
    })
    Add-Content -Path $Script:LogFile -Value $line -ErrorAction SilentlyContinue
}

# ============================================================================
# OS DETECTION
# ============================================================================
function Get-OSProfile {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $build = [int]$os.BuildNumber
    $caption = $os.Caption
    $version = $os.Version
    $ubr = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name UBR -ErrorAction SilentlyContinue).UBR

    # "Server" and "LTSC" appear in the OS caption as internal identifiers
    # across all locales (tested: they are not translated)
    $isServer = $caption -match "Server"
    $isLTSC   = $caption -match "LTSC"

    $profile = [PSCustomObject]@{
        Caption                 = $caption
        Version                 = $version
        BuildNumber             = $build
        UBR                     = $ubr
        FullBuild               = "$build.$ubr"
        IsServer                = $isServer
        IsLTSC                  = $isLTSC
        FeatureRelease          = "Unknown"
        RiskLevel               = "LOW"
        NeedsBCDFix             = $false
        NeedsPreventAutoEncrypt = $false
        NeedsAllVolumeCheck     = $false
        NeedsCryptoSysprepFix   = $false
        NeedsServiceDisable     = $false
        NeedsNetworkWarning     = $false
    }

    if ($isServer) {
        if     ($build -ge 26100) { $profile.FeatureRelease = "Server 2025" }
        elseif ($build -ge 20348) { $profile.FeatureRelease = "Server 2022" }
        else                      { $profile.FeatureRelease = "Server (older)" }
        $profile.RiskLevel = "LOW"
    }
    elseif ($build -ge 26200) {
        $profile.FeatureRelease = "Win11 25H2+"
        $profile.RiskLevel = "CRITICAL"
        $profile.NeedsBCDFix = $true
        $profile.NeedsPreventAutoEncrypt = $true
        $profile.NeedsAllVolumeCheck = $true
        $profile.NeedsNetworkWarning = $true
    }
    elseif ($build -ge 26100 -and -not $isServer) {
        $profile.FeatureRelease = if ($isLTSC) { "Win11 LTSC 2024 (24H2)" } else { "Win11 24H2" }
        $profile.RiskLevel = "HIGH"
        $profile.NeedsBCDFix = $true
        $profile.NeedsPreventAutoEncrypt = $true
        $profile.NeedsServiceDisable = $isLTSC
    }
    elseif ($build -ge 22631) { $profile.FeatureRelease = "Win11 23H2";  $profile.RiskLevel = "LOW" }
    elseif ($build -ge 22621) { $profile.FeatureRelease = "Win11 22H2";  $profile.RiskLevel = "MEDIUM"; $profile.NeedsCryptoSysprepFix = $true }
    elseif ($build -ge 22000) { $profile.FeatureRelease = "Win11 21H2";  $profile.RiskLevel = "LOW" }
    elseif ($build -ge 19041) { $profile.FeatureRelease = "Win10 20H1+"; $profile.RiskLevel = "LOW" }
    else                      { $profile.FeatureRelease = "Win10 (old)"; $profile.RiskLevel = "LOW" }

    return $profile
}

# ============================================================================
# BITLOCKER STATUS VIA WMI (LOCALE-INDEPENDENT, MODULE-FREE)
# ============================================================================
function Get-BitLockerStatusWmi {
    <#
    .DESCRIPTION
        Queries Win32_EncryptableVolume via WMI for all encryptable volumes.
        Returns pure integer status codes -- zero locale or module dependency.

        Namespace: root\CIMV2\Security\MicrosoftVolumeEncryption

        This is the same API that manage-bde and Get-BitLockerVolume wrap.
        If this namespace doesn't exist, BitLocker/Device Encryption is not
        available on this OS edition at all.
    #>
    $results = @()

    try {
        $wmiVolumes = Get-CimInstance -Namespace $WMI_BL_NAMESPACE -ClassName Win32_EncryptableVolume -ErrorAction Stop
    }
    catch {
        Write-Log "WMI BitLocker namespace not available: $_" -Level WARN
        Write-Log "  BitLocker/Device Encryption may not be supported on this OS edition" -Level WARN
        return $results
    }

    foreach ($wv in $wmiVolumes) {
        $drive = $wv.DriveLetter
        if (-not $drive) { continue }  # skip volumes without drive letters

        # Query each WMI method independently so a protector query failure on
        # a clone VM (different vTPM) does NOT hide the encryption status.
        $convStatus = -1
        $encPct = 0
        $protStatus = -1
        $encMethodName = "N/A"
        $protectorIDs = @()
        $protectorTypes = @()
        $protectorDetails = @()

        # 1. ConversionStatus -- CRITICAL: determines IsEncrypted
        try {
            $convResult = Invoke-CimMethod -InputObject $wv -MethodName GetConversionStatus -ErrorAction Stop
            $convStatus = [int]$convResult.ConversionStatus
            $encPct     = [int]$convResult.EncryptionPercentage
        }
        catch {
            Write-Log "WMI GetConversionStatus failed on ${drive}: $_" -Level WARN
        }

        # 2. ProtectionStatus -- informational
        try {
            $protResult = Invoke-CimMethod -InputObject $wv -MethodName GetProtectionStatus -ErrorAction Stop
            $protStatus = [int]$protResult.ProtectionStatus
        }
        catch {
            Write-Log "WMI GetProtectionStatus failed on ${drive}: $_" -Level WARN
        }

        # 3. EncryptionMethod -- informational
        try {
            $encMethodResult = Invoke-CimMethod -InputObject $wv -MethodName GetEncryptionMethod -ErrorAction Stop
            $encMethod = [int]$encMethodResult.EncryptionMethod
            $encMethodName = switch ($encMethod) {
                0 { "None" }
                1 { "AES128+Diffuser" }
                2 { "AES256+Diffuser" }
                3 { "AES128" }
                4 { "AES256" }
                5 { "HardwareEncryption" }
                6 { "XTS-AES128" }
                7 { "XTS-AES256" }
                default { "Unknown($encMethod)" }
            }
        }
        catch {
            Write-Log "WMI GetEncryptionMethod failed on ${drive}: $_" -Level WARN
        }

        # 4. KeyProtectors -- may fail on clone VMs with different vTPM (non-fatal)
        try {
            $protectorsResult = Invoke-CimMethod -InputObject $wv -MethodName GetKeyProtectors -Arguments @{ KeyProtectorType = [uint32]0 } -ErrorAction Stop
            if ($protectorsResult.VolumeKeyProtectorID) {
                $protectorIDs = @($protectorsResult.VolumeKeyProtectorID)
            }
            foreach ($pid in $protectorIDs) {
                $typeResult = Invoke-CimMethod -InputObject $wv -MethodName GetKeyProtectorType -Arguments @{ VolumeKeyProtectorID = $pid } -ErrorAction SilentlyContinue
                if ($typeResult -and $null -ne $typeResult.KeyProtectorType) {
                    $typeInt = [int]$typeResult.KeyProtectorType
                    $typeName = if ($KeyProtectorTypeName.ContainsKey($typeInt)) { $KeyProtectorTypeName[$typeInt] } else { "Type$typeInt" }
                    $protectorTypes += $typeInt
                    $protectorDetails += $typeName
                }
            }
            $protectorTypes = $protectorTypes | Select-Object -Unique
            $protectorDetails = $protectorDetails | Select-Object -Unique
        }
        catch {
            Write-Log "WMI GetKeyProtectors failed on ${drive} (clone vTPM?): $_" -Level WARN
        }

        # Is encrypted? ConversionStatus 1, 2, 4 = has encryption.
        # If ConversionStatus query failed (-1), assume encrypted to be safe.
        $isEncrypted = if ($convStatus -eq -1) { $true } else {
            $convStatus -in @($CS_FULLY_ENCRYPTED, $CS_ENCRYPTION_IN_PROGRESS, $CS_ENCRYPTION_PAUSED)
        }
        $isProtectionOn = ($protStatus -eq $PS_ON)

        $convName = if ($convStatus -eq -1) { "QueryFailed(assumed-encrypted)" }
                    elseif ($ConversionStatusName.ContainsKey($convStatus)) { $ConversionStatusName[$convStatus] }
                    else { "Unknown($convStatus)" }

        $results += [PSCustomObject]@{
            Drive              = $drive
            IsEncrypted        = $isEncrypted
            ProtectionOn       = $isProtectionOn
            ConversionStatus   = $convStatus
            ConversionName     = $convName
            ProtectionStatus   = $protStatus
            EncryptionPct      = $encPct
            EncryptionMethod   = $encMethodName
            ProtectorTypeInts  = $protectorTypes
            ProtectorTypeNames = $protectorDetails
            ProtectorIDs       = $protectorIDs
            ProtectorCount     = $protectorIDs.Count
            WmiObject          = $wv   # keep reference for wait-loop re-query
        }
    }

    return $results
}

function Get-VolumeDecryptionStatusWmi {
    <#
    .DESCRIPTION
        Quick single-volume status check for the wait loop.
        Re-queries WMI for fresh ConversionStatus + EncryptionPercentage.
    #>
    param([string]$Drive)

    try {
        $wv = Get-CimInstance -Namespace $WMI_BL_NAMESPACE -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$Drive'" -ErrorAction Stop
        if (-not $wv) {
            return [PSCustomObject]@{ IsDecrypted = $true; EncryptionPct = 0; StatusCode = 0; StatusName = "NotFound" }
        }
        $result = Invoke-CimMethod -InputObject $wv -MethodName GetConversionStatus -ErrorAction Stop
        $cs = [int]$result.ConversionStatus
        $pct = [int]$result.EncryptionPercentage
        $name = if ($ConversionStatusName.ContainsKey($cs)) { $ConversionStatusName[$cs] } else { "Unknown($cs)" }

        return [PSCustomObject]@{
            IsDecrypted   = ($cs -eq $CS_FULLY_DECRYPTED)
            EncryptionPct = $pct
            StatusCode    = $cs
            StatusName    = $name
        }
    }
    catch {
        return [PSCustomObject]@{ IsDecrypted = $false; EncryptionPct = -1; StatusCode = -1; StatusName = "QueryFailed" }
    }
}

# ============================================================================
# CHECK FOR JUNE 2025 CUMULATIVE UPDATE (24H2 BCD fix)
# ============================================================================
function Test-June2025CUInstalled {
    $currentBuild = [System.Environment]::OSVersion.Version.Build
    $ubr = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name UBR -ErrorAction SilentlyContinue).UBR
    if ($currentBuild -eq 26100 -and $ubr -ge 4349) { return $true }
    if ($currentBuild -ge 26200) { return $true }
    $juneKB = Get-HotFix -Id "KB5060842" -ErrorAction SilentlyContinue
    if ($juneKB) { return $true }
    return $false
}

# ============================================================================
# REMEDIATION: BITLOCKER FULL TEARDOWN (CLONE-VM AWARE)
# ============================================================================
function Disable-BitLockerOnVolume {
    <#
    .DESCRIPTION
        Battle-tested BitLocker teardown for clone VMs.

        Action commands use manage-bde (universal command syntax).
        Status checks use WMI integers via Get-VolumeDecryptionStatusWmi.
        Result validation uses $LASTEXITCODE (integer, not localized text).

        Sequence:
          [1] Suspend protectors    (manage-bde -protectors -disable)
          [2] Delete by type        (manage-bde -protectors -delete -Type <type>)
          [3] Delete by GUID        (nuclear fallback for stragglers)
          [4] Clear auto-unlock     (THE key step for clone VMs)
          [5] Start decryption      (manage-bde -off)
          [6] Wait via WMI polling   (ConversionStatus == 0 means done)
    #>
    param(
        [string]$Drive,
        [PSCustomObject]$VolumeInfo,
        [bool]$WaitForDecryption = $true
    )

    if ($DryRun) {
        Write-Log "[DRY RUN] Would perform full BitLocker teardown on $Drive" -Level ACTION
        Write-Log "[DRY RUN]   Protectors: $($VolumeInfo.ProtectorTypeNames -join ', ')" -Level ACTION
        Write-Log "[DRY RUN]   Encrypted:  $($VolumeInfo.EncryptionPct)%" -Level ACTION
        return $true
    }

    Write-Log "Starting full BitLocker teardown on $Drive ..." -Level ACTION
    Write-Log "  State:       $($VolumeInfo.ConversionName) (code $($VolumeInfo.ConversionStatus))" -Level INFO
    Write-Log "  Protection:  $($ProtectionStatusName[[int]$VolumeInfo.ProtectionStatus]) (code $($VolumeInfo.ProtectionStatus))" -Level INFO
    Write-Log "  Method:      $($VolumeInfo.EncryptionMethod)" -Level INFO
    Write-Log "  Protectors:  $($VolumeInfo.ProtectorTypeNames -join ', ') (count: $($VolumeInfo.ProtectorCount))" -Level INFO
    Write-Log "  Encrypted:   $($VolumeInfo.EncryptionPct)%" -Level INFO

    try {
        # ── [1] Suspend protectors ─────────────────────────────────────
        Write-Log "  [1/6] Suspending protectors on $Drive" -Level ACTION
        manage-bde -protectors -disable $Drive 2>&1 | Out-Null
        Write-Log "  [1/6] Exit code: $LASTEXITCODE" -Level $(if ($LASTEXITCODE -eq 0) { "SUCCESS" } else { "WARN" })

        # ── [2] Delete all protectors by type ──────────────────────────
        # Type parameter values are NOT localized -- they are manage-bde keywords
        Write-Log "  [2/6] Deleting all protectors by type" -Level ACTION
        foreach ($type in @("RecoveryPassword", "TPM", "TPMAndPIN", "TPMAndStartupKey", "TPMAndPINAndStartupKey", "ExternalKey", "Password")) {
            manage-bde -protectors -delete $Drive -Type $type 2>&1 | Out-Null
        }
        Write-Log "  [2/6] Type sweep complete" -Level SUCCESS

        # ── [3] Nuclear fallback -- delete remaining by GUID ────────────
        # GUID format {xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx} is universal
        $remainingOutput = manage-bde -protectors -get $Drive 2>&1 | Out-String
        $guidPattern = '\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}'
        $remainingIDs = [regex]::Matches($remainingOutput, $guidPattern)
        if ($remainingIDs.Count -gt 0) {
            Write-Log "  [3/6] $($remainingIDs.Count) protector(s) remain -- deleting by GUID" -Level WARN
            foreach ($idMatch in $remainingIDs) {
                manage-bde -protectors -delete $Drive -id $idMatch.Value 2>&1 | Out-Null
                Write-Log "  [3/6] Deleted $($idMatch.Value)" -Level ACTION
            }
        } else {
            Write-Log "  [3/6] All protectors cleared" -Level SUCCESS
        }

        # ── [4] Clear auto-unlock keys -- CRITICAL FOR CLONES ──────────
        # Without this, manage-bde -off fails silently on clone VMs.
        # This was THE missing piece that cost hours of debugging.
        Write-Log "  [4/6] Clearing auto-unlock keys on $Drive" -Level ACTION
        manage-bde -autounlock -ClearAllKeys $Drive 2>&1 | Out-Null
        Write-Log "  [4/6] Exit code: $LASTEXITCODE" -Level $(if ($LASTEXITCODE -eq 0) { "SUCCESS" } else { "WARN" })

        # ── [5] Start decryption ───────────────────────────────────────
        Write-Log "  [5/6] Starting decryption on $Drive" -Level ACTION
        manage-bde -off $Drive 2>&1 | Out-Null

        if ($LASTEXITCODE -eq 0) {
            Write-Log "  [5/6] Decryption initiated" -Level SUCCESS
        } else {
            # Check via WMI if already decrypted (don't parse manage-bde text)
            $qc = Get-VolumeDecryptionStatusWmi -Drive $Drive
            if ($qc.IsDecrypted) {
                Write-Log "  [5/6] Volume already decrypted ($($qc.StatusName))" -Level SUCCESS
                return $true
            }
            Write-Log "  [5/6] manage-bde exit code $LASTEXITCODE -- trying Disable-BitLocker cmdlet" -Level WARN
            try {
                Disable-BitLocker -MountPoint $Drive -ErrorAction Stop
                Write-Log "  [5/6] Disable-BitLocker cmdlet succeeded" -Level SUCCESS
            }
            catch {
                Write-Log "  [5/6] BOTH methods failed: $_" -Level ERROR
                $Script:ExitCode = 1
                return $false
            }
        }

        # ── [6] Wait for decryption (WMI integer polling) ──────────────
        if ($WaitForDecryption) {
            Write-Log "  [6/6] Waiting for decryption (WMI polling)..." -Level ACTION
            $maxWaitMin = 120
            $elapsed = 0
            $poll = 5   # fast poll -- "Used Space Only" can decrypt in ~3 min
            $lastPct = -1

            while ($elapsed -lt ($maxWaitMin * 60)) {
                Start-Sleep -Seconds $poll
                $elapsed += $poll
                $s = Get-VolumeDecryptionStatusWmi -Drive $Drive

                if ($s.IsDecrypted -or $s.EncryptionPct -eq 0) {
                    Write-Log "  [6/6] Decryption complete on $Drive ($($s.StatusName), $($s.EncryptionPct)%)" -Level SUCCESS
                    return $true
                }
                if ($s.EncryptionPct -ne $lastPct -and $s.EncryptionPct -ge 0) {
                    $elMin = [math]::Round($elapsed / 60, 1)
                    Write-Log "  [6/6] $($s.StatusName) ... $($s.EncryptionPct)% ($elMin min)" -Level INFO
                    $lastPct = $s.EncryptionPct
                }
            }
            Write-Log "  [6/6] Timeout after $maxWaitMin min!" -Level ERROR
            $Script:ExitCode = 1
            return $false
        } else {
            Write-Log "  [6/6] SKIPPED (SkipDecryptionWait)" -Level SKIP
        }
        return $true
    }
    catch {
        Write-Log "BitLocker teardown FAILED on ${Drive}: $_" -Level ERROR
        $Script:ExitCode = 1
        return $false
    }
}

# ============================================================================
# REMEDIATION: PREVENT AUTO RE-ENCRYPTION (24H2+)
# ============================================================================
function Set-PreventDeviceEncryption {
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker"
    $regName = "PreventDeviceEncryption"

    if ($DryRun) {
        Write-Log "[DRY RUN] Would set $regName = 1" -Level ACTION
        return
    }

    try {
        if (-not (Test-Path $regPath)) {
            New-Item -Path $regPath -Force | Out-Null
        }
        Set-ItemProperty -Path $regPath -Name $regName -Value 1 -Type DWord -Force
        Write-Log "Set $regName = 1" -Level SUCCESS
    }
    catch {
        Write-Log "Failed to set $regName : $_" -Level ERROR
        $Script:ExitCode = 1
    }
}

# ============================================================================
# REMEDIATION: DISABLE BDESVC SERVICE
# ============================================================================
function Disable-BitLockerService {
    if ($DryRun) {
        Write-Log "[DRY RUN] Would disable BDESVC" -Level ACTION
        return
    }

    try {
        $svc = Get-Service -Name "BDESVC" -ErrorAction SilentlyContinue
        if ($svc) {
            Stop-Service -Name "BDESVC" -Force -ErrorAction SilentlyContinue
            Set-Service -Name "BDESVC" -StartupType Disabled
            Write-Log "BDESVC stopped and disabled" -Level SUCCESS
        } else {
            Write-Log "BDESVC not found" -Level SKIP
        }
    }
    catch {
        Write-Log "Failed to disable BDESVC: $_" -Level ERROR
        $Script:ExitCode = 1
    }
}

# ============================================================================
# REMEDIATION: POST-DEPLOY BCD REPAIR (24H2+)
# ============================================================================
function Install-PostDeployBCDRepairScript {
    # bcdedit, sc, reg -- all use universal command syntax, no localized output parsing
    $scriptsDir = Join-Path $env:WINDIR "Setup\Scripts"
    $scriptPath = Join-Path $scriptsDir "SetupComplete.cmd"

    if ($DryRun) {
        Write-Log "[DRY RUN] Would create $scriptPath" -Level ACTION
        return
    }

    try {
        if (-not (Test-Path $scriptsDir)) {
            New-Item -Path $scriptsDir -ItemType Directory -Force | Out-Null
        }

        $scriptContent = @"
@echo off
REM FleetCTRL Post-Deploy BCD Repair v2.3
REM Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
REM OS: $($Script:OSProfile.FeatureRelease) (Build $($Script:OSProfile.FullBuild))
echo [FleetCTRL] BCD repair starting %DATE% %TIME% >> %WINDIR%\Temp\FleetCTRL-PostDeploy.log
bcdedit -set {current} osdevice partition=C:
bcdedit -set {current} device partition=C:
sc config BDESVC start= demand
reg delete "HKLM\SYSTEM\CurrentControlSet\Control\BitLocker" /v PreventDeviceEncryption /f 2>nul
echo [FleetCTRL] BCD repair complete >> %WINDIR%\Temp\FleetCTRL-PostDeploy.log
del "%~f0" 2>nul
"@
        if (Test-Path $scriptPath) {
            Write-Log "Existing SetupComplete.cmd found -- prepending BCD repair" -Level WARN
            $existing = Get-Content $scriptPath -Raw
            $scriptContent = $scriptContent.Replace('del "%~f0" 2>nul', "") + "`r`n" + $existing
        }

        Set-Content -Path $scriptPath -Value $scriptContent -Encoding ASCII -Force
        Write-Log "Post-deploy BCD repair script installed at $scriptPath" -Level SUCCESS
    }
    catch {
        Write-Log "Failed to create post-deploy script: $_" -Level ERROR
        $Script:ExitCode = 1
    }
}

# ============================================================================
# REMEDIATION: CRYPTOSYSPREP_SPECIALIZE (22H2)
# ============================================================================
function Repair-CryptoSysprepSpecialize {
    # "CryptoSysPrep_Specialize" is an internal XML identifier, not localized
    $xml = Join-Path $env:WINDIR "System32\Sysprep\ActionFiles\Specialize.xml"

    if (-not (Test-Path $xml)) {
        Write-Log "Specialize.xml not found" -Level SKIP
        return
    }

    if ($DryRun) {
        Write-Log "[DRY RUN] Would patch Specialize.xml" -Level ACTION
        return
    }

    try {
        $content = Get-Content $xml -Raw
        if ($content -match "CryptoSysPrep_Specialize") {
            Copy-Item $xml "$xml.fleetctrl.bak" -Force
            $patched = $content -replace '(<imaging.*?CryptoSysPrep_Specialize.*?/>)', '<!-- FleetCTRL disabled --><!-- $1 -->'
            Set-Content -Path $xml -Value $patched -Encoding UTF8 -Force
            Write-Log "Patched Specialize.xml (CryptoSysPrep_Specialize disabled)" -Level SUCCESS
        } else {
            Write-Log "CryptoSysPrep_Specialize not found in Specialize.xml -- no patch needed" -Level SKIP
        }
    }
    catch {
        Write-Log "Specialize.xml patch failed: $_" -Level ERROR
        $Script:ExitCode = 1
    }
}

# ============================================================================
# REMEDIATION: ORPHANED APPX PACKAGES
# ============================================================================
function Remove-OrphanedAppxPackages {
    <#
    .DESCRIPTION
        Detects and removes AppX/MSIX packages installed per-user but NOT provisioned
        for all users. These block sysprep with error 0x80073cf2.

        IMPORTANT: We compare by .Name (the DisplayName equivalent on installed
        packages) against .DisplayName on provisioned packages. Using PackageName
        vs PackageFullName would produce false positives -- they are different formats.

        Known offenders across OS versions:
        - Microsoft.Ink.Handwriting.Main.en-US (25H2)
        - Microsoft.MicrosoftEdge.Stable (Win10 22H2 post-Nov2023)
        - Various Store apps that auto-updated during image prep
    #>
    if ($SkipAppxCleanup) {
        Write-Log "AppX cleanup skipped (-SkipAppxCleanup)" -Level SKIP
        return
    }

    Write-Log "Scanning for orphaned AppX packages..." -Level ACTION

    try {
        # Build a lookup of provisioned package DisplayNames
        # AppX package names (.Name, .DisplayName) are internal identifiers, not localized
        $provisionedPkgs = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue
        $provisionedNames = @{}
        foreach ($pp in $provisionedPkgs) {
            $provisionedNames[$pp.DisplayName] = $true
        }

        $userPkgs = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue

        # Find packages installed for users but not in the provisioned list
        # Compare by .Name (== DisplayName) -- NOT PackageFullName vs PackageName
        $orphaned = @()
        foreach ($pkg in $userPkgs) {
            if (-not $provisionedNames.ContainsKey($pkg.Name)) {
                # Skip framework packages (dependencies, not user apps)
                if ($pkg.IsFramework) { continue }
                # Skip non-removable system packages
                if ($pkg.NonRemovable) { continue }
                $orphaned += $pkg
            }
        }

        # De-duplicate (same package may appear for multiple user SIDs)
        $orphaned = $orphaned | Sort-Object -Property PackageFullName -Unique

        # Safety net: explicitly check known problematic packages
        $knownBad = @(
            "Microsoft.Ink.Handwriting.Main*",
            "Microsoft.MicrosoftEdge.Stable*"
        )
        foreach ($pattern in $knownBad) {
            $found = Get-AppxPackage -AllUsers -Name $pattern -ErrorAction SilentlyContinue
            if ($found) {
                $foundProvisioned = $provisionedPkgs | Where-Object { $_.DisplayName -like $pattern }
                if (-not $foundProvisioned) {
                    foreach ($f in $found) {
                        if ($f.PackageFullName -notin ($orphaned | ForEach-Object { $_.PackageFullName })) {
                            $orphaned += $f
                        }
                    }
                }
            }
        }

        if ($orphaned.Count -eq 0) {
            Write-Log "No orphaned AppX packages found" -Level SUCCESS
            return
        }

        Write-Log "Found $($orphaned.Count) orphaned AppX package(s):" -Level WARN
        foreach ($pkg in $orphaned) {
            Write-Log "  - $($pkg.Name) ($($pkg.PackageFullName))" -Level WARN
        }

        if ($DryRun) {
            Write-Log "[DRY RUN] Would remove the above packages" -Level ACTION
            return
        }

        foreach ($pkg in $orphaned) {
            try {
                Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
                Write-Log "  Removed: $($pkg.Name)" -Level SUCCESS
            }
            catch {
                # Try removing from provisioned store as fallback
                try {
                    Get-AppxProvisionedPackage -Online |
                        Where-Object { $_.DisplayName -eq $pkg.Name } |
                        Remove-AppxProvisionedPackage -Online -ErrorAction Stop
                    Write-Log "  Deprovisioned: $($pkg.Name)" -Level SUCCESS
                }
                catch {
                    Write-Log "  Could not remove $($pkg.Name): $_ (check setupact.log)" -Level WARN
                }
            }
        }
    }
    catch {
        Write-Log "AppX cleanup error (non-fatal): $_" -Level WARN
    }
}

# ============================================================================
# REMEDIATION: SKIPREARM + RESERVED STORAGE + UPGRADE FLAGS
# ============================================================================
function Repair-SysprepRegistryState {
    <#
    .DESCRIPTION
        Fixes three categories of registry/system state that block sysprep:
        1. SkipRearm -- bypasses the 3-run sysprep limit on clones/iterated images
        2. Reserved Storage -- updates stuck in reserved storage cause validation failure
        3. Upgrade flags -- CleanupState, GeneralizationState, Upgrade key
    #>

    # -- SkipRearm --------------------------------------------------------------------------------------------
    Write-Log "Checking SkipRearm (sysprep run-count limit)..." -Level ACTION
    try {
        $sppPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SoftwareProtectionPlatform'
        $current = Get-ItemProperty -Path $sppPath -Name SkipRearm -ErrorAction SilentlyContinue
        if ($current -and $current.SkipRearm -eq 1) {
            Write-Log "SkipRearm already set to 1" -Level SKIP
        } else {
            if ($DryRun) {
                Write-Log "[DRY RUN] Would set SkipRearm = 1" -Level ACTION
            } else {
                Set-ItemProperty -Path $sppPath -Name SkipRearm -Value 1 -Type DWord -Force
                Write-Log "Set SkipRearm = 1" -Level SUCCESS
            }
        }
    }
    catch { Write-Log "SkipRearm set failed (non-fatal): $_" -Level WARN }

    # -- Reserved Storage ----------------------------------------------------------------------------
    Write-Log "Disabling reserved storage..." -Level ACTION
    try {
        if ($DryRun) {
            Write-Log "[DRY RUN] Would run DISM /Set-ReservedStorageState /State:Disabled" -Level ACTION
        } else {
            # DISM call -- more thorough than registry alone
            $dismResult = DISM.exe /Online /Set-ReservedStorageState /State:Disabled 2>&1 | Out-String
            # Check exit code instead of parsing localized DISM output
            if ($LASTEXITCODE -eq 0) {
                Write-Log "DISM reserved storage disabled" -Level SUCCESS
            } else {
                Write-Log "DISM exit code: $LASTEXITCODE" -Level WARN
            }

            # Belt-and-suspenders: also set registry keys directly
            $rmPath = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\ReserveManager'
            if (Test-Path $rmPath) {
                Set-ItemProperty -Path $rmPath -Name ShippedWithReserves -Value 0 -ErrorAction SilentlyContinue
                Set-ItemProperty -Path $rmPath -Name ActiveScenario -Value 0 -ErrorAction SilentlyContinue
                Write-Log "ReserveManager: ShippedWithReserves=0, ActiveScenario=0" -Level SUCCESS
            }
        }
    }
    catch { Write-Log "Reserved storage cleanup error (non-fatal): $_" -Level WARN }

    # -- Upgrade / CleanupState / GeneralizationState --------------------
    Write-Log "Cleaning upgrade and sysprep state flags..." -Level ACTION
    try {
        if ($DryRun) {
            Write-Log "[DRY RUN] Would clean upgrade and sysprep state flags" -Level ACTION
        } else {
            # Remove Upgrade key (blocks sysprep with 0x0f0036 on upgraded OS)
            Remove-ItemProperty -Path 'HKLM:\SYSTEM\Setup' -Name Upgrade -ErrorAction SilentlyContinue

            $statusPath = 'HKLM:\SYSTEM\Setup\Status\SysprepStatus'
            if (Test-Path $statusPath) {
                # CleanupState = 7 means "clean install" (bypasses upgrade detection)
                $cs = Get-ItemProperty -Path $statusPath -Name CleanupState -ErrorAction SilentlyContinue
                if ($cs -and $cs.CleanupState -ne 7) {
                    Set-ItemProperty -Path $statusPath -Name CleanupState -Value 7 -Type DWord -Force
                    Write-Log "Set CleanupState = 7 (was $($cs.CleanupState))" -Level SUCCESS
                }

                # GeneralizationState = 7 means ready for generalize
                # Fixes dirty state left by a prior failed sysprep attempt
                $gs = Get-ItemProperty -Path $statusPath -Name GeneralizationState -ErrorAction SilentlyContinue
                if ($gs -and $gs.GeneralizationState -ne 7) {
                    Set-ItemProperty -Path $statusPath -Name GeneralizationState -Value 7 -Type DWord -Force
                    Write-Log "Set GeneralizationState = 7 (was $($gs.GeneralizationState))" -Level SUCCESS
                }
            }

            Write-Log "Upgrade and sysprep state flags cleaned" -Level SUCCESS
        }
    }
    catch { Write-Log "Upgrade flag cleanup error (non-fatal): $_" -Level WARN }
}

# ============================================================================
# PRE-FLIGHT: PENDING REBOOT CHECK
# ============================================================================
function Test-PendingReboot {
    # Registry key existence only -- zero text dependency
    Write-Log "Checking for pending reboots..." -Level ACTION

    $pending = $false

    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
        Write-Log "  Windows Update reboot pending" -Level WARN
        $pending = $true
    }
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
        Write-Log "  CBS reboot pending" -Level WARN
        $pending = $true
    }

    if ($pending) {
        Write-Log "PENDING REBOOT DETECTED -- sysprep will fail with 'active scenario' error" -Level ERROR
        Write-Log "  ACTION: Reboot the VM, then re-run this script" -Level ERROR
        $Script:ExitCode = 1
    } else {
        Write-Log "No pending reboots" -Level SUCCESS
    }

    return (-not $pending)
}

# ============================================================================
# MAIN EXECUTION
# ============================================================================
function Invoke-PreSysprepRemediation {
    Write-Log "================================================================" -Level INFO
    Write-Log "FleetCTRL Pre-Sysprep Remediation v2.3 (WMI)" -Level INFO
    Write-Log "================================================================" -Level INFO
    if ($DryRun) { Write-Log "*** DRY RUN MODE -- No changes will be made ***" -Level WARN }
    Write-Log "Log file: $Script:LogFile" -Level INFO
    Write-Log "Culture:  $([System.Globalization.CultureInfo]::CurrentUICulture.Name)" -Level INFO
    Write-Log "" -Level INFO

    # ── Phase 1: OS Detection ──────────────────────────────────────────────
    Write-Log "Phase 1: Detecting OS version..." -Level INFO
    $Script:OSProfile = Get-OSProfile
    $p = $Script:OSProfile

    Write-Log "  OS Caption:       $($p.Caption)" -Level INFO
    Write-Log "  Build:            $($p.FullBuild)" -Level INFO
    Write-Log "  Feature Release:  $($p.FeatureRelease)" -Level INFO
    Write-Log "  Risk Level:       $($p.RiskLevel)" -Level INFO
    Write-Log "  Is Server:        $($p.IsServer)" -Level INFO
    Write-Log "  Is LTSC:          $($p.IsLTSC)" -Level INFO
    Write-Log "" -Level INFO

    # ── Phase 1b: Pre-flight checks ────────────────────────────────────────
    Write-Log "Phase 1b: Pre-flight checks..." -Level INFO
    Test-PendingReboot
    Write-Log "" -Level INFO

    # ── Phase 2: BitLocker Status Audit (WMI) ──────────────────────────────
    Write-Log "Phase 2: Auditing BitLocker status (WMI: Win32_EncryptableVolume)..." -Level INFO
    Write-Log "  (WMI returns integer codes -- locale-independent, module-free)" -Level INFO
    $blStatus = Get-BitLockerStatusWmi

    $anyEncrypted = $false
    foreach ($vol in $blStatus) {
        $protStr = if ($vol.ProtectorTypeNames.Count -gt 0) { $vol.ProtectorTypeNames -join '+' } else { "none" }
        $line = "  $($vol.Drive)  $($vol.ConversionName)(code=$($vol.ConversionStatus))  Prot=$($ProtectionStatusName[[int]$vol.ProtectionStatus])  $($vol.EncryptionPct)%  [$protStr]"
        if ($vol.IsEncrypted) {
            Write-Log $line -Level WARN
            $anyEncrypted = $true
        } else {
            Write-Log $line -Level SUCCESS
        }
    }
    Write-Log "" -Level INFO

    # ── Phase 3: Apply Remediations ────────────────────────────────────────
    Write-Log "Phase 3: Applying remediations for $($p.FeatureRelease)..." -Level INFO
    Write-Log "" -Level INFO

    # --- 3a: BitLocker teardown ---
    if ($anyEncrypted) {
        $volumesToDecrypt = $blStatus | Where-Object { $_.IsEncrypted }

        # Always decrypt ALL encrypted volumes. An encrypted C: blocks sysprep,
        # and encrypted data volumes can cause issues on clone VMs with different vTPMs.
        $volCount = ($volumesToDecrypt | Measure-Object).Count
        Write-Log "Decrypting $volCount encrypted volume(s)" -Level ACTION
        foreach ($vol in $volumesToDecrypt) {
            Disable-BitLockerOnVolume -Drive $vol.Drive -VolumeInfo $vol -WaitForDecryption (-not $SkipDecryptionWait)
        }
    } else {
        Write-Log "No encrypted volumes detected" -Level SKIP
    }

    # --- 3b: Prevent auto re-encryption (24H2+) ---
    if ($p.NeedsPreventAutoEncrypt) {
        Write-Log "" -Level INFO
        Write-Log "Setting PreventDeviceEncryption (24H2+ auto-encrypt prevention)..." -Level ACTION
        Set-PreventDeviceEncryption
    }

    # --- 3c: Disable BDESVC service (LTSC / stubborn) ---
    if ($p.NeedsServiceDisable) {
        Write-Log "" -Level INFO
        Write-Log "Disabling BDESVC service (LTSC requirement)..." -Level ACTION
        Disable-BitLockerService
    }

    # --- 3d: Plant post-deploy BCD repair (24H2+) ---
    if ($p.NeedsBCDFix -and $PlantPostDeployScript) {
        Write-Log "" -Level INFO
        $hasCU = Test-June2025CUInstalled
        if ($hasCU) {
            Write-Log "June 2025+ CU detected -- BCD bug may be fixed natively" -Level SUCCESS
            Write-Log "Installing post-deploy script as safety net" -Level INFO
        } else {
            Write-Log "June 2025 CU NOT detected -- post-deploy BCD repair is REQUIRED" -Level WARN
            Write-Log "Recommendation: Install KB5060842+ on golden image for permanent fix" -Level WARN
        }
        Install-PostDeployBCDRepairScript
    }

    # --- 3e: CryptoSysPrep_Specialize patch (22H2) ---
    if ($p.NeedsCryptoSysprepFix) {
        Write-Log "" -Level INFO
        Write-Log "Checking CryptoSysPrep_Specialize (22H2 domain-join hang)..." -Level ACTION
        Repair-CryptoSysprepSpecialize
    }

    # --- 3f: Network adapter (25H2+) ---
    if ($p.NeedsNetworkWarning) {
        Write-Log "" -Level INFO
        Write-Log "25H2+ RECOMMENDATION: Disconnect network before sysprep" -Level WARN
        Write-Log "  Prevents Store app background updates from breaking sysprep" -Level WARN
        if ($DisableNetworkAdapter) {
            if ($DryRun) {
                Write-Log "[DRY RUN] Would disable all network adapters" -Level ACTION
            } else {
                Get-NetAdapter | Where-Object { $_.Status -eq "Up" } | Disable-NetAdapter -Confirm:$false
                Write-Log "Network adapters disabled" -Level SUCCESS
            }
        }
    }

    # --- 3g: SkipRearm + Reserved Storage + Upgrade flags ---
    Write-Log "" -Level INFO
    Repair-SysprepRegistryState

    # --- 3h: Orphaned AppX packages ---
    Write-Log "" -Level INFO
    Remove-OrphanedAppxPackages

    # ── Phase 4: Final Validation ──────────────────────────────────────────
    Write-Log "" -Level INFO
    Write-Log "Phase 4: Final validation..." -Level INFO

    if (-not $DryRun -and -not $SkipDecryptionWait) {
        $final = Get-VolumeDecryptionStatusWmi -Drive "C:"
        if ($final.IsDecrypted) {
            Write-Log "C: drive confirmed decrypted ($($final.StatusName))" -Level SUCCESS
        } else {
            Write-Log "C: drive STILL ENCRYPTED ($($final.StatusName), $($final.EncryptionPct)%) -- DO NOT run sysprep" -Level ERROR
            $Script:ExitCode = 1
        }
    }

    if ($p.NeedsPreventAutoEncrypt -and -not $DryRun) {
        $regCheck = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker" -Name "PreventDeviceEncryption" -ErrorAction SilentlyContinue
        if ($regCheck -and $regCheck.PreventDeviceEncryption -eq 1) {
            Write-Log "PreventDeviceEncryption key verified" -Level SUCCESS
        } else {
            Write-Log "PreventDeviceEncryption NOT set -- auto-encryption may re-engage!" -Level ERROR
            $Script:ExitCode = 1
        }
    }

    if ($p.NeedsBCDFix -and $PlantPostDeployScript -and -not $DryRun) {
        if (Test-Path (Join-Path $env:WINDIR "Setup\Scripts\SetupComplete.cmd")) {
            Write-Log "Post-deploy BCD repair script verified" -Level SUCCESS
        } else {
            Write-Log "Post-deploy BCD repair script MISSING" -Level ERROR
            $Script:ExitCode = 1
        }
    }

    # ── Summary ────────────────────────────────────────────────────────────
    Write-Log "" -Level INFO
    Write-Log "================================================================" -Level INFO
    Write-Log "SUMMARY" -Level INFO
    Write-Log "================================================================" -Level INFO
    Write-Log "OS:       $($p.FeatureRelease) (Build $($p.FullBuild))" -Level INFO
    Write-Log "Risk:     $($p.RiskLevel)" -Level INFO
    Write-Log "Culture:  $([System.Globalization.CultureInfo]::CurrentUICulture.Name)" -Level INFO

    if ($Script:ExitCode -eq 0) {
        Write-Log "Status:   READY FOR SYSPREP" -Level SUCCESS
        Write-Log "" -Level INFO
        Write-Log "Next step:    sysprep /generalize /oobe /shutdown" -Level INFO
        if ($p.NeedsBCDFix) {
            Write-Log "Post-deploy:  BCD repair runs automatically on first boot" -Level INFO
            Write-Log "              BitLocker can be re-enabled after first boot" -Level INFO
        }
    } else {
        Write-Log "Status:   NOT READY -- fix errors above, then re-run" -Level ERROR
    }

    Write-Log "" -Level INFO
    Write-Log "Full log: $Script:LogFile" -Level INFO
    Write-Log "================================================================" -Level INFO

    return $Script:ExitCode
}

# ── Entry Point ────────────────────────────────────────────────────────────
$exitCode = Invoke-PreSysprepRemediation
exit $exitCode
