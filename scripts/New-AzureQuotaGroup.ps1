#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Creates and manages Azure quota groups (Microsoft.Quota/groupQuotas) that pool
    IaaS compute quota across subscriptions under a management group.

.DESCRIPTION
    Quota groups are a management-group-scoped ARM resource that pool VM family
    vCPU quota across enrolled subscriptions, so headroom can be rebalanced
    between subscriptions with a PATCH instead of a support ticket. Only the
    group total requires a Microsoft capacity-review increase request.

    This is the "set it up" companion to Get-AzureQuotas.ps1 (which only reads).
    It drives the control plane through 'az rest' against api-version 2025-09-01,
    so it runs anywhere the Azure CLI runs, including Azure Cloud Shell.

    Scope and limits:
      - IaaS compute only (VM family vCPUs). Network and storage are not in scope.
      - A subscription can belong to one quota group at a time.
      - On enrollment the group pool starts at 0; existing subscription limits are
        unchanged. Allocation transfers quota from the group pool to a subscription.
      - The PATCH 'limit' is the NEW per-subscription cap for the family in the
        region (an absolute value, not a delta). The sum of allocations cannot
        exceed the group total.

    Required RBAC (see the Azure quota groups documentation):
      - GroupQuota Request Operator on the management group
      - Quota Request Operator on each subscription
      - Reader on each subscription (for portal visibility)

.PARAMETER Action
    Operation to perform:
      Setup    - Register providers, create the group, enroll subscriptions, and
                 allocate (when -VMFamily and -Limit are supplied). End to end.
      Create   - Create the quota group only.
      Enroll   - Enroll the given subscriptions into an existing group.
      Allocate - Set a per-subscription allocation for a VM family in a region.
      Show     - Read the group limits for a region.

.PARAMETER ManagementGroupId
    Management group ID that owns the quota group.

.PARAMETER GroupName
    Quota group resource name (the ARM resource name, no spaces).

.PARAMETER DisplayName
    Friendly display name for the group. Defaults to GroupName when creating.

.PARAMETER SubscriptionIds
    Subscription IDs to enroll (Enroll/Setup) or the single subscription that
    receives an allocation (Allocate/Setup uses the first entry).

.PARAMETER Location
    Azure region for allocation or for reading limits, e.g. norwayeast.

.PARAMETER VMFamily
    VM family resource name for allocation, e.g. standardDDv4Family.
    Discover valid names with:
      az vm list-usage --location <region> --query "[].name.value" -o tsv

.PARAMETER Limit
    New per-subscription vCPU cap for the family in the region (absolute value).

.PARAMETER RegisterProviders
    Register the Microsoft.Quota and Microsoft.Compute providers before acting.
    Implied by -Action Setup.

.PARAMETER ApiVersion
    Microsoft.Quota API version. Defaults to 2025-09-01.

.PARAMETER WhatIf
    Show the requests that would be sent without changing anything.

.EXAMPLE
    ./New-AzureQuotaGroup.ps1 -Action Setup -ManagementGroupId mg-platform `
        -GroupName gq-prod -DisplayName 'Production pool' `
        -SubscriptionIds sub-a,sub-b,sub-c

    # Registers providers, creates the group, and enrolls three subscriptions.

.EXAMPLE
    ./New-AzureQuotaGroup.ps1 -Action Allocate -ManagementGroupId mg-platform `
        -GroupName gq-prod -SubscriptionIds sub-a `
        -Location norwayeast -VMFamily standardDDv4Family -Limit 40

    # Transfers quota from the group pool so sub-a is capped at 40 vCPUs for the
    # Standard DDv4 family in norwayeast.

.EXAMPLE
    ./New-AzureQuotaGroup.ps1 -Action Show -ManagementGroupId mg-platform `
        -GroupName gq-prod -Location norwayeast

    # Reads the current group limits for norwayeast.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [ValidateSet('Setup', 'Create', 'Enroll', 'Allocate', 'Show')]
    [string]$Action = 'Setup',

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ManagementGroupId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GroupName,

    [string]$DisplayName,

    [string[]]$SubscriptionIds,

    [string]$Location,

    [string]$VMFamily,

    [Nullable[long]]$Limit,

    [switch]$RegisterProviders,

    [ValidateNotNullOrEmpty()]
    [string]$ApiVersion = '2025-09-01'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Prerequisites

# Detect platform without assigning to the read-only automatic variables
# $IsWindows/$IsMacOS/$IsLinux, which are constant in PowerShell 7 (Cloud Shell).
if (Test-Path variable:IsWindows) {
    $onWindows = $IsWindows
} else {
    $onWindows = $true
}

if (-not (Get-Command 'az' -ErrorAction SilentlyContinue)) {
    Write-Error 'Azure CLI (az) is not installed or not found on PATH.'
    if ($onWindows) {
        Write-Host '  winget install Microsoft.AzureCLI' -ForegroundColor Cyan
    } else {
        Write-Host '  See https://aka.ms/installazurecli' -ForegroundColor Cyan
    }
    exit 1
}

#endregion Prerequisites

#region Helpers

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Info', 'Warn', 'Error', 'Success')]
        [string]$Level = 'Info'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $formatted = "[$ts] $($Level.ToUpper().PadRight(7)) $Message"
    switch ($Level) {
        'Info'    { Write-Information $formatted -InformationAction Continue }
        'Warn'    { Write-Warning $formatted }
        'Error'   { Write-Error $formatted -ErrorAction Continue }
        'Success' { Write-Information $formatted -InformationAction Continue }
    }
}

function Invoke-AzRest {
    <#
    .SYNOPSIS
        Wraps 'az rest' with exit-code and stderr handling.
        Returns @{ Success; Data; Error; ExitCode }.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('get', 'put', 'patch', 'post', 'delete')][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        [string]$Body
    )

    $arguments = @('rest', '--method', $Method, '--url', $Url)
    if ($PSBoundParameters.ContainsKey('Body') -and $Body) {
        $arguments += @('--body', $Body)
        $arguments += @('--headers', 'Content-Type=application/json')
    }
    $arguments += '--only-show-errors'

    $previousNativePref = $null
    if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
        $previousNativePref = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }

    $stdOut = $null
    $stdErr = ''
    try {
        $stdOut = & az @arguments 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) {
                $stdErr += $_.ToString() + "`n"
            } else {
                $_
            }
        }
    } catch {
        return @{ Success = $false; Data = $null; Error = $_.Exception.Message; ExitCode = -1 }
    } finally {
        if ($null -ne $previousNativePref) {
            $PSNativeCommandUseErrorActionPreference = $previousNativePref
        }
    }

    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }

    if ($code -ne 0) {
        $errMsg = if ($stdErr) { $stdErr.Trim() } else { ($stdOut | Out-String).Trim() }
        return @{ Success = $false; Data = $null; Error = $errMsg; ExitCode = $code }
    }

    $raw = ($stdOut -join "`n").Trim()
    if (-not $raw) { return @{ Success = $true; Data = $null; Error = $null; ExitCode = 0 } }
    try {
        return @{ Success = $true; Data = ($raw | ConvertFrom-Json); Error = $null; ExitCode = 0 }
    } catch {
        # Non-JSON success body (rare); return the raw text.
        return @{ Success = $true; Data = $raw; Error = $null; ExitCode = 0 }
    }
}

$script:MgmtRoot = 'https://management.azure.com/providers/Microsoft.Management/managementGroups'

function Get-GroupUrl {
    param([string]$Mg, [string]$Group, [string]$Api)
    "$script:MgmtRoot/$Mg/providers/Microsoft.Quota/groupQuotas/$Group`?api-version=$Api"
}

function Get-EnrollUrl {
    param([string]$Mg, [string]$Group, [string]$Sub, [string]$Api)
    "$script:MgmtRoot/$Mg/providers/Microsoft.Quota/groupQuotas/$Group/subscriptions/$Sub`?api-version=$Api"
}

function Get-AllocateUrl {
    param([string]$Mg, [string]$Group, [string]$Sub, [string]$Loc, [string]$Api)
    "$script:MgmtRoot/$Mg/subscriptions/$Sub/providers/Microsoft.Quota/groupQuotas/$Group/resourceProviders/Microsoft.Compute/quotaAllocations/$Loc`?api-version=$Api"
}

function Get-LimitsUrl {
    param([string]$Mg, [string]$Group, [string]$Loc, [string]$Api)
    "$script:MgmtRoot/$Mg/providers/Microsoft.Quota/groupQuotas/$Group/groupQuotaLimits/$Loc`?api-version=$Api"
}

function Register-QuotaProviders {
    foreach ($ns in @('Microsoft.Quota', 'Microsoft.Compute')) {
        if ($PSCmdlet.ShouldProcess($ns, 'az provider register')) {
            Write-Log "Registering provider $ns ..."
            & az provider register --namespace $ns --only-show-errors | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Write-Log "Provider registration returned a non-zero exit code for $ns (it may already be registered)." -Level Warn
            }
        }
    }
}

function New-QuotaGroup {
    $url = Get-GroupUrl -Mg $ManagementGroupId -Group $GroupName -Api $ApiVersion
    $dn = if ($DisplayName) { $DisplayName } else { $GroupName }
    $body = @{ properties = @{ displayName = $dn } } | ConvertTo-Json -Compress -Depth 5
    if (-not $PSCmdlet.ShouldProcess("group '$GroupName' in mg '$ManagementGroupId'", 'Create quota group (PUT)')) { return }
    Write-Log "Creating quota group '$GroupName' (displayName '$dn') ..."
    $r = Invoke-AzRest -Method put -Url $url -Body $body
    if ($r.Success) {
        Write-Log "Quota group created or updated." -Level Success
    } else {
        Write-Log "Create failed: $($r.Error)" -Level Error
        throw "Quota group creation failed."
    }
}

function Add-QuotaGroupSubscription {
    param([Parameter(Mandatory)][string]$Sub)
    $url = Get-EnrollUrl -Mg $ManagementGroupId -Group $GroupName -Sub $Sub -Api $ApiVersion
    if (-not $PSCmdlet.ShouldProcess("subscription '$Sub'", "Enroll into group '$GroupName' (PUT)")) { return }
    Write-Log "Enrolling subscription $Sub ..."
    $r = Invoke-AzRest -Method put -Url $url
    if ($r.Success) {
        Write-Log "Enrolled $Sub." -Level Success
    } else {
        Write-Log "Enroll failed for $Sub`: $($r.Error)" -Level Error
    }
}

function Set-QuotaAllocation {
    param([Parameter(Mandatory)][string]$Sub)
    if ([string]::IsNullOrWhiteSpace($Location)) { throw "-Location is required for allocation." }
    if ([string]::IsNullOrWhiteSpace($VMFamily)) { throw "-VMFamily is required for allocation." }
    if ($null -eq $Limit)                        { throw "-Limit is required for allocation." }

    $url = Get-AllocateUrl -Mg $ManagementGroupId -Group $GroupName -Sub $Sub -Loc $Location -Api $ApiVersion
    $body = @{
        properties = @{
            value = @(
                @{ properties = @{ limit = [long]$Limit; resourceName = $VMFamily } }
            )
        }
    } | ConvertTo-Json -Compress -Depth 6

    if (-not $PSCmdlet.ShouldProcess("$Sub / $VMFamily @ $Location", "Allocate limit=$Limit (PATCH)")) { return }
    Write-Log "Allocating $VMFamily=$Limit to $Sub in $Location ..."
    $r = Invoke-AzRest -Method patch -Url $url -Body $body
    if ($r.Success) {
        Write-Log "Allocation set: $Sub $VMFamily -> $Limit vCPUs in $Location." -Level Success
    } else {
        Write-Log "Allocation failed: $($r.Error)" -Level Error
        throw "Allocation failed."
    }
}

function Show-QuotaGroupLimits {
    if ([string]::IsNullOrWhiteSpace($Location)) { throw "-Location is required for Show." }
    $url = Get-LimitsUrl -Mg $ManagementGroupId -Group $GroupName -Loc $Location -Api $ApiVersion
    Write-Log "Reading group limits for '$GroupName' in $Location ..."
    $r = Invoke-AzRest -Method get -Url $url
    if ($r.Success) {
        $r.Data | ConvertTo-Json -Depth 10
    } else {
        Write-Log "Read failed: $($r.Error)" -Level Error
        throw "Reading group limits failed."
    }
}

#endregion Helpers

#region Session check

$acct = Invoke-AzRest -Method get -Url 'https://management.azure.com/subscriptions?api-version=2022-12-01'
if (-not $acct.Success) {
    Write-Log "No active Azure CLI session. Run 'az login' first (Cloud Shell is already signed in)." -Level Error
    exit 1
}

#endregion Session check

#region Dispatch

Write-Log "Action: $Action  |  ManagementGroup: $ManagementGroupId  |  Group: $GroupName"

switch ($Action) {
    'Setup' {
        Register-QuotaProviders
        New-QuotaGroup
        foreach ($sub in @($SubscriptionIds)) {
            if ([string]::IsNullOrWhiteSpace($sub)) { continue }
            Add-QuotaGroupSubscription -Sub $sub
        }
        if ($Location -and $VMFamily -and $null -ne $Limit) {
            $first = @($SubscriptionIds) | Where-Object { $_ } | Select-Object -First 1
            if ($first) { Set-QuotaAllocation -Sub $first }
        } else {
            Write-Log "Group and enrollment complete. Supply -Location, -VMFamily, and -Limit to also allocate." -Level Info
        }
    }
    'Create' {
        if ($RegisterProviders) { Register-QuotaProviders }
        New-QuotaGroup
    }
    'Enroll' {
        if (-not $SubscriptionIds -or @($SubscriptionIds).Count -eq 0) { throw "-SubscriptionIds is required for Enroll." }
        foreach ($sub in @($SubscriptionIds)) {
            if ([string]::IsNullOrWhiteSpace($sub)) { continue }
            Add-QuotaGroupSubscription -Sub $sub
        }
    }
    'Allocate' {
        $first = @($SubscriptionIds) | Where-Object { $_ } | Select-Object -First 1
        if (-not $first) { throw "-SubscriptionIds is required for Allocate." }
        Set-QuotaAllocation -Sub $first
    }
    'Show' {
        Show-QuotaGroupLimits
    }
}

Write-Log 'Done.' -Level Success

#endregion Dispatch
