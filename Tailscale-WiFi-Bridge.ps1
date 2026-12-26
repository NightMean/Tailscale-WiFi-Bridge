[CmdletBinding(DefaultParameterSetName = "Menu")]
param (
    [ValidateLength(1, 32)]
    [string]$SSID = "WiFi_Hotspot",

    [ValidateLength(8, 63)]
    [string]$Password = "12345678",

    [bool]$AllowAccessToThisPC = $true,

    # Start or stop without the menu.
    [Parameter(Mandatory, ParameterSetName = "Start")]
    [switch]$Start,

    [Parameter(Mandatory, ParameterSetName = "Stop")]
    [switch]$Stop,

    # Internal: encrypted settings passed when the script relaunches itself.
    [string]$RelaunchSettings
)

$ErrorActionPreference = "Stop"

# ============================================================================
# Self-elevation / PowerShell host
#
# WinRT integration used by Windows Mobile Hotspot is most predictable from
# built-in Windows PowerShell 5.1. If this script is launched from PowerShell 7
# or without elevation, it relaunches itself using elevated Windows PowerShell.
# ============================================================================

function Test-IsAdministrator {
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()

    $Principal = New-Object `
        Security.Principal.WindowsPrincipal($Identity)

    return $Principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

# Windows starts elevated processes with a fresh environment, so settings must
# travel on the command line. They are encrypted to keep the Wi-Fi password out
# of process listings and audit logs. Machine scope is required because UAC may
# elevate to a different user account.
function ConvertTo-RelaunchSettings {
    param (
        [Parameter(Mandatory)]
        [hashtable]$Settings
    )

    Add-Type -AssemblyName System.Security

    $Bytes =
        [Text.Encoding]::UTF8.GetBytes(
            ($Settings | ConvertTo-Json -Compress)
        )

    return [Convert]::ToBase64String(
        [Security.Cryptography.ProtectedData]::Protect(
            $Bytes,
            $null,
            [Security.Cryptography.DataProtectionScope]::LocalMachine
        )
    )
}


function ConvertFrom-RelaunchSettings {
    param (
        [Parameter(Mandatory)]
        [string]$Value
    )

    Add-Type -AssemblyName System.Security

    $Bytes =
        [Security.Cryptography.ProtectedData]::Unprotect(
            [Convert]::FromBase64String($Value),
            $null,
            [Security.Cryptography.DataProtectionScope]::LocalMachine
        )

    return [Text.Encoding]::UTF8.GetString($Bytes) | ConvertFrom-Json
}

$Action =
    if ($Start) { "Start" }
    elseif ($Stop) { "Stop" }
    else { "Menu" }

if ($RelaunchSettings) {
    $Settings =
        ConvertFrom-RelaunchSettings -Value $RelaunchSettings

    $Action = $Settings.Action
    $SSID = $Settings.SSID
    $Password = $Settings.Password
    $AllowAccessToThisPC = $Settings.AllowAccessToThisPC
}

$RunningWindowsPowerShell =
    ($PSVersionTable.PSEdition -eq "Desktop")

$RunningAsAdministrator =
    Test-IsAdministrator

if (
    -not $RunningWindowsPowerShell -or
    -not $RunningAsAdministrator
) {
    if ($RelaunchSettings) {
        throw "The script failed to relaunch under elevated Windows PowerShell 5.1."
    }

    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        throw "The script cannot self-elevate because its file path is unavailable."
    }

    if (
        [Environment]::Is64BitOperatingSystem -and
        -not [Environment]::Is64BitProcess
    ) {
        $WindowsPowerShell =
            "$env:SystemRoot\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
    }
    else {
        $WindowsPowerShell =
            "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    }

    if (-not (Test-Path $WindowsPowerShell)) {
        throw "Windows PowerShell 5.1 was not found at: $WindowsPowerShell"
    }

    $EncryptedSettings =
        ConvertTo-RelaunchSettings -Settings @{
            Action              = $Action
            SSID                = $SSID
            Password            = $Password
            AllowAccessToThisPC = $AllowAccessToThisPC
        }

    $Arguments =
        "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -RelaunchSettings $EncryptedSettings"

    Write-Host ""
    Write-Host "Requesting Administrator privileges..." -ForegroundColor Yellow

    if (-not $RunningWindowsPowerShell) {
        Write-Host "Switching to Windows PowerShell 5.1 for WinRT compatibility..." -ForegroundColor Yellow
    }

    $StartProcessArguments = @{
        FilePath         = $WindowsPowerShell
        Verb             = "RunAs"
        ArgumentList     = $Arguments
        WorkingDirectory = Split-Path -Parent $PSCommandPath
    }

    if ($Action -ne "Menu") {
        $StartProcessArguments.Wait = $true
        $StartProcessArguments.PassThru = $true
    }

    try {
        $Process =
            Start-Process @StartProcessArguments
    }
    catch {
        throw "Elevation was cancelled or failed: $($_.Exception.Message)"
    }

    if ($Action -eq "Menu") {
        exit
    }

    if ($Process.ExitCode -ne 0) {
        Write-Host "$Action failed with exit code $($Process.ExitCode). Run the command from an elevated Windows PowerShell prompt to see the error." -ForegroundColor Red
    }
    elseif ($Action -eq "Start") {
        Write-Host "Tailscale WiFi Bridge is running." -ForegroundColor Green
        Write-Host "SSID            : $SSID"
        Write-Host "Password        : $Password"
    }

    exit $Process.ExitCode
}


# ============================================================================
# Configuration
# ============================================================================

$NatName =
    "TailscaleWiFiBridgeNAT"
$LegacyNatName =
    "TailscaleHotspotNAT"

$FirewallRuleName =
    "Tailscale WiFi Bridge - Allow clients to this PC"
$LegacyFirewallRuleName =
    "Tailscale Hotspot - Allow clients to this PC"

$StateDirectory =
    Join-Path $env:ProgramData "TailscaleWiFiBridge"
$StateFile =
    Join-Path $StateDirectory "state.json"

$LegacyStateDirectory =
    Join-Path $env:ProgramData "TailscaleHotspotRouter"
$LegacyStateFile =
    Join-Path $LegacyStateDirectory "state.json"


# ============================================================================
# General helpers
# ============================================================================

function Test-PrintableAscii {
    param (
        [Parameter(Mandatory)]
        [string]$Value
    )

    foreach ($Char in $Value.ToCharArray()) {
        $Code = [int][char]$Char

        if ($Code -lt 32 -or $Code -gt 126) {
            return $false
        }
    }

    return $true
}


function Get-TailscaleExecutable {
    $Command =
        Get-Command "tailscale.exe" `
            -ErrorAction SilentlyContinue

    if ($Command) {
        return $Command.Source
    }

    $DefaultPath =
        Join-Path $env:ProgramFiles "Tailscale\tailscale.exe"

    if (Test-Path $DefaultPath) {
        return $DefaultPath
    }

    throw "tailscale.exe was not found. Install Tailscale first."
}


function Get-TailscaleStatus {
    $Exe = Get-TailscaleExecutable

    # Windows PowerShell turns redirected native stderr into terminating errors
    # under "Stop", and Tailscale prints harmless warnings there.
    $ErrorActionPreference = "Continue"

    $Output =
        & $Exe status --json 2>&1

    $ExitCode =
        $LASTEXITCODE

    $ErrorActionPreference = "Stop"

    if ($ExitCode -ne 0) {
        throw @"
Unable to query Tailscale status.

$($Output -join "`n")
"@
    }

    $Json =
        $Output |
        Where-Object {
            $_ -isnot [Management.Automation.ErrorRecord]
        }

    return (
        ($Json -join "`n") |
        ConvertFrom-Json
    )
}


function Assert-TailscaleRunning {
    $Status =
        Get-TailscaleStatus

    if ($Status.BackendState -ne "Running") {
        throw "Tailscale is not connected. Current state: $($Status.BackendState)"
    }
}


function Assert-Prerequisites {
    if (-not (Get-Command Get-NetNat -ErrorAction SilentlyContinue)) {
        throw "The Windows NetNat PowerShell module is unavailable."
    }

    if (-not (Get-Command New-NetNat -ErrorAction SilentlyContinue)) {
        throw "New-NetNat is unavailable on this Windows installation."
    }

    if (-not (Get-Command Set-NetIPInterface -ErrorAction SilentlyContinue)) {
        throw "The NetTCPIP PowerShell module is unavailable."
    }

    [void](Get-TailscaleExecutable)
}


# ============================================================================
# WinRT / Mobile Hotspot
# ============================================================================

function Initialize-WinRT {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime

    $script:NetworkInformationType =
        [Type]::GetType(
            'Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType=WindowsRuntime',
            $true
        )

    $script:TetheringManagerType =
        [Type]::GetType(
            'Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType=WindowsRuntime',
            $true
        )

    $script:TetheringResultType =
        [Type]::GetType(
            'Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult, Windows.Networking.NetworkOperators, ContentType=WindowsRuntime',
            $true
        )

    # PowerShell cannot directly await WinRT IAsyncOperation/IAsyncAction.
    #
    # Find the System.WindowsRuntimeSystemExtensions AsTask overloads.
    # Do not depend only on ParameterType.Name because that varies between
    # PowerShell/.NET projections.
    $AsTaskMethods =
        [System.WindowsRuntimeSystemExtensions].GetMethods() |
        Where-Object {
            $_.Name -eq "AsTask" -and
            $_.GetParameters().Count -eq 1
        }

    $script:AsTaskOperation =
        $AsTaskMethods |
        Where-Object {
            $_.IsGenericMethodDefinition -and
            $_.GetGenericArguments().Count -eq 1 -and
            (
                $_.GetParameters()[0].ParameterType.ToString() -match
                "IAsyncOperation"
            )
        } |
        Select-Object -First 1

    # Fallback matching method used by the established PowerShell/WinRT
    # pattern if ToString() differs.
    if (-not $script:AsTaskOperation) {
        $script:AsTaskOperation =
            $AsTaskMethods |
            Where-Object {
                $_.IsGenericMethod -and
                $_.GetParameters()[0].ParameterType.Name -eq
                "IAsyncOperation``1"
            } |
            Select-Object -First 1
    }

    $script:AsTaskAction =
        $AsTaskMethods |
        Where-Object {
            -not $_.IsGenericMethod -and
            (
                $_.GetParameters()[0].ParameterType.ToString() -match
                "IAsyncAction"
            )
        } |
        Select-Object -First 1

    if (-not $script:AsTaskAction) {
        $script:AsTaskAction =
            $AsTaskMethods |
            Where-Object {
                -not $_.IsGenericMethod -and
                $_.GetParameters()[0].ParameterType.Name -eq
                "IAsyncAction"
            } |
            Select-Object -First 1
    }

    if (-not $script:AsTaskOperation) {
        $Available =
            $AsTaskMethods |
            ForEach-Object {
                $_.ToString()
            }

        throw @"
Could not locate the WinRT IAsyncOperation<T> AsTask overload.

PowerShell:
$($PSVersionTable.PSVersion)

Edition:
$($PSVersionTable.PSEdition)

Available AsTask overloads:
$($Available -join "`n")
"@
    }

    if (-not $script:AsTaskAction) {
        throw "Could not locate the WinRT IAsyncAction AsTask overload."
    }
}


function Wait-WinRTAction {
    param (
        [Parameter(Mandatory)]
        $AsyncAction
    )

    $Task =
        $script:AsTaskAction.Invoke(
            $null,
            @($AsyncAction)
        )

    # GetAwaiter().GetResult() unwraps the actual exception rather than
    # returning AggregateException from Task.Wait().
    [void]$Task.GetAwaiter().GetResult()
}


function Wait-WinRTOperation {
    param (
        [Parameter(Mandatory)]
        $AsyncOperation,

        [Parameter(Mandatory)]
        [Type]$ResultType
    )

    $Method =
        $script:AsTaskOperation.MakeGenericMethod(
            $ResultType
        )

    $Task =
        $Method.Invoke(
            $null,
            @($AsyncOperation)
        )

    return $Task.GetAwaiter().GetResult()
}


function Get-UpstreamConnectionProfile {
    # Preferred route: Windows default internet profile.
    $Profile =
        $script:NetworkInformationType::
        GetInternetConnectionProfile()

    if ($Profile) {
        return $Profile
    }

    # Fallback route: first profile that indicates internet connectivity.
    $Profiles =
        $script:NetworkInformationType::
        GetConnectionProfiles()

    foreach ($Candidate in $Profiles) {
        $Level =
            $Candidate.GetNetworkConnectivityLevel().ToString()

        if ($Level -eq "InternetAccess") {
            return $Candidate
        }
    }

    return $null
}


function Get-TetheringManager {
    $Profile =
        Get-UpstreamConnectionProfile

    if (-not $Profile) {
        throw "No active network connection is available for Windows Mobile Hotspot."
    }

    $Manager =
        $script:TetheringManagerType::
        CreateFromConnectionProfile($Profile)

    if (-not $Manager) {
        throw "Windows could not create a Mobile Hotspot tethering manager."
    }

    return $Manager
}


function Assert-TetheringSuccess {
    param (
        [Parameter(Mandatory)]
        $Result,

        [Parameter(Mandatory)]
        [string]$Operation
    )

    if ($Result.Status.ToString() -eq "Success") {
        return
    }

    $Details = $null

    try {
        $Details =
            $Result.AdditionalErrorMessage
    }
    catch {
        $Details = $null
    }

    if ([string]::IsNullOrWhiteSpace($Details)) {
        throw "$Operation failed. Status: $($Result.Status)"
    }

    throw "$Operation failed. Status: $($Result.Status). Details: $Details"
}


function Stop-MobileHotspot {
    param (
        [Parameter(Mandatory)]
        $Manager
    )

    # Windows can already be shutting the hotspot down, for example after its
    # sharing service fails. Wait, because it still changes network settings.
    $Deadline =
        (Get-Date).AddSeconds(20)

    while ($Manager.TetheringOperationalState.ToString() -eq "InTransition") {
        if ((Get-Date) -ge $Deadline) {
            throw "Mobile Hotspot did not finish changing state within 20 seconds."
        }

        Start-Sleep -Milliseconds 500
    }

    if ($Manager.TetheringOperationalState.ToString() -ne "On") {
        return
    }

    $Result =
        Wait-WinRTOperation `
            -AsyncOperation (
                $Manager.StopTetheringAsync()
            ) `
            -ResultType $script:TetheringResultType

    Assert-TetheringSuccess `
        -Result $Result `
        -Operation "Stopping Mobile Hotspot"

    Write-Host "Mobile Hotspot stopped." -ForegroundColor Gray
}


function Get-SharingServiceProcessId {
    return [int](
        Get-CimInstance `
            -ClassName Win32_Service `
            -Filter "Name='SharedAccess'" `
            -ErrorAction Stop
    ).ProcessId
}


# Windows Internet Connection Sharing can crash in its DNS relay
# (ipnathlp.dll) when a hotspot starts. Its count of relay users can become
# wrong in a process that WSL keeps alive for days, and the relay settings are
# then missing. A new process starts with a correct count.
function Restart-SharingService {
    $OldProcessId =
        Get-SharingServiceProcessId

    if ($OldProcessId -eq 0) {
        return
    }

    Write-Host "Restarting Windows Internet Connection Sharing..." -ForegroundColor Yellow

    # Do not wait for "Stopped". WSL can start the service again immediately.
    Stop-Service `
        -Name SharedAccess `
        -Force `
        -NoWait `
        -ErrorAction Stop

    $Deadline =
        (Get-Date).AddSeconds(20)

    while ((Get-SharingServiceProcessId) -eq $OldProcessId) {
        if ((Get-Date) -ge $Deadline) {
            throw "The service did not stop within 20 seconds."
        }

        Start-Sleep -Milliseconds 250
    }
}


# ============================================================================
# IPv4 helpers
# ============================================================================

function ConvertTo-IPv4NetworkCIDR {
    param (
        [Parameter(Mandatory)]
        [string]$IPAddress,

        [Parameter(Mandatory)]
        [ValidateRange(0, 32)]
        [int]$PrefixLength
    )

    $Address =
        [Net.IPAddress]::Parse($IPAddress)

    $Bytes =
        $Address.GetAddressBytes()

    if ($Bytes.Length -ne 4) {
        throw "$IPAddress is not an IPv4 address."
    }

    $NetworkBytes =
        New-Object byte[] 4

    $RemainingBits =
        $PrefixLength

    for ($i = 0; $i -lt 4; $i++) {
        if ($RemainingBits -ge 8) {
            $Mask = 255
            $RemainingBits -= 8
        }
        elseif ($RemainingBits -gt 0) {
            $Mask =
                256 - [math]::Pow(
                    2,
                    8 - $RemainingBits
                )

            $RemainingBits = 0
        }
        else {
            $Mask = 0
        }

        $NetworkBytes[$i] =
            [byte](
                $Bytes[$i] -band [byte]$Mask
            )
    }

    $NetworkAddress =
        New-Object Net.IPAddress (, $NetworkBytes)

    return "$($NetworkAddress.IPAddressToString)/$PrefixLength"
}


function Get-HotspotInterface {
    param (
        [int]$TimeoutSeconds = 20
    )

    $Deadline =
        (Get-Date).AddSeconds($TimeoutSeconds)

    do {
        # Normal Windows ICS/Mobile Hotspot address.
        $Standard =
            Get-NetIPAddress `
                -AddressFamily IPv4 `
                -ErrorAction SilentlyContinue |
            Where-Object {
                $_.IPAddress -eq "192.168.137.1"
            } |
            Select-Object -First 1

        if ($Standard) {
            $Adapter =
                Get-NetAdapter `
                    -InterfaceIndex $Standard.InterfaceIndex `
                    -ErrorAction SilentlyContinue

            return [PSCustomObject]@{
                InterfaceIndex = $Standard.InterfaceIndex
                InterfaceAlias = $Standard.InterfaceAlias
                Description    = $Adapter.InterfaceDescription
                IPAddress      = $Standard.IPAddress
                PrefixLength   = $Standard.PrefixLength
            }
        }

        # Fallback if Windows selected another range.
        $Adapters =
            Get-NetAdapter `
                -IncludeHidden `
                -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Status -eq "Up" -and
                (
                    $_.InterfaceDescription -match "Wi-Fi Direct" -or
                    $_.InterfaceDescription -match "Hosted Network"
                )
            }

        foreach ($Adapter in $Adapters) {
            $Address =
                Get-NetIPAddress `
                    -InterfaceIndex $Adapter.ifIndex `
                    -AddressFamily IPv4 `
                    -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.IPAddress -ne "127.0.0.1" -and
                    $_.IPAddress -notlike "169.254.*"
                } |
                Select-Object -First 1

            if ($Address) {
                return [PSCustomObject]@{
                    InterfaceIndex = $Adapter.ifIndex
                    InterfaceAlias = $Adapter.Name
                    Description    = $Adapter.InterfaceDescription
                    IPAddress      = $Address.IPAddress
                    PrefixLength   = $Address.PrefixLength
                }
            }
        }

        Start-Sleep -Milliseconds 500

    } while ((Get-Date) -lt $Deadline)

    throw "Mobile Hotspot started, but its IPv4 interface could not be identified."
}


function Get-ForwardingState {
    param (
        [switch]$ConnectedOnly
    )

    $Interfaces =
        Get-NetIPInterface `
            -AddressFamily IPv4 `
            -ErrorAction Stop |
        Where-Object {
            $_.InterfaceAlias -notmatch "Loopback" -and
            (-not $ConnectedOnly -or $_.ConnectionState -eq "Connected")
        }

    return @(
        foreach ($Interface in $Interfaces) {
            [PSCustomObject]@{
                InterfaceIndex =
                    [int]$Interface.InterfaceIndex

                InterfaceAlias =
                    [string]$Interface.InterfaceAlias

                Forwarding =
                    [string]$Interface.Forwarding
            }
        }
    )
}


function Enable-IPv4Forwarding {
    param (
        [Parameter(Mandatory)]
        $States
    )

    foreach ($State in @($States)) {
        Set-NetIPInterface `
            -InterfaceIndex ([int]$State.InterfaceIndex) `
            -AddressFamily IPv4 `
            -Forwarding Enabled `
            -ErrorAction Stop
    }
}


# Returns a message for each interface that could not be restored.
#
# Windows also changes forwarding while it starts and stops the hotspot. Repeat
# until a later check finds nothing to fix.
function Restore-IPv4Forwarding {
    param (
        [Parameter(Mandatory)]
        $States
    )

    $Failures = @()

    foreach ($Pass in 1..4) {
        if ($Pass -gt 1) {
            Start-Sleep -Seconds 2
        }

        $Interfaces =
            @(Get-NetIPInterface -AddressFamily IPv4 -ErrorAction Stop)

        $Failures = @(
            foreach ($State in @($States)) {
                # Interface indexes can change after a reboot, so match on the
                # alias. Compare with -eq because Wi-Fi Direct aliases contain a
                # literal "*", which -InterfaceAlias would treat as a wildcard.
                $Interface =
                    $Interfaces |
                    Where-Object {
                        $_.InterfaceAlias -eq $State.InterfaceAlias
                    } |
                    Select-Object -First 1

                if (-not $Interface) {
                    if ($Pass -eq 1) {
                        Write-Warning "Interface '$($State.InterfaceAlias)' is no longer present. Its forwarding setting was not restored."
                    }

                    continue
                }

                if ([string]$Interface.Forwarding -eq [string]$State.Forwarding) {
                    continue
                }

                try {
                    Set-NetIPInterface `
                        -InterfaceIndex $Interface.InterfaceIndex `
                        -AddressFamily IPv4 `
                        -Forwarding ([string]$State.Forwarding) `
                        -ErrorAction Stop

                    "IPv4 forwarding on '$($State.InterfaceAlias)': Windows keeps changing it back."
                }
                catch {
                    "IPv4 forwarding on '$($State.InterfaceAlias)': $($_.Exception.Message)"
                }
            }
        )

        if ($Pass -gt 1 -and $Failures.Count -eq 0) {
            return
        }
    }

    return $Failures
}


# Returns the DNS servers on a directly connected network that Windows would
# reach through a different interface.
#
# This occurs when Tailscale accepts a subnet route for the network this PC is
# on. Windows then loses its own DNS queries while forwarding is on.
function Get-MisroutedDnsServer {
    $Addresses =
        @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop)

    foreach ($Client in @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop)) {
        foreach ($Server in @($Client.ServerAddresses)) {
            $OnLink =
                $Addresses |
                Where-Object {
                    $_.InterfaceIndex -eq $Client.InterfaceIndex -and
                    $_.PrefixLength -lt 32 -and
                    $_.IPAddress -ne $Server -and
                    (ConvertTo-IPv4NetworkCIDR $_.IPAddress $_.PrefixLength) -eq
                    (ConvertTo-IPv4NetworkCIDR $Server $_.PrefixLength)
                }

            if (-not $OnLink) {
                continue
            }

            $Route =
                Find-NetRoute -RemoteIPAddress $Server -ErrorAction Stop |
                Where-Object { $_.DestinationPrefix } |
                Select-Object -First 1

            if ($Route.InterfaceIndex -ne $Client.InterfaceIndex) {
                [PSCustomObject]@{
                    InterfaceIndex    = [int]$Client.InterfaceIndex
                    InterfaceAlias    = [string]$Client.InterfaceAlias
                    DestinationPrefix = "$Server/32"
                }
            }
        }
    }
}


function Add-DnsRoute {
    param (
        [Parameter(Mandatory)]
        $Routes
    )

    foreach ($Route in @($Routes)) {
        # ActiveStore: the route does not survive a restart of Windows.
        New-NetRoute `
            -DestinationPrefix $Route.DestinationPrefix `
            -InterfaceIndex $Route.InterfaceIndex `
            -NextHop "0.0.0.0" `
            -RouteMetric 1 `
            -PolicyStore ActiveStore `
            -ErrorAction Stop |
            Out-Null
    }
}


# Removes everything the bridge adds, by name, so that an interrupted start is
# cleaned up too. Returns a message for each step that failed.
function Remove-BridgeConfiguration {
    param (
        $ForwardingStates,

        $DnsRoutes
    )

    foreach ($RuleName in @($FirewallRuleName, $LegacyFirewallRuleName)) {
        try {
            $Rule =
                Get-NetFirewallRule `
                    -DisplayName $RuleName `
                    -ErrorAction SilentlyContinue

            if ($Rule) {
                $Rule | Remove-NetFirewallRule -ErrorAction Stop
                Write-Host "Removed firewall rule: $RuleName" -ForegroundColor Gray
            }
        }
        catch {
            "Firewall rule '$RuleName': $($_.Exception.Message)"
        }
    }

    foreach ($Name in @($NatName, $LegacyNatName)) {
        try {
            if (Get-NetNat -Name $Name -ErrorAction SilentlyContinue) {
                Remove-NetNat -Name $Name -Confirm:$false -ErrorAction Stop
                Write-Host "Removed WinNAT: $Name" -ForegroundColor Gray
            }
        }
        catch {
            "WinNAT '$Name': $($_.Exception.Message)"
        }
    }

    if ($ForwardingStates) {
        try {
            $RestoreFailures =
                @(Restore-IPv4Forwarding -States $ForwardingStates)

            if ($RestoreFailures.Count -eq 0) {
                Write-Host "Restored IPv4 forwarding state." -ForegroundColor Gray
            }

            $RestoreFailures
        }
        catch {
            "IPv4 forwarding: $($_.Exception.Message)"
        }
    }

    # Remove these last. DNS needs them until forwarding is off.
    foreach ($Route in @($DnsRoutes | Where-Object { $_ })) {
        try {
            Get-NetRoute `
                -DestinationPrefix $Route.DestinationPrefix `
                -ErrorAction SilentlyContinue |
            Where-Object {
                $_.InterfaceAlias -eq $Route.InterfaceAlias -and
                $_.NextHop -eq "0.0.0.0"
            } |
            Remove-NetRoute -Confirm:$false -ErrorAction Stop
        }
        catch {
            "DNS route '$($Route.DestinationPrefix)': $($_.Exception.Message)"
        }
    }
}


# ============================================================================
# Persistent state
# ============================================================================

function Save-State {
    param (
        [Parameter(Mandatory)]
        $State
    )

    if (-not (Test-Path $StateDirectory)) {
        New-Item `
            -ItemType Directory `
            -Path $StateDirectory `
            -Force |
            Out-Null
    }

    $State |
        ConvertTo-Json -Depth 8 |
        Set-Content `
            -LiteralPath $StateFile `
            -Encoding UTF8
}


function Get-SavedState {
    if (Test-Path $StateFile) {
        return (
            Get-Content `
                -LiteralPath $StateFile `
                -Raw |
            ConvertFrom-Json
        )
    }

    if (Test-Path $LegacyStateFile) {
        return (
            Get-Content `
                -LiteralPath $LegacyStateFile `
                -Raw |
            ConvertFrom-Json
        )
    }

    return $null
}


# ============================================================================
# START
# ============================================================================

function Start-TailscaleWiFiBridge {
    Write-Host ""
    Write-Host "--- Starting Tailscale WiFi Bridge ---" -ForegroundColor Cyan

    $ExistingState = Get-SavedState
    if ($ExistingState) {
        throw @"
A previous router state already exists:

$StateFile

Run STOP first.
"@
    }

    if (-not (Test-PrintableAscii -Value $Password)) {
        throw "The hotspot password must contain only printable ASCII characters."
    }

    if ($Password -eq "12345678") {
        Write-Warning "The default Wi-Fi password is public. Anyone in range can reach your Tailnet. Set your own with -Password."
    }

    Assert-Prerequisites
    Assert-TailscaleRunning

    # Refuse to overwrite unrelated WinNAT configurations. Check before the
    # Mobile Hotspot settings are changed.
    $ExistingNats =
        @(Get-NetNat -ErrorAction Stop)

    if ($ExistingNats.Count -gt 0) {
        $Descriptions =
            $ExistingNats |
            ForEach-Object {
                "$($_.Name) [$($_.InternalIPInterfaceAddressPrefix)]"
            }

        throw @"
An existing WinNAT configuration was found:

$($Descriptions -join "`n")

This script will not automatically remove another application's NAT.
If the name is $NatName, run STOP to remove it.

Inspect it with:

Get-NetNat
"@
    }

    Initialize-WinRT

    $Manager =
        Get-TetheringManager

    $HotspotStarted =
        $false

    $ForwardingStates =
        @()

    $DnsRoutes =
        @()

    try {
        # --------------------------------------------------------------------
        # Stop an existing hotspot before reconfiguring it.
        # --------------------------------------------------------------------

        Stop-MobileHotspot -Manager $Manager


        # --------------------------------------------------------------------
        # Save existing forwarding settings.
        #
        # Do this before the hotspot starts. Windows turns forwarding on for the
        # shared adapters at that point, and STOP would then keep it on.
        # Include disconnected adapters, because the hotspot adapter is one.
        # --------------------------------------------------------------------

        $ForwardingStates =
            @(Get-ForwardingState)

        $DnsRoutes =
            @(Get-MisroutedDnsServer)

        $State =
            [ordered]@{
                Version           = 4
                HotspotCIDR       = $null
                HotspotGateway    = $null
                HotspotInterface  = $null
                ForwardingStates  = $ForwardingStates
                DnsRoutes         = $DnsRoutes
            }

        Save-State `
            -State $State


        # --------------------------------------------------------------------
        # Prepare Windows networking for the hotspot.
        # --------------------------------------------------------------------

        try {
            Restart-SharingService
        }
        catch {
            Write-Warning "Could not restart Internet Connection Sharing. It can fail while the hotspot is on. $($_.Exception.Message)"
        }

        if ($DnsRoutes.Count -gt 0) {
            Write-Host "Keeping DNS on the local network..." -ForegroundColor Yellow

            Add-DnsRoute `
                -Routes $DnsRoutes
        }


        # --------------------------------------------------------------------
        # Configure hotspot.
        # --------------------------------------------------------------------

        Write-Host "Configuring Mobile Hotspot..." -ForegroundColor Yellow

        $Configuration =
            $Manager.GetCurrentAccessPointConfiguration()

        $Configuration.Ssid =
            $SSID

        $Configuration.Passphrase =
            $Password

        $ConfigureOperation =
            $Manager.ConfigureAccessPointAsync(
                $Configuration
            )

        Wait-WinRTAction `
            -AsyncAction $ConfigureOperation


        # --------------------------------------------------------------------
        # Start hotspot.
        # --------------------------------------------------------------------

        Write-Host "Starting Mobile Hotspot..." -ForegroundColor Yellow

        $StartResult =
            Wait-WinRTOperation `
                -AsyncOperation (
                    $Manager.StartTetheringAsync()
                ) `
                -ResultType $script:TetheringResultType

        Assert-TetheringSuccess `
            -Result $StartResult `
            -Operation "Starting Mobile Hotspot"

        $HotspotStarted =
            $true


        # --------------------------------------------------------------------
        # Discover hotspot interface/subnet.
        # --------------------------------------------------------------------

        $Hotspot =
            Get-HotspotInterface

        $HotspotCIDR =
            ConvertTo-IPv4NetworkCIDR `
                -IPAddress $Hotspot.IPAddress `
                -PrefixLength $Hotspot.PrefixLength

        Write-Host ""
        Write-Host "Hotspot interface detected:" -ForegroundColor Gray
        Write-Host "  Adapter : $($Hotspot.InterfaceAlias)"
        Write-Host "  Gateway : $($Hotspot.IPAddress)"
        Write-Host "  Subnet  : $HotspotCIDR"


        $State.HotspotCIDR = $HotspotCIDR
        $State.HotspotGateway = $Hotspot.IPAddress
        $State.HotspotInterface = $Hotspot.InterfaceAlias

        Save-State `
            -State $State


        # --------------------------------------------------------------------
        # Enable routing.
        # --------------------------------------------------------------------

        Write-Host "Enabling IPv4 forwarding..." -ForegroundColor Yellow

        Enable-IPv4Forwarding `
            -States @(Get-ForwardingState -ConnectedOnly)


        # --------------------------------------------------------------------
        # NAT hotspot clients.
        #
        # Client device:
        #
        #   192.168.137.x
        #          |
        #          v
        #   Host Windows PC / Gateway
        #          |
        #          +--> Normal Wi-Fi / Internet route
        #          +--> Local LAN
        #          +--> Tailscale 100.x route
        #          +--> Tailscale subnet routes
        #
        # Destination is selected using host PC routing table.
        # --------------------------------------------------------------------

        Write-Host "Creating WinNAT for $HotspotCIDR..." -ForegroundColor Yellow

        New-NetNat `
            -Name $NatName `
            -InternalIPInterfaceAddressPrefix $HotspotCIDR `
            -ErrorAction Stop |
            Out-Null


        # --------------------------------------------------------------------
        # Allow hotspot clients to access services hosted on host PC itself.
        # --------------------------------------------------------------------

        if ($AllowAccessToThisPC) {
            $ExistingFirewallRule =
                Get-NetFirewallRule `
                    -DisplayName $FirewallRuleName `
                    -ErrorAction SilentlyContinue

            if ($ExistingFirewallRule) {
                throw "Firewall rule '$FirewallRuleName' already exists unexpectedly."
            }

            Write-Host "Allowing hotspot clients to access this PC..." -ForegroundColor Yellow

            New-NetFirewallRule `
                -DisplayName $FirewallRuleName `
                -Direction Inbound `
                -Action Allow `
                -RemoteAddress $HotspotCIDR `
                -Profile Any `
                -ErrorAction Stop |
                Out-Null
        }


        # --------------------------------------------------------------------
        # Final status
        # --------------------------------------------------------------------

        $TailscaleStatus =
            Get-TailscaleStatus

        $TailIPs =
            @($TailscaleStatus.Self.TailscaleIPs)

        Write-Host ""
        Write-Host "=============================================" -ForegroundColor Green
        Write-Host "   Tailscale WiFi Bridge is running          " -ForegroundColor Green
        Write-Host "=============================================" -ForegroundColor Green
        Write-Host ""
        Write-Host "SSID            : $SSID"
        Write-Host "Password        : $Password"
        Write-Host "Hotspot gateway : $($Hotspot.IPAddress)"
        Write-Host "Hotspot subnet  : $HotspotCIDR"

        if ($TailIPs.Count -gt 0) {
            Write-Host "Tailscale IPs   : $($TailIPs -join ', ')"
        }

        Write-Host ""
        Write-Host "Connected devices require no Tailscale installation." -ForegroundColor Cyan
        Write-Host "They use this host as their transparent gateway."
        Write-Host ""
        Write-Host "No Tailscale route advertisement required."
        Write-Host "No Tailscale admin route approval needed."
        Write-Host ""
    }
    catch {
        $OriginalError =
            $_

        Write-Warning "Startup failed. Rolling back changes..."

        if ($HotspotStarted) {
            try {
                Stop-MobileHotspot -Manager $Manager
            }
            catch {
                Write-Warning "Could not stop Mobile Hotspot: $($_.Exception.Message)"
            }
        }

        $Failures =
            @(Remove-BridgeConfiguration -ForwardingStates $ForwardingStates -DnsRoutes $DnsRoutes)

        if ($Failures.Count -gt 0) {
            Write-Warning "Rollback is incomplete. Run STOP to try again.`n$($Failures -join "`n")"
        }
        else {
            Remove-Item `
                -LiteralPath $StateFile `
                -Force `
                -ErrorAction SilentlyContinue
        }

        throw $OriginalError
    }
}


# ============================================================================
# STOP
# ============================================================================

function Stop-TailscaleWiFiBridge {
    Write-Host ""
    Write-Host "--- Stopping Tailscale WiFi Bridge ---" -ForegroundColor Yellow

    $State =
        Get-SavedState

    if (-not $State) {
        Write-Warning "No saved router state was found. Removing leftover rules only."
    }

    $HotspotFailures = @()

    # Stop the hotspot first. Windows changes forwarding when it stops.
    try {
        Initialize-WinRT
        Stop-MobileHotspot -Manager (Get-TetheringManager)
    }
    catch {
        $HotspotFailures += "Mobile Hotspot: $($_.Exception.Message)"
    }

    $Failures =
        @(Remove-BridgeConfiguration -ForwardingStates $State.ForwardingStates -DnsRoutes $State.DnsRoutes)

    # Keep the state file after a failure. It holds the only copy of the
    # original forwarding settings.
    if ($Failures.Count -eq 0) {
        foreach ($Path in @($StateFile, $LegacyStateFile)) {
            if (Test-Path $Path) {
                Remove-Item -LiteralPath $Path -Force
            }
        }
    }

    $Failures =
        $HotspotFailures + $Failures

    if ($Failures.Count -gt 0) {
        throw "Teardown is incomplete. Run STOP again after you correct the cause.`n$($Failures -join "`n")"
    }

    Write-Host ""
    Write-Host "Teardown complete." -ForegroundColor Green
}


# ============================================================================
# STATUS
# ============================================================================

function Show-TailscaleWiFiBridgeStatus {
    Write-Host ""
    Write-Host "--- Tailscale WiFi Bridge Status ---" -ForegroundColor Cyan
    Write-Host ""

    try {
        $Status =
            Get-TailscaleStatus

        Write-Host "Tailscale       : $($Status.BackendState)"

        $TailIPs =
            @($Status.Self.TailscaleIPs)

        if ($TailIPs.Count -gt 0) {
            Write-Host "Tailscale IPs   : $($TailIPs -join ', ')"
        }
    }
    catch {
        Write-Host "Tailscale       : unavailable"
        Write-Host "Reason          : $($_.Exception.Message)"
    }

    try {
        Initialize-WinRT

        $Manager =
            Get-TetheringManager

        Write-Host "Mobile Hotspot  : $($Manager.TetheringOperationalState)"

        if ($Manager.TetheringOperationalState.ToString() -eq "On") {
            $Configuration =
                $Manager.GetCurrentAccessPointConfiguration()

            Write-Host "SSID            : $($Configuration.Ssid)"
            Write-Host "Password        : $($Configuration.Passphrase)"
        }
    }
    catch {
        Write-Host "Mobile Hotspot  : unknown"
        Write-Host "WinRT error     : $($_.Exception.Message)"
    }

    $State =
        Get-SavedState

    if ($State) {
        Write-Host "Router state    : configured"
        Write-Host "Hotspot subnet  : $($State.HotspotCIDR)"
        Write-Host "Hotspot gateway : $($State.HotspotGateway)"
    }
    else {
        Write-Host "Router state    : not configured"
    }

    $Nat =
        Get-NetNat `
            -Name $NatName `
            -ErrorAction SilentlyContinue

    if (-not $Nat) {
        $Nat = Get-NetNat -Name $LegacyNatName -ErrorAction SilentlyContinue
    }

    if ($Nat) {
        Write-Host "WinNAT          : active ($($Nat.Name))"
        Write-Host "NAT prefix      : $($Nat.InternalIPInterfaceAddressPrefix)"
    }
    else {
        Write-Host "WinNAT          : inactive"
    }

    Write-Host ""
    Write-Host "Active NAT sessions:" -ForegroundColor Gray

    $Sessions =
        Get-NetNatSession `
            -ErrorAction SilentlyContinue

    if ($Sessions) {
        $Sessions |
            Format-Table `
                Protocol,
                InternalSourceAddress,
                InternalSourcePort,
                ExternalSourceAddress,
                ExternalSourcePort,
                RemoteDestinationAddress,
                RemoteDestinationPort `
                -AutoSize
    }
    else {
        Write-Host "  None"
    }

    Write-Host ""
    Write-Host "Connected IPv4 interfaces:" -ForegroundColor Gray

    Get-NetIPInterface `
        -AddressFamily IPv4 `
        -ErrorAction SilentlyContinue |
    Where-Object {
        $_.ConnectionState -eq "Connected"
    } |
    Select-Object `
        InterfaceIndex,
        InterfaceAlias,
        ConnectionState,
        Forwarding,
        InterfaceMetric |
    Format-Table -AutoSize
}

# Compatibility aliases
Set-Alias -Name Start-TailscaleHotspot -Value Start-TailscaleWiFiBridge -ErrorAction SilentlyContinue
Set-Alias -Name Stop-TailscaleHotspot -Value Stop-TailscaleWiFiBridge -ErrorAction SilentlyContinue
Set-Alias -Name Show-TailscaleHotspotStatus -Value Show-TailscaleWiFiBridgeStatus -ErrorAction SilentlyContinue


# ============================================================================
# Entry point
# ============================================================================

if (-not (Test-PrintableAscii -Value $Password)) {
    throw "The hotspot password must contain only printable ASCII characters."
}

if ($Action -eq "Start") {
    Start-TailscaleWiFiBridge
    exit 0
}

if ($Action -eq "Stop") {
    Stop-TailscaleWiFiBridge
    exit 0
}

Clear-Host

do {
    Write-Host ""
    Write-Host "==========================================" -ForegroundColor Cyan
    Write-Host "        Tailscale WiFi Bridge             " -ForegroundColor Cyan
    Write-Host "==========================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "PowerShell      : $($PSVersionTable.PSVersion)"
    Write-Host "Administrator   : Yes"
    Write-Host ""
    Write-Host "1. START hotspot + NAT routing"
    Write-Host "2. STOP hotspot + restore configuration"
    Write-Host "3. Show status / NAT sessions"
    Write-Host "4. Exit"
    Write-Host ""
    Write-Host "------------------------------------------"

    $Choice =
        Read-Host "Select an option (1-4)"

    try {
        switch ($Choice) {
            "1" {
                Start-TailscaleWiFiBridge
            }

            "2" {
                Stop-TailscaleWiFiBridge
            }

            "3" {
                Show-TailscaleWiFiBridgeStatus
            }

            "4" {
                break
            }

            default {
                Write-Warning "Invalid option."
            }
        }
    }
    catch {
        Write-Host ""
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    }

} while ($Choice -ne "4")
