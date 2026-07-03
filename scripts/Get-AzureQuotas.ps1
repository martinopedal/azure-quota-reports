#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Fetches Azure compute and network quotas across subscriptions and locations.

.DESCRIPTION
    Iterates Azure subscriptions and locations, collects VM (compute) and network
    quota/usage data via Azure CLI, and exports results to CSV.
    Supports interactive login, service principal, and managed identity authentication.
    Runs on Windows, macOS, and Linux with PowerShell 7+.

.PARAMETER Locations
    Azure regions to query. Defaults to 'norwayeast'.
    Pass multiple: -Locations norwayeast,westeurope,swedencentral

.PARAMETER AllLocations
    Discover and query all available locations per subscription (exhaustive but slow).

.PARAMETER SubscriptionIds
    Limit scan to specific subscription IDs. Defaults to all enabled subscriptions.

.PARAMETER OutputFile
    CSV output path. Defaults to 'AzureQuotas_TIMESTAMP.csv' in current directory.

.PARAMETER OnlyUsed
    Only include quotas where current usage is greater than zero.

.PARAMETER SkipRegionInfo
    Skip collection of regional enablement, availability zone mapping, and
    zonal enablement data. By default this data is gathered per subscription
    (one ARM 'locations' call each) and written to companion CSV files:
      *_regions.csv       - one row per region: enablement, category, paired
                            region, whether availability zones are supported
                            for the subscription (zonal enablement), and zone
                            count/mappings.
      *_zonemappings.csv  - one row per logical->physical availability zone
                            mapping per subscription and region.

.PARAMETER Quiet
    Suppress terminal table output and informational log messages.
    CSV export and pipeline object output still occur. Warnings and errors are not suppressed.

.PARAMETER HighUsageThreshold
    Usage percentage threshold for the high-usage warning summary. Defaults to 80.
    Set to 0 to disable the high-usage summary.

.PARAMETER AuthMode
    Authentication method:
      CurrentSession   - Use existing 'az login' session (default)
      Interactive      - Launch browser-based interactive login
      ServicePrincipal - Non-interactive login with app credentials
      ManagedIdentity  - Non-interactive login via Azure managed identity

.PARAMETER TenantId
    Tenant ID (required for ServicePrincipal, optional for Interactive).

.PARAMETER ClientId
    Application/client ID (required for ServicePrincipal).

.PARAMETER ClientSecret
    Client secret (required for ServicePrincipal).
    Note: passed via environment variable to avoid process argument exposure.

.EXAMPLE
    .\Get-AzureQuotas.ps1
    # Uses current session, queries norwayeast across all enabled subscriptions.
    # Displays results in terminal and exports to CSV.

.EXAMPLE
    .\Get-AzureQuotas.ps1 -Locations norwayeast,westeurope,swedencentral -OnlyUsed
    # Queries three regions, only exports quotas with usage > 0.

.EXAMPLE
    .\Get-AzureQuotas.ps1 | Where-Object { $_.UsagePercent -gt 90 }
    # Pipe quota objects for downstream filtering.

.EXAMPLE
    .\Get-AzureQuotas.ps1 -Quiet
    # CSV export only, no terminal output. Objects still emitted to pipeline.

.EXAMPLE
    .\Get-AzureQuotas.ps1 -AuthMode Interactive -AllLocations
    # Interactive login, exhaustive scan of all locations.

.EXAMPLE
    .\Get-AzureQuotas.ps1 -AuthMode ServicePrincipal -TenantId <tid> -ClientId <cid> -ClientSecret <secret>
    # Non-interactive service principal authentication.

.EXAMPLE
    .\Get-AzureQuotas.ps1 -AuthMode ManagedIdentity -SubscriptionIds "aaaa-bbbb","cccc-dddd"
    # Managed identity auth, limited to two subscriptions.
#>

[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$Locations = @('norwayeast'),

    [switch]$AllLocations,

    [string[]]$SubscriptionIds,

    [string]$OutputFile,

    [switch]$OnlyUsed,

    [switch]$SkipRegionInfo,

    [switch]$Quiet,

    [ValidateRange(0, 100)]
    [int]$HighUsageThreshold = 80,

    [ValidateSet('CurrentSession', 'Interactive', 'ServicePrincipal', 'ManagedIdentity')]
    [string]$AuthMode = 'CurrentSession',

    [string]$TenantId,
    [string]$ClientId,
    [string]$ClientSecret
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Prerequisites

# Detect platform.
# NOTE: $IsWindows/$IsMacOS/$IsLinux are read-only automatic variables in
# PowerShell 7 (e.g. Azure Cloud Shell). Assigning to them (even via the
# case-insensitive names $isWindows/$isMacOS/$isLinux) throws
# "Cannot overwrite variable IsWindows because it is read-only or constant."
# Use distinct local names instead.
if (Test-Path variable:IsWindows) {
    # PowerShell 6+ : automatic platform variables are available.
    $onWindows = $IsWindows
    $onMacOS   = $IsMacOS
    $onLinux   = $IsLinux
} else {
    # Windows PowerShell 5.1 : no automatic variables, always Windows.
    $onWindows = $true
    $onMacOS   = $false
    $onLinux   = $false
}

# Check Azure CLI
if (-not (Get-Command 'az' -ErrorAction SilentlyContinue)) {
    Write-Error 'Azure CLI (az) is not installed or not found on PATH.'
    Write-Host ''
    Write-Host 'Install Azure CLI for your platform:' -ForegroundColor Yellow
    if ($onWindows) {
        Write-Host '  winget install Microsoft.AzureCLI' -ForegroundColor Cyan
        Write-Host '  or download from https://aka.ms/installazurecli' -ForegroundColor Cyan
    } elseif ($onMacOS) {
        Write-Host '  brew install azure-cli' -ForegroundColor Cyan
    } elseif ($onLinux) {
        Write-Host '  curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash   (Debian/Ubuntu)' -ForegroundColor Cyan
        Write-Host '  sudo rpm --import https://packages.microsoft.com/keys/microsoft.asc && sudo dnf install azure-cli   (Fedora/RHEL)' -ForegroundColor Cyan
    } else {
        Write-Host '  See https://aka.ms/installazurecli' -ForegroundColor Cyan
    }
    Write-Host ''
    Write-Host 'After installing, restart your terminal and run this script again.' -ForegroundColor Yellow
    exit 1
}

#endregion Prerequisites

#region Helpers

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Info','Warn','Error','Success')]
        [string]$Level = 'Info'
    )
    if ($script:Quiet -and $Level -in @('Info', 'Success')) { return }
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $formatted = "[$ts] $($Level.ToUpper().PadRight(7)) $Message"
    switch ($Level) {
        'Info'    { Write-Information $formatted -InformationAction Continue }
        'Warn'    { Write-Warning $formatted }
        'Error'   { Write-Error $formatted -ErrorAction Continue }
        'Success' { Write-Information $formatted -InformationAction Continue }
    }
}

function Invoke-AzCli {
    <#
    .SYNOPSIS
        Wraps az CLI calls with proper exit-code and stderr handling.
        Returns a hashtable: @{ Success; Data; Error; ExitCode }
    #>
    param([Parameter(Mandatory)][string[]]$Arguments)

    # Prevent $ErrorActionPreference from interfering with native command stderr
    $previousNativePref = $null
    if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
        $previousNativePref = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }

    $stdOut = $null
    $stdErr = ''

    try {
        $stdOut = & az @Arguments --only-show-errors 2>&1 |
            ForEach-Object {
                if ($_ -is [System.Management.Automation.ErrorRecord]) {
                    $stdErr += $_.ToString() + "`n"
                } else {
                    $_
                }
            }
    } catch {
        return @{
            Success  = $false
            Data     = $null
            Error    = $_.Exception.Message
            ExitCode = -1
        }
    } finally {
        if ($null -ne $previousNativePref) {
            $PSNativeCommandUseErrorActionPreference = $previousNativePref
        }
    }

    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }

    if ($code -ne 0) {
        $errMsg = if ($stdErr) { $stdErr.Trim() } else { ($stdOut | Out-String).Trim() }
        return @{
            Success  = $false
            Data     = $null
            Error    = $errMsg
            ExitCode = $code
        }
    }

    # Parse JSON output
    $raw = ($stdOut -join "`n").Trim()
    if (-not $raw) {
        return @{ Success = $true; Data = $null; Error = $null; ExitCode = 0 }
    }

    try {
        $parsed = $raw | ConvertFrom-Json
        return @{ Success = $true; Data = $parsed; Error = $null; ExitCode = 0 }
    } catch {
        return @{
            Success  = $false
            Data     = $null
            Error    = "JSON parse failed: $($_.Exception.Message)"
            ExitCode = 0
        }
    }
}

function ConvertTo-SafeLong {
    param([object]$Value, [long]$Default = 0)
    if ($null -eq $Value) { return $Default }
    [long]$parsed = 0
    if ([long]::TryParse("$Value", [ref]$parsed)) { return $parsed }
    return $Default
}

function Get-SafeString {
    param([object]$Value, [string]$Default = '')
    if ($null -eq $Value) { return $Default }
    return "$Value"
}

function Get-Prop {
    <#
    .SYNOPSIS
        Safely reads a (possibly nested) property from an object without
        throwing under 'Set-StrictMode -Version Latest'. Returns $Default
        when any segment along the path is missing or null.
    .EXAMPLE
        Get-Prop $item 'metadata.regionType' 'Unknown'
    #>
    param(
        [object]$Object,
        [Parameter(Mandatory)][string]$Path,
        [object]$Default = $null
    )
    $current = $Object
    foreach ($segment in $Path.Split('.')) {
        if ($null -eq $current) { return $Default }
        if ($current -is [System.Collections.IDictionary]) {
            if (-not $current.Contains($segment)) { return $Default }
            $current = $current[$segment]
            continue
        }
        if ($current -is [psobject] -or $current -is [PSCustomObject]) {
            $member = $current.PSObject.Properties[$segment]
            if ($null -eq $member) { return $Default }
            $current = $member.Value
            continue
        }
        return $Default
    }
    if ($null -eq $current) { return $Default }
    return $current
}

function Limit-String {
    param([string]$Value, [int]$MaxLength = 200)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'No details available' }
    if ($Value.Length -le $MaxLength) { return $Value }
    return $Value.Substring(0, $MaxLength)
}

#endregion Helpers

#region Authentication

Write-Log "Authentication mode: $AuthMode"

switch ($AuthMode) {
    'Interactive' {
        Write-Log 'Launching interactive browser login...'
        $loginArgs = @('login')
        if (-not [string]::IsNullOrWhiteSpace($TenantId)) { $loginArgs += '--tenant', $TenantId }
        $result = Invoke-AzCli -Arguments $loginArgs
        if (-not $result.Success) {
            Write-Log "Interactive login failed: $($result.Error)" -Level Error
            exit 1
        }
        Write-Log 'Interactive login successful' -Level Success
    }

    'ServicePrincipal' {
        if ([string]::IsNullOrWhiteSpace($TenantId) -or
            [string]::IsNullOrWhiteSpace($ClientId) -or
            [string]::IsNullOrWhiteSpace($ClientSecret)) {
            Write-Log 'ServicePrincipal requires -TenantId, -ClientId, and -ClientSecret' -Level Error
            exit 1
        }
        Write-Log "Logging in as service principal $ClientId..."
        try {
            $env:AZURE_CLIENT_SECRET = $ClientSecret
            $result = Invoke-AzCli -Arguments @(
                'login', '--service-principal',
                '--username', $ClientId,
                '--password', $env:AZURE_CLIENT_SECRET,
                '--tenant', $TenantId
            )
        } finally {
            Remove-Item Env:\AZURE_CLIENT_SECRET -ErrorAction SilentlyContinue
        }
        if (-not $result.Success) {
            Write-Log "Service principal login failed: $($result.Error)" -Level Error
            exit 1
        }
        Write-Log 'Service principal login successful' -Level Success
    }

    'ManagedIdentity' {
        Write-Log 'Logging in with managed identity...'
        $result = Invoke-AzCli -Arguments @('login', '--identity')
        if (-not $result.Success) {
            Write-Log "Managed identity login failed: $($result.Error)" -Level Error
            exit 1
        }
        Write-Log 'Managed identity login successful' -Level Success
    }

    'CurrentSession' {
        Write-Log 'Verifying existing Azure CLI session...'
        $result = Invoke-AzCli -Arguments @('account', 'show', '--output', 'json')
        if (-not $result.Success) {
            Write-Log "No active session. Run 'az login' first, or use -AuthMode Interactive." -Level Error
            exit 1
        }
        $signedInAs = 'unknown'
        if ($null -ne $result.Data -and $result.Data -is [PSCustomObject]) {
            if ($null -ne $result.Data.PSObject.Properties['user'] -and
                $null -ne $result.Data.user -and
                $null -ne $result.Data.user.PSObject.Properties['name']) {
                $signedInAs = $result.Data.user.name
            }
        }
        Write-Log "Session active, signed in as: $signedInAs" -Level Success
    }
}

#endregion Authentication

#region Subscription discovery

Write-Log 'Fetching subscriptions...'

$subscriptions = [System.Collections.Generic.List[object]]::new()

if ($SubscriptionIds -and $SubscriptionIds.Count -gt 0) {
    foreach ($sid in $SubscriptionIds) {
        if ([string]::IsNullOrWhiteSpace($sid)) { continue }
        $r = Invoke-AzCli -Arguments @('account', 'show', '--subscription', $sid, '--output', 'json')
        if ($r.Success -and $null -ne $r.Data) {
            $subscriptions.Add($r.Data)
        } else {
            Write-Log "Subscription not found or no access: $sid - $($r.Error)" -Level Warn
        }
    }
} else {
    $r = Invoke-AzCli -Arguments @('account', 'list', '--query', "[?state=='Enabled']", '--output', 'json')
    if (-not $r.Success) {
        Write-Log "Failed to list subscriptions: $($r.Error)" -Level Error
        exit 1
    }
    if ($null -ne $r.Data) {
        foreach ($s in @($r.Data)) {
            if ($null -ne $s) { $subscriptions.Add($s) }
        }
    }
}

if ($subscriptions.Count -eq 0) {
    Write-Log 'No accessible subscriptions found.' -Level Error
    exit 1
}

Write-Log "Found $($subscriptions.Count) subscription(s)" -Level Success

#endregion Subscription discovery

#region Output file setup

if (-not $OutputFile) {
    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
    $OutputFile = Join-Path (Get-Location) "AzureQuotas_$ts.csv"
}

# Validate output directory exists before running a long scan
$outputDir = [System.IO.Path]::GetDirectoryName($OutputFile)
if ($outputDir -and -not (Test-Path $outputDir)) {
    Write-Log "Output directory does not exist: $outputDir" -Level Error
    exit 1
}

# Derive error file path safely using Path APIs (not regex)
$outputBase = [System.IO.Path]::GetFileNameWithoutExtension($OutputFile)
if (-not $outputDir) { $outputDir = Get-Location }
$errorFile        = Join-Path $outputDir "${outputBase}_errors.csv"
$regionFile       = Join-Path $outputDir "${outputBase}_regions.csv"
$zoneMappingFile  = Join-Path $outputDir "${outputBase}_zonemappings.csv"

$scanMode = if ($AllLocations) { 'Exhaustive (all locations)' } else { "Targeted ($($Locations -join ', '))" }
Write-Log "Scan mode: $scanMode"
Write-Log "Output file: $OutputFile"

#endregion Output file setup

#region Main quota collection

$allResults = [System.Collections.Generic.List[PSCustomObject]]::new()
$allErrors  = [System.Collections.Generic.List[PSCustomObject]]::new()
$allRegions      = [System.Collections.Generic.List[PSCustomObject]]::new()
$allZoneMappings = [System.Collections.Generic.List[PSCustomObject]]::new()
$totalSubs  = $subscriptions.Count
$subIdx     = 0

foreach ($sub in $subscriptions) {
    $subIdx++
    $subName = Get-SafeString $sub.name 'Unknown'
    $subId   = Get-SafeString $sub.id   'Unknown'
    Write-Log "[$subIdx/$totalSubs] $subName ($subId)"

    # ---- Regional enablement, zonal enablement, and AZ mappings ----
    # A single ARM 'locations' call (api-version 2022-12-01) returns, per
    # region the subscription can access: enablement/category metadata, paired
    # region, and 'availabilityZoneMappings' (logical->physical zone mapping,
    # present only when availability zones are enabled for the subscription).
    if (-not $SkipRegionInfo) {
        $regionResult = Invoke-AzCli -Arguments @(
            'rest', '--method', 'get',
            '--url', "https://management.azure.com/subscriptions/$subId/locations?api-version=2022-12-01",
            '--output', 'json'
        )

        if ($regionResult.Success) {
            $regionItems = @(Get-Prop $regionResult.Data 'value' @())
            $regionCount = 0
            $zoneCount   = 0
            foreach ($region in $regionItems) {
                if ($null -eq $region) { continue }
                try {
                    $regionName = Get-SafeString (Get-Prop $region 'name') 'Unknown'

                    $zoneMaps = @(Get-Prop $region 'availabilityZoneMappings' @())
                    $zonesSupported = $zoneMaps.Count -gt 0

                    # Flatten logical->physical zone mappings (AZ mapping per sub).
                    $mappingStrings = @()
                    foreach ($zm in $zoneMaps) {
                        if ($null -eq $zm) { continue }
                        $logical  = Get-SafeString (Get-Prop $zm 'logicalZone') ''
                        $physical = Get-SafeString (Get-Prop $zm 'physicalZone') ''
                        $mappingStrings += "$logical=>$physical"
                        $allZoneMappings.Add([PSCustomObject]@{
                            SubscriptionName = $subName
                            SubscriptionId   = $subId
                            Region           = $regionName
                            LogicalZone      = $logical
                            PhysicalZone     = $physical
                        })
                        $zoneCount++
                    }

                    $pairedRegions = @(Get-Prop $region 'metadata.pairedRegion' @())
                    $pairedRegionName = ''
                    if ($pairedRegions.Count -gt 0) {
                        $pairedRegionName = Get-SafeString (Get-Prop $pairedRegions[0] 'name') ''
                    }

                    $allRegions.Add([PSCustomObject]@{
                        SubscriptionName    = $subName
                        SubscriptionId      = $subId
                        Region              = $regionName
                        DisplayName         = Get-SafeString (Get-Prop $region 'displayName') ''
                        RegionalDisplayName = Get-SafeString (Get-Prop $region 'regionalDisplayName') ''
                        Type                = Get-SafeString (Get-Prop $region 'type') ''
                        RegionType          = Get-SafeString (Get-Prop $region 'metadata.regionType') ''
                        RegionCategory      = Get-SafeString (Get-Prop $region 'metadata.regionCategory') ''
                        GeographyGroup      = Get-SafeString (Get-Prop $region 'metadata.geographyGroup') ''
                        PhysicalLocation    = Get-SafeString (Get-Prop $region 'metadata.physicalLocation') ''
                        PairedRegion        = $pairedRegionName
                        ZonesSupported      = $zonesSupported
                        ZoneCount           = $zoneMaps.Count
                        ZoneMappings        = ($mappingStrings -join '; ')
                    })
                    $regionCount++
                } catch {
                    $allErrors.Add([PSCustomObject]@{
                        SubscriptionName = $subName
                        SubscriptionId   = $subId
                        Location         = Get-SafeString (Get-Prop $region 'name') 'Unknown'
                        Provider         = 'Microsoft.Resources/locations'
                        Source           = 'az rest locations'
                        ErrorMessage     = "Region parse error: $($_.Exception.Message)"
                        ExitCode         = 0
                    })
                }
            }
            Write-Log "  Regions: $regionCount region(s), $zoneCount zone mapping(s)" -Level Success
        } else {
            $errMsg = Limit-String $regionResult.Error
            Write-Log "  Regions: FAILED ($errMsg)" -Level Warn
            $allErrors.Add([PSCustomObject]@{
                SubscriptionName = $subName
                SubscriptionId   = $subId
                Location         = 'all'
                Provider         = 'Microsoft.Resources/locations'
                Source           = 'az rest locations'
                ErrorMessage     = $regionResult.Error
                ExitCode         = $regionResult.ExitCode
            })
        }
    }

    # Resolve locations
    if ($AllLocations) {
        $locResult = Invoke-AzCli -Arguments @(
            'account', 'list-locations',
            '--subscription', $subId,
            '--query', '[].name',
            '--output', 'json'
        )
        if ($locResult.Success -and $null -ne $locResult.Data) {
            $queryLocations = @($locResult.Data) | Where-Object { $null -ne $_ }
            if ($queryLocations.Count -eq 0) {
                Write-Log '  No locations returned, falling back to defaults' -Level Warn
                $queryLocations = $Locations
            } else {
                Write-Log "  Discovered $($queryLocations.Count) locations"
            }
        } else {
            Write-Log "  Location discovery failed, falling back to defaults: $($locResult.Error)" -Level Warn
            $queryLocations = $Locations
        }
    } else {
        $queryLocations = $Locations
    }

    $locTotal = $queryLocations.Count
    $locIdx   = 0

    foreach ($loc in $queryLocations) {
        $locIdx++

        # ---- Compute quotas (az vm list-usage) ----
        $computeResult = Invoke-AzCli -Arguments @(
            'vm', 'list-usage',
            '--location', $loc,
            '--subscription', $subId,
            '--output', 'json'
        )

        if ($computeResult.Success) {
            $count = 0
            foreach ($item in @($computeResult.Data)) {
                if ($null -eq $item) { continue }
                try {
                    $usage = ConvertTo-SafeLong $item.currentValue
                    $limit = ConvertTo-SafeLong $item.limit

                    if ($OnlyUsed -and $usage -eq 0) { continue }

                    $quotaName = Get-SafeString $item.name.localizedValue 'Unknown'
                    $quotaId   = Get-SafeString $item.name.value 'Unknown'

                    $allResults.Add([PSCustomObject]@{
                        SubscriptionName = $subName
                        SubscriptionId   = $subId
                        Location         = $loc
                        Provider         = 'Microsoft.Compute'
                        QuotaName        = $quotaName
                        QuotaId          = $quotaId
                        CurrentUsage     = $usage
                        Limit            = $limit
                        Unit             = 'Count'
                        UsagePercent     = if ($limit -gt 0) { [math]::Round(($usage / $limit) * 100, 1) } else { 0 }
                        Source           = 'az vm list-usage'
                        Status           = 'Success'
                    })
                    $count++
                } catch {
                    $allErrors.Add([PSCustomObject]@{
                        SubscriptionName = $subName
                        SubscriptionId   = $subId
                        Location         = $loc
                        Provider         = 'Microsoft.Compute'
                        Source           = 'az vm list-usage'
                        ErrorMessage     = "Item parse error: $($_.Exception.Message)"
                        ExitCode         = 0
                    })
                }
            }
            Write-Log "  [$locIdx/$locTotal] $loc - Compute: $count records" -Level Success
        } else {
            $errMsg = Limit-String $computeResult.Error
            Write-Log "  [$locIdx/$locTotal] $loc - Compute: FAILED ($errMsg)" -Level Warn
            $allErrors.Add([PSCustomObject]@{
                SubscriptionName = $subName
                SubscriptionId   = $subId
                Location         = $loc
                Provider         = 'Microsoft.Compute'
                Source           = 'az vm list-usage'
                ErrorMessage     = $computeResult.Error
                ExitCode         = $computeResult.ExitCode
            })
        }

        # ---- Network quotas (az network list-usages) ----
        $networkResult = Invoke-AzCli -Arguments @(
            'network', 'list-usages',
            '--location', $loc,
            '--subscription', $subId,
            '--output', 'json'
        )

        if ($networkResult.Success) {
            $count = 0
            foreach ($item in @($networkResult.Data)) {
                if ($null -eq $item) { continue }
                try {
                    $usage = ConvertTo-SafeLong $item.currentValue
                    $limit = ConvertTo-SafeLong $item.limit

                    if ($OnlyUsed -and $usage -eq 0) { continue }

                    $quotaName = Get-SafeString $item.name.localizedValue 'Unknown'
                    $quotaId   = Get-SafeString $item.name.value 'Unknown'
                    $unit      = Get-SafeString $item.unit 'Count'

                    $allResults.Add([PSCustomObject]@{
                        SubscriptionName = $subName
                        SubscriptionId   = $subId
                        Location         = $loc
                        Provider         = 'Microsoft.Network'
                        QuotaName        = $quotaName
                        QuotaId          = $quotaId
                        CurrentUsage     = $usage
                        Limit            = $limit
                        Unit             = $unit
                        UsagePercent     = if ($limit -gt 0) { [math]::Round(($usage / $limit) * 100, 1) } else { 0 }
                        Source           = 'az network list-usages'
                        Status           = 'Success'
                    })
                    $count++
                } catch {
                    $allErrors.Add([PSCustomObject]@{
                        SubscriptionName = $subName
                        SubscriptionId   = $subId
                        Location         = $loc
                        Provider         = 'Microsoft.Network'
                        Source           = 'az network list-usages'
                        ErrorMessage     = "Item parse error: $($_.Exception.Message)"
                        ExitCode         = 0
                    })
                }
            }
            Write-Log "  [$locIdx/$locTotal] $loc - Network: $count records" -Level Success
        } else {
            $errMsg = Limit-String $networkResult.Error
            Write-Log "  [$locIdx/$locTotal] $loc - Network: FAILED ($errMsg)" -Level Warn
            $allErrors.Add([PSCustomObject]@{
                SubscriptionName = $subName
                SubscriptionId   = $subId
                Location         = $loc
                Provider         = 'Microsoft.Network'
                Source           = 'az network list-usages'
                ErrorMessage     = $networkResult.Error
                ExitCode         = $networkResult.ExitCode
            })
        }
    }
}

#endregion Main quota collection

#region Export

if ($allResults.Count -gt 0) {
    $allResults | Export-Csv -Path $OutputFile -NoTypeInformation -Encoding utf8
    Write-Log "Exported $($allResults.Count) quota records to: $OutputFile" -Level Success
} else {
    Write-Log 'No quota data was collected.' -Level Warn
}

if ($allErrors.Count -gt 0) {
    $allErrors | Export-Csv -Path $errorFile -NoTypeInformation -Encoding utf8
    Write-Log "Logged $($allErrors.Count) failed queries to: $errorFile" -Level Warn
}

if (-not $SkipRegionInfo) {
    if ($allRegions.Count -gt 0) {
        $allRegions | Export-Csv -Path $regionFile -NoTypeInformation -Encoding utf8
        Write-Log "Exported $($allRegions.Count) region record(s) to: $regionFile" -Level Success
    } else {
        Write-Log 'No region data was collected.' -Level Warn
    }

    if ($allZoneMappings.Count -gt 0) {
        $allZoneMappings | Export-Csv -Path $zoneMappingFile -NoTypeInformation -Encoding utf8
        Write-Log "Exported $($allZoneMappings.Count) zone mapping(s) to: $zoneMappingFile" -Level Success
    }
}

#endregion Export

#region Terminal output

if (-not $Quiet -and $allResults.Count -gt 0) {

    # High-usage warning summary
    if ($HighUsageThreshold -gt 0) {
        $highUsage = $allResults |
            Where-Object { $_.Limit -gt 0 -and $_.UsagePercent -ge $HighUsageThreshold } |
            Sort-Object UsagePercent -Descending
        if ($highUsage.Count -gt 0) {
            $displayCount = [Math]::Min($highUsage.Count, 25)
            Write-Warning "HIGH USAGE: $($highUsage.Count) quota(s) at or above $HighUsageThreshold% usage (showing top $displayCount)"
            $highUsage |
                Select-Object -First $displayCount |
                Format-Table @(
                    @{ Label = 'Subscription'; Expression = { $_.SubscriptionName } }
                    @{ Label = 'Location';     Expression = { $_.Location } }
                    @{ Label = 'Quota';        Expression = { $_.QuotaName } }
                    @{ Label = 'Usage';        Expression = { "$($_.CurrentUsage)/$($_.Limit)" } }
                    @{ Label = 'Pct';          Expression = { "$($_.UsagePercent)%" }; Alignment = 'Right' }
                ) -AutoSize |
                Out-Host
        }
    }

    # Full results table (capped to avoid flooding the terminal)
    $maxDisplay = 200
    $sorted = $allResults | Sort-Object UsagePercent -Descending
    if ($allResults.Count -le $maxDisplay) {
        $sorted |
            Format-Table @(
                @{ Label = 'Subscription'; Expression = { $_.SubscriptionName } }
                @{ Label = 'Location';     Expression = { $_.Location } }
                @{ Label = 'Provider';     Expression = { $_.Provider } }
                @{ Label = 'Quota';        Expression = { $_.QuotaName } }
                @{ Label = 'Usage';        Expression = { $_.CurrentUsage }; Alignment = 'Right' }
                @{ Label = 'Limit';        Expression = { $_.Limit }; Alignment = 'Right' }
                @{ Label = 'Pct';          Expression = { "$($_.UsagePercent)%" }; Alignment = 'Right' }
            ) -AutoSize |
            Out-Host
    } else {
        Write-Log "Showing top $maxDisplay of $($allResults.Count) records (sorted by usage). Full data in CSV." -Level Info
        $sorted |
            Select-Object -First $maxDisplay |
            Format-Table @(
                @{ Label = 'Subscription'; Expression = { $_.SubscriptionName } }
                @{ Label = 'Location';     Expression = { $_.Location } }
                @{ Label = 'Provider';     Expression = { $_.Provider } }
                @{ Label = 'Quota';        Expression = { $_.QuotaName } }
                @{ Label = 'Usage';        Expression = { $_.CurrentUsage }; Alignment = 'Right' }
                @{ Label = 'Limit';        Expression = { $_.Limit }; Alignment = 'Right' }
                @{ Label = 'Pct';          Expression = { "$($_.UsagePercent)%" }; Alignment = 'Right' }
            ) -AutoSize |
            Out-Host
    }
}

#endregion Terminal output

#region Summary and pipeline output

if (-not $Quiet) {
    Write-Information '' -InformationAction Continue
    Write-Log '========== SUMMARY =========='
    Write-Log "Scan mode             : $scanMode"
    Write-Log "Subscriptions scanned : $($subscriptions.Count)"
    Write-Log "Total quota records   : $($allResults.Count)"
    if (-not $SkipRegionInfo) {
        Write-Log "Region records        : $($allRegions.Count)"
        Write-Log "Zone mappings         : $($allZoneMappings.Count)"
    }
    Write-Log "Failed queries        : $($allErrors.Count)"
    Write-Log "Output                : $OutputFile"
    if (-not $SkipRegionInfo -and $allRegions.Count -gt 0) {
        Write-Log "Regions               : $regionFile"
    }
    if (-not $SkipRegionInfo -and $allZoneMappings.Count -gt 0) {
        Write-Log "Zone mappings file    : $zoneMappingFile"
    }
    if ($allErrors.Count -gt 0) {
        Write-Log "Error log             : $errorFile"
    }
    Write-Log 'Done.' -Level Success
}

# Emit raw objects to the pipeline for downstream consumption
$allResults

#endregion Summary and pipeline output
