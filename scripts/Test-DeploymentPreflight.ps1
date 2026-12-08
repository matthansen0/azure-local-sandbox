#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
Checks the Azure-side prerequisites that would otherwise only fail hours into a deployment.

.DESCRIPTION
Checks managed-identity access for Arc registration and checks for a soft-deleted key vault before
building the nested environment.
#>

[CmdletBinding()]
param(
    [string]$DeploymentContextPath = 'C:\AzureLocalSandbox\State\deployment-context.json',

    [string]$ConfigurationPath = (Join-Path $PSScriptRoot '..\config\lab.psd1'),

    [string]$DependenciesPath = (Join-Path $PSScriptRoot '..\config\dependencies.psd1'),

    [string]$ReportPath = 'C:\AzureLocalSandbox\State\preflight.json',

    [switch]$SkipArcPlatformUpdateCheck,

    [string]$ArcIsoFileName,

    # Purging is irreversible, so a blocking vault is reported rather than removed unless this is set.
    [switch]$PurgeSoftDeletedKeyVault
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$results = [System.Collections.Generic.List[object]]::new()

function Write-Step {
    param(
        [Parameter(Mandatory)]
        [string]$Message
    )

    Write-Information "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] $Message" -InformationAction Continue
}

function Add-PreflightCheck {
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [bool]$Passed,

        [Parameter(Mandatory)]
        [string]$Detail
    )

    $results.Add([pscustomobject]@{
        Name   = $Name
        Passed = $Passed
        Detail = $Detail
    })
}

function Add-ArcPlatformUpdateCheck {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Location
    )

    $scope = "/subscriptions/$SubscriptionId"
    $action = 'Microsoft.AzureStackHCI/locations/platformUpdates/read'
    # Probe the same authorization path as Arc bootstrap before the media and its version are known.
    $response = Invoke-AzRestMethod -Method GET -Path "$scope/providers/Microsoft.AzureStackHCI/locations/$Location/platformUpdates/0.0.0.0?api-version=2025-12-01-preview&solution-type=HCI&platform-version=0.0.0.0"
    if ($response.StatusCode -eq 403 -and $response.Content -match [regex]::Escape($action)) {
        Add-PreflightCheck -Name 'Azure Local platform update access' -Passed $false `
            -Detail "Grant the host VM managed identity '$action' at '$scope'. A sandbox resource-group role cannot authorize this lookup."
    }
    elseif ($response.StatusCode -eq 200) {
        Add-PreflightCheck -Name 'Azure Local platform update access' -Passed $true -Detail $scope
    }
    else {
        Write-Warning "The Azure Local platform update access probe returned HTTP $($response.StatusCode). This does not verify the host identity's access to the actual update."
    }
}

function Add-HostAutoShutdownCheck {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName
    )

    $hostInfo = Invoke-RestMethod -UseBasicParsing -Headers @{ Metadata = 'true' } -TimeoutSec 10 `
        -Uri 'http://169.254.169.254/metadata/instance/compute?api-version=2021-02-01'
    if ($hostInfo.subscriptionId -ne $SubscriptionId -or $hostInfo.resourceGroupName -ne $ResourceGroupName) {
        Add-PreflightCheck -Name 'Azure VM auto-shutdown' -Passed $false -Detail 'VM metadata differs from the lab deployment context.'
        return
    }

    $scheduleName = [uri]::EscapeDataString("shutdown-computevm-$($hostInfo.name)")
    $path = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.DevTestLab/schedules/${scheduleName}?api-version=2018-09-15"
    $response = Invoke-AzRestMethod -Method GET -Path $path -ErrorAction Stop
    if ($response.StatusCode -eq 404) {
        Add-PreflightCheck -Name 'Azure VM auto-shutdown' -Passed $true -Detail 'No standard schedule found. External automation is not checked.'
    }
    elseif ($response.StatusCode -eq 200) {
        $schedule = ($response.Content | ConvertFrom-Json).properties
        Add-PreflightCheck -Name 'Azure VM auto-shutdown' -Passed ($schedule.status -eq 'Disabled') `
            -Detail $(if ($schedule.status -eq 'Disabled') { 'The standard schedule is disabled. External automation is not checked.' } else { "Schedule '$scheduleName' is $($schedule.status). Disable it for the deployment window before continuing." })
    }
    else {
        Write-Warning "Cannot check Azure VM auto-shutdown (HTTP $($response.StatusCode)). Confirm the host is exempt from scheduled shutdowns before deploying."
    }
}

function Resolve-ArcSolutionVersion {
    param(
        [Parameter(Mandatory)][string]$IsoFileName,
        [Parameter(Mandatory)][hashtable]$CatalogBaselines,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Location
    )

    if ($IsoFileName -notmatch '\AAzureLocal24H2\.\d+\.\d+\.LCM\.(?<Platform>(?:\d+\.){3}\d+)\.x64\.[a-z]{2}-[a-z]{2}\.iso\z') {
        throw "Cannot identify the platform version from '$IsoFileName'. Keep the original Microsoft ISO filename or pass -TargetSolutionVersion with an approved version."
    }

    $platformVersion = [version]$Matches.Platform
    $release = $platformVersion.ToString(2)
    if (-not $CatalogBaselines.ContainsKey($release)) {
        throw "No verified update catalog baseline is configured for Azure Local release '$release'. Pass -TargetSolutionVersion with an approved version."
    }
    $baseline = $CatalogBaselines[$release]
    $path = "/subscriptions/$SubscriptionId/providers/Microsoft.AzureStackHCI/locations/$Location/platformUpdates/${baseline}?api-version=2025-12-01-preview&solution-type=HCI&platform-version=$platformVersion"
    $response = Invoke-AzRestMethod -Method GET -Path $path
    if ($response.StatusCode -ne 200) {
        throw "Azure Local update catalog for '$platformVersion' in '$Location' returned HTTP $($response.StatusCode): $($response.Content)"
    }

    $catalog = $response.Content | ConvertFrom-Json
    $eligibleVersions = foreach ($update in $catalog.properties.platformUpdateDetails) {
        $candidate = [version]$update.validatedSolutionRecipeVersion
        $candidatePlatform = [version]$update.platformVersion
        if ($candidate.ToString(2) -eq $release -and $candidatePlatform.ToString(2) -eq $release -and
            $candidatePlatform -ge $platformVersion) {
            $candidate
        }
    }
    $selectedVersion = $eligibleVersions | Sort-Object -Descending | Select-Object -First 1
    if (-not $selectedVersion) {
        throw "Azure listed no eligible Azure Local '$release' updates for platform '$platformVersion' in '$Location'. Use supported media or pass an approved -TargetSolutionVersion."
    }
    return $selectedVersion.ToString()
}

function Install-NuGetProvider {
    # PowerShellGet raises an interactive bootstrap prompt when the provider binary is older than the
    # version it requires, which deadlocks an unattended run.
    # .NET 4.x defaults to SSL3/TLS1.0 here, and the provider CDN and PSGallery only accept TLS 1.2.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $installedProvider = @(
        Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue |
            Where-Object { $_.Version -ge [version]'2.8.5.208' }
    )
    if ($installedProvider.Count -eq 0) {
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.208 -Force -ForceBootstrap | Out-Null
        $installedProvider = @(
            Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue |
                Where-Object { $_.Version -ge [version]'2.8.5.208' }
        )
        if ($installedProvider.Count -eq 0) {
            throw 'The NuGet package provider could not be installed, so Install-Module would stop for an interactive prompt.'
        }
    }
}

function Install-RequiredAzModule {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Version
    )

    if (Get-Module -ListAvailable -Name $Name | Where-Object Version -eq ([version]$Version)) {
        return
    }

    Write-Step "Installing PowerShell module $Name $Version from PSGallery..."
    Install-NuGetProvider
    $originalPolicy = (Get-PSRepository -Name PSGallery).InstallationPolicy
    try {
        if ($originalPolicy -ne 'Trusted') {
            Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
        }
        Install-Module `
            -Name $Name `
            -RequiredVersion $Version `
            -Repository PSGallery `
            -Scope CurrentUser `
            -Force
    }
    finally {
        if ($originalPolicy -ne 'Trusted') {
            Set-PSRepository -Name PSGallery -InstallationPolicy $originalPolicy
        }
    }
}

function Get-StableSuffix {
    # Mirrors Get-StableSuffix in Deploy-AzureLocal.ps1; CloudContract.Tests.ps1 asserts they agree.
    param([Parameter(Mandatory)][string]$InputValue)

    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($InputValue))
    }
    finally {
        $sha256.Dispose()
    }

    return (($hash[0..4] | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-PreflightKeyVaultName {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName
    )

    return "azlsb-$(Get-StableSuffix -InputValue "$SubscriptionId/$ResourceGroupName")-kv"
}

$dependencies = Import-PowerShellDataFile -LiteralPath (Resolve-Path -LiteralPath $DependenciesPath)
if ($dependencies.SchemaVersion -ne 1) {
    throw "Unsupported dependency schema '$($dependencies.SchemaVersion)'."
}

$contextPresent = Test-Path -LiteralPath $DeploymentContextPath
Add-PreflightCheck `
    -Name 'Deployment context' `
    -Passed $contextPresent `
    -Detail $(if ($contextPresent) { $DeploymentContextPath } else { "Missing: $DeploymentContextPath" })

if (-not $contextPresent) {
    $results | Format-Table -AutoSize
    throw 'The deployment context is required before any Azure preflight check can run.'
}

$context = Get-Content -LiteralPath $DeploymentContextPath -Raw | ConvertFrom-Json
$requiredContextFields = @('subscriptionId', 'tenantId', 'resourceGroupName', 'azureLocation')
$missingContextFields = @(
    $requiredContextFields |
        Where-Object { -not ($context.PSObject.Properties.Name -contains $_) -or -not $context.$_ }
)
Add-PreflightCheck `
    -Name 'Deployment context fields' `
    -Passed ($missingContextFields.Count -eq 0) `
    -Detail $(if ($missingContextFields.Count) { "Missing: $($missingContextFields -join ', ')" } else { $requiredContextFields -join ', ' })

$supportedRegions = @($dependencies.AzureLocal.SupportedRegions)
$regionSupported = $context.azureLocation -in $supportedRegions
Add-PreflightCheck `
    -Name 'Azure Local region' `
    -Passed $regionSupported `
    -Detail $(if ($regionSupported) { $context.azureLocation } else { "'$($context.azureLocation)' is not one of: $($supportedRegions -join ', ')" })

$configuration = Import-PowerShellDataFile -LiteralPath (Resolve-Path -LiteralPath $ConfigurationPath)
$nodeCount = @($configuration.VMs | Where-Object Role -eq 'AzureLocalNode').Count
Add-PreflightCheck `
    -Name 'Lab topology' `
    -Passed ($nodeCount -eq 2) `
    -Detail "$nodeCount Azure Local node(s) defined (2 required)"

if ($missingContextFields.Count -gt 0) {
    $results | Format-Table -AutoSize
    throw 'The deployment context is incomplete, so the Azure checks cannot run.'
}

Install-RequiredAzModule `
    -Name $dependencies.PowerShellModules.AzAccounts.Name `
    -Version $dependencies.PowerShellModules.AzAccounts.Version
Import-Module `
    -Name $dependencies.PowerShellModules.AzAccounts.Name `
    -RequiredVersion $dependencies.PowerShellModules.AzAccounts.Version `
    -Force

Write-Step 'Signing in to Azure with the host managed identity...'
$resolvedArcVersion = $null
$signedIn = $false
$azureContext = $null
try {
    $null = Connect-AzAccount `
        -Identity `
        -Tenant $context.tenantId `
        -Subscription $context.subscriptionId
    $azureContext = Get-AzContext
    $signedIn = $null -ne $azureContext
}
catch {
    Add-PreflightCheck `
        -Name 'Managed identity sign-in' `
        -Passed $false `
        -Detail "$($_.Exception.Message)"
}

if ($signedIn) {
    Add-PreflightCheck `
        -Name 'Managed identity sign-in' `
        -Passed $true `
        -Detail "$($azureContext.Account.Id)"

    $subscriptionMatches = $azureContext.Subscription.Id -eq $context.subscriptionId
    Add-PreflightCheck `
        -Name 'Subscription context' `
        -Passed $subscriptionMatches `
        -Detail $(if ($subscriptionMatches) { $context.subscriptionId } else { "Signed in to '$($azureContext.Subscription.Id)', expected '$($context.subscriptionId)'" })

    $resourceGroupResponse = Invoke-AzRestMethod `
        -Method GET `
        -Path "/subscriptions/$($context.subscriptionId)/resourcegroups/$($context.resourceGroupName)?api-version=2021-04-01" `
        -ErrorAction SilentlyContinue
    $resourceGroupReadable = $resourceGroupResponse -and $resourceGroupResponse.StatusCode -eq 200
    Add-PreflightCheck `
        -Name 'Sandbox resource group' `
        -Passed ([bool]$resourceGroupReadable) `
        -Detail $(if ($resourceGroupReadable) { $context.resourceGroupName } else { "Cannot read '$($context.resourceGroupName)'; the managed identity may lack a role assignment" })

    if ($subscriptionMatches -and $resourceGroupReadable) {
        try {
            Add-HostAutoShutdownCheck -SubscriptionId $context.subscriptionId -ResourceGroupName $context.resourceGroupName
        }
        catch {
            Add-PreflightCheck -Name 'Azure VM auto-shutdown' -Passed $false -Detail $_.Exception.Message
        }
    }

    if ($subscriptionMatches -and $regionSupported -and -not $SkipArcPlatformUpdateCheck) {
        if ($ArcIsoFileName) {
            try {
                $resolvedArcVersion = Resolve-ArcSolutionVersion `
                    -IsoFileName $ArcIsoFileName `
                    -CatalogBaselines $dependencies.AzureLocal.PlatformUpdateCatalogBaselines `
                    -SubscriptionId $context.subscriptionId `
                    -Location $context.azureLocation
                Add-PreflightCheck -Name 'Azure Local target solution version' -Passed $true -Detail $resolvedArcVersion
            }
            catch {
                Add-PreflightCheck -Name 'Azure Local target solution version' -Passed $false -Detail $_.Exception.Message
            }
        }
        else {
            Add-ArcPlatformUpdateCheck -SubscriptionId $context.subscriptionId -Location $context.azureLocation
        }
    }

    # The vault name is derived from subscription and resource group, so a rebuilt group hits its own
    # soft-deleted vault. Deploy-AzureLocal.ps1 only discovers this after Arc registration completes.
    $keyVaultName = Get-PreflightKeyVaultName `
        -SubscriptionId $context.subscriptionId `
        -ResourceGroupName $context.resourceGroupName
    $deletedVaultResponse = Invoke-AzRestMethod `
        -Method GET `
        -Path "/subscriptions/$($context.subscriptionId)/providers/Microsoft.KeyVault/locations/$($context.azureLocation)/deletedVaults/${keyVaultName}?api-version=2023-07-01" `
        -ErrorAction SilentlyContinue
    $vaultBlocked = $deletedVaultResponse -and $deletedVaultResponse.StatusCode -eq 200
    $purgeInstruction = "Purge it first: az keyvault purge --name $keyVaultName --location $($context.azureLocation)"

    if ($vaultBlocked -and $PurgeSoftDeletedKeyVault) {
        Write-Step "Purging the soft-deleted key vault '$keyVaultName'..."
        $purgeResponse = Invoke-AzRestMethod `
            -Method POST `
            -Path "/subscriptions/$($context.subscriptionId)/providers/Microsoft.KeyVault/locations/$($context.azureLocation)/deletedVaults/$keyVaultName/purge?api-version=2023-07-01" `
            -ErrorAction SilentlyContinue
        if ($purgeResponse -and $purgeResponse.StatusCode -in @(200, 202, 204)) {
            $vaultBlocked = $false
            Add-PreflightCheck -Name 'Key vault name available' -Passed $true -Detail "Purged '$keyVaultName'"
        }
        else {
            $purgeStatus = if ($purgeResponse) { $purgeResponse.StatusCode } else { 'no response' }
            Add-PreflightCheck `
                -Name 'Key vault name available' `
                -Passed $false `
                -Detail "Purge of '$keyVaultName' returned '$purgeStatus'. $purgeInstruction"
        }
    }
    elseif ($vaultBlocked -or ($deletedVaultResponse -and $deletedVaultResponse.StatusCode -eq 404)) {
        Add-PreflightCheck `
            -Name 'Key vault name available' `
            -Passed (-not $vaultBlocked) `
            -Detail $(if ($vaultBlocked) { "'$keyVaultName' is soft-deleted in '$($context.azureLocation)'. $purgeInstruction" } else { $keyVaultName })
    }
    elseif ($deletedVaultResponse -and $deletedVaultResponse.StatusCode -eq 403 -and -not $PurgeSoftDeletedKeyVault) {
        Write-Warning "The host identity cannot verify soft-deleted vault '$keyVaultName' at subscription scope. Check it with a subscription administrator if this resource group was rebuilt."
    }
    else {
        $vaultStatus = if ($deletedVaultResponse) { $deletedVaultResponse.StatusCode } else { 'no response' }
        Add-PreflightCheck -Name 'Key vault name available' -Passed $false `
            -Detail "Could not verify '$keyVaultName' (HTTP $vaultStatus)."
    }
}

$results | Format-Table -AutoSize

$reportDirectory = Split-Path -Parent $ReportPath
if ($reportDirectory) {
    New-Item -Path $reportDirectory -ItemType Directory -Force | Out-Null
}
$failedChecks = @($results | Where-Object { -not $_.Passed })
[ordered]@{
    phase     = if ($failedChecks.Count -eq 0) { 'PreflightPassed' } else { 'PreflightFailed' }
    updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    targetSolutionVersion = $resolvedArcVersion
    checks    = @($results)
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $ReportPath -Encoding UTF8

if ($failedChecks.Count -gt 0) {
    throw "$($failedChecks.Count) deployment preflight check(s) failed. See $ReportPath."
}

Write-Information 'Deployment preflight checks passed.' -InformationAction Continue
