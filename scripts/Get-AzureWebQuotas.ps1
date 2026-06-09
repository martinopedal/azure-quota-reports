#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Fetches Azure App Service (Microsoft.Web) per-region SKU quotas across subscriptions and locations.

.DESCRIPTION
    Iterates Azure subscriptions and locations and collects App Service SKU quota/usage data
    (e.g. 'Premium v3 vCPUs', 'Isolated v2 vCPUs', 'App Service Plans') via the ARM REST endpoint
    Microsoft.Web/locations/{location}/usages, called through 'az rest'. Exports results to CSV.
    Supports interactive login, service principal, and managed identity authentication.
    Runs on Windows, macOS, and Linux with PowerShell 7+.

.PARAMETER Locations
    Azure regions to query. Defaults to 'norwayeast'.
    Pass multiple: -Locations norwayeast,westeurope,swedencentral

.PARAMETER AllLocations
    Discover and query all available locations per subscription (exhaustive but slow).

.PARAMETER SubscriptionIds
    Limit scan to specific subscription IDs. Defaults to all enabled subscriptions.

.PARAMETER Sku
    Optional SKU filter. Case-insensitive substring match against each quota's display name
    (and resource name as a fallback). Multiple values are OR'd. Omit to return all SKUs.
    Example: -Sku 'Premium v3','Isolated'

.PARAMETER OutputFile
    CSV output path. Defaults to 'AppServiceQuotas_TIMESTAMP.csv' in current directory.

.PARAMETER OnlyUsed
    Only include quotas where current usage is greater than zero.

.PARAMETER Quiet
    Suppress the per-subscription progress log messages. CSV export still occurs.
    Warnings and errors are not suppressed.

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
    Client secret (required for ServicePrincipal). Passed via environment variable.

.EXAMPLE
    .\Get-AppServiceQuotas.ps1

.EXAMPLE
    .\Get-AppServiceQuotas.ps1 -Locations norwayeast,westeurope -Sku 'Premium v3','Isolated' -OnlyUsed

.NOTES
    Output is written to CSV only. Subscriptions where the Microsoft.Web provider is
    not registered (or the fetch otherwise fails) are recorded as rows in the same CSV
    with the data columns set to 'Provider is not set'.
#>

[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$Locations = @('norwayeast'),

    [switch]$AllLocations,

    [string[]]$SubscriptionIds,

    [string[]]$Sku,

    [string]$OutputFile,

    [switch]$OnlyUsed,

    [switch]$Quiet,

    [ValidateSet('CurrentSession', 'Interactive', 'ServicePrincipal', 'ManagedIdentity')]
    [string]$AuthMode = 'CurrentSession',

    [string]$TenantId,
    [string]$ClientId,
    [string]$ClientSecret
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:WebUsagesApiVersion = '2025-05-01'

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
    param([Parameter(Mandatory)][string[]]$Arguments)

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

function Limit-String {
    param([string]$Value, [int]$MaxLength = 200)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'No details available' }
    if ($Value.Length -le $MaxLength) { return $Value }
    return $Value.Substring(0, $MaxLength)
}

#endregion Helpers

#region Pure functions

function Get-UsagePercent {
    param([long]$Current, [long]$Limit)
    if ($Limit -le 0) { return 0 }
    return [math]::Round(($Current / $Limit) * 100, 1)
}

function Test-SkuMatch {
    param(
        [string]$QuotaName,
        [string]$QuotaId,
        [string[]]$Filter
    )
    if (-not $Filter -or $Filter.Count -eq 0) { return $true }
    foreach ($f in $Filter) {
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        if ($QuotaName -and $QuotaName.IndexOf($f, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
        if ($QuotaId   -and $QuotaId.IndexOf($f,   [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

function Get-CsmUsageItems {
    param([object]$Data)
    if ($null -eq $Data) { return @() }
    if ($Data.PSObject.Properties.Name -contains 'value') {
        if ($null -eq $Data.value) { return @() }
        return @($Data.value)
    }
    return @($Data)
}

#endregion Pure functions

function Invoke-Main {
    #region Prerequisites
    $runningOnWindows = $IsWindows -or ($env:OS -eq 'Windows_NT')
    $runningOnMacOS   = $IsMacOS
    $runningOnLinux   = $IsLinux

    if (-not (Get-Command 'az' -ErrorAction SilentlyContinue)) {
        Write-Error 'Azure CLI (az) is not installed or not found on PATH.'
        Write-Host ''
        Write-Host 'Install Azure CLI for your platform:' -ForegroundColor Yellow
        if ($runningOnWindows) {
            Write-Host '  winget install Microsoft.AzureCLI' -ForegroundColor Cyan
            Write-Host '  or download from https://aka.ms/installazurecli' -ForegroundColor Cyan
        } elseif ($runningOnMacOS) {
            Write-Host '  brew install azure-cli' -ForegroundColor Cyan
        } elseif ($runningOnLinux) {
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
    $resolvedOutputFile = $OutputFile
    if (-not $resolvedOutputFile) {
        $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
        $resolvedOutputFile = Join-Path (Get-Location) "AppServiceQuotas_$ts.csv"
    }

    $outputDir = [System.IO.Path]::GetDirectoryName($resolvedOutputFile)
    if ($outputDir -and -not (Test-Path $outputDir)) {
        Write-Log "Output directory does not exist: $outputDir" -Level Error
        exit 1
    }

    $scanMode = if ($AllLocations) { 'Exhaustive (all locations)' } else { "Targeted ($($Locations -join ', '))" }
    if ($Sku -and $Sku.Count -gt 0) { $scanMode += " | SKU filter: $($Sku -join ', ')" }
    Write-Log "Scan mode: $scanMode"
    Write-Log "Output file: $resolvedOutputFile"
    #endregion Output file setup

    #region Main quota collection
    $allResults = [System.Collections.Generic.List[PSCustomObject]]::new()
    $totalSubs  = $subscriptions.Count
    $subIdx     = 0
    $sourceTag  = 'az rest Microsoft.Web/locations/usages'
    $marker     = 'Provider is not set'

    foreach ($sub in $subscriptions) {
        $subIdx++
        $subName = Get-SafeString $sub.name 'Unknown'
        $subId   = Get-SafeString $sub.id   'Unknown'
        Write-Log "[$subIdx/$totalSubs] $subName ($subId)"

        if ($AllLocations) {
            $locResult = Invoke-AzCli -Arguments @(
                'account', 'list-locations',
                '--subscription', $subId,
                '--query', '[].name',
                '--output', 'json'
            )
            if ($locResult.Success -and $null -ne $locResult.Data) {
                $queryLocations = @($locResult.Data | Where-Object { $null -ne $_ })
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

            $records = [System.Collections.Generic.List[object]]::new()
            $url     = "https://management.azure.com/subscriptions/$subId/providers/Microsoft.Web/locations/$loc/usages?api-version=$($script:WebUsagesApiVersion)"
            $pageOk  = $true
            $pageErr = $null
            $pageCode = 0

            do {
                $resp = Invoke-AzCli -Arguments @('rest', '--method', 'get', '--url', $url, '--subscription', $subId)
                if (-not $resp.Success) {
                    $pageOk = $false; $pageErr = $resp.Error; $pageCode = $resp.ExitCode
                    break
                }
                foreach ($item in (Get-CsmUsageItems $resp.Data)) {
                    if ($null -ne $item) { $records.Add($item) }
                }
                $url = $null
                if ($null -ne $resp.Data -and ($resp.Data.PSObject.Properties.Name -contains 'nextLink')) {
                    $next = Get-SafeString $resp.Data.nextLink ''
                    if (-not [string]::IsNullOrWhiteSpace($next)) { $url = $next }
                }
            } while ($url)

            if (-not $pageOk) {
                $errMsg = Limit-String $pageErr
                Write-Log "  [$locIdx/$locTotal] $loc - Web: FAILED ($errMsg)" -Level Warn
                $allResults.Add([PSCustomObject]@{
                    SubscriptionName = $subName
                    SubscriptionId   = $subId
                    Location         = $loc
                    Provider         = 'Microsoft.Web'
                    QuotaName        = $marker
                    QuotaId          = $marker
                    CurrentUsage     = $marker
                    Limit            = $marker
                    Unit             = $marker
                    UsagePercent     = $marker
                    Source           = $sourceTag
                    Status           = $marker
                })
                continue
            }

            $count = 0
            foreach ($item in $records) {
                if ($null -eq $item) { continue }
                try {
                    $usage = ConvertTo-SafeLong $item.currentValue
                    $limit = ConvertTo-SafeLong $item.limit

                    if ($OnlyUsed -and $usage -eq 0) { continue }

                    $quotaName = Get-SafeString $item.name.localizedValue 'Unknown'
                    $quotaId   = Get-SafeString $item.name.value 'Unknown'

                    if (-not (Test-SkuMatch -QuotaName $quotaName -QuotaId $quotaId -Filter $Sku)) { continue }

                    $unit = Get-SafeString $item.unit 'Count'

                    $allResults.Add([PSCustomObject]@{
                        SubscriptionName = $subName
                        SubscriptionId   = $subId
                        Location         = $loc
                        Provider         = 'Microsoft.Web'
                        QuotaName        = $quotaName
                        QuotaId          = $quotaId
                        CurrentUsage     = $usage
                        Limit            = $limit
                        Unit             = $unit
                        UsagePercent     = (Get-UsagePercent -Current $usage -Limit $limit)
                        Source           = $sourceTag
                        Status           = 'Success'
                    })
                    $count++
                } catch {
                    continue
                }
            }
            Write-Log "  [$locIdx/$locTotal] $loc - Web: $count records" -Level Success
        }
    }
    #endregion Main quota collection

    #region Export
    if ($allResults.Count -gt 0) {
        $allResults | Export-Csv -Path $resolvedOutputFile -NoTypeInformation -Encoding utf8
        Write-Log "Exported $($allResults.Count) quota records to: $resolvedOutputFile" -Level Success
    } else {
        Write-Log 'No quota data was collected.' -Level Warn
    }
    #endregion Export

    Write-Log "Done. Scanned $($subscriptions.Count) subscription(s), $($allResults.Count) row(s) written." -Level Success
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-Main
}