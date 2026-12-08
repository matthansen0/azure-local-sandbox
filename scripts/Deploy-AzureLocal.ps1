#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Validate', 'Deploy')]
    [string]$Mode,

    [Parameter(Mandatory)]
    [PSCredential]$LocalAdministratorCredential,

    [Parameter(Mandatory)]
    [PSCredential]$LcmCredential,

    [string]$ConfigurationPath = (Join-Path $PSScriptRoot '..\config\lab.psd1'),

    [string]$DeploymentContextPath = 'C:\AzureLocalSandbox\State\deployment-context.json',

    [string]$ArcStatePath = 'C:\AzureLocalSandbox\State\arc-registration.json',

    [string]$ManagementStatePath = 'C:\AzureLocalSandbox\State\management-plane.json',

    [string]$ArtifactsPath = 'C:\AzureLocalSandbox\Artifacts',

    [string]$DependenciesPath = (Join-Path $PSScriptRoot '..\config\dependencies.psd1'),

    [uri]$TemplateUri,

    # Purging is irreversible, so a blocking vault is reported rather than removed unless this is set.
    [switch]$PurgeSoftDeletedKeyVault,

    [switch]$ResetFailedDeploymentSettings,

    [switch]$GenerateParametersOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $GenerateParametersOnly) {
    $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $currentPrincipal = [Security.Principal.WindowsPrincipal]::new($currentIdentity)
    if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated PowerShell session.'
    }
}

function Write-Step {
    param(
        [Parameter(Mandatory)]
        [string]$Message
    )

    Write-Information "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] $Message" -InformationAction Continue
}

function Get-SandboxArmResource {
    param([Parameter(Mandatory)][string]$Path)

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $response = Invoke-AzRestMethod -Method GET -Path $Path -ErrorAction Stop
        if ($response.StatusCode -eq 200) {
            return ($response.Content | ConvertFrom-Json).properties
        }
        if ($response.StatusCode -eq 404) {
            return
        }
        if ($attempt -eq 3 -or $response.StatusCode -notin @(408, 429, 500, 502, 503, 504)) {
            throw "ARM GET '$Path' returned HTTP $($response.StatusCode)."
        }
        Write-Warning "ARM GET '$Path' returned HTTP $($response.StatusCode); retrying."
        Start-Sleep -Seconds (10 * $attempt)
    }
}

function Get-CloudDeploymentAction {
    param(
        $Settings,
        [Parameter(Mandatory)][string]$Mode,
        [Parameter(Mandatory)][string[]]$NodeIds,
        [switch]$AllowReset
    )

    if (-not $Settings) { return 'Submit' }
    if (@(Compare-Object -ReferenceObject $NodeIds -DifferenceObject @($Settings.arcNodeResourceIds)).Count -gt 0) {
        throw 'Existing Azure Local deployment settings belong to a different set of Arc nodes.'
    }

    $state = $Settings.provisioningState
    if ($state -in @('Accepted', 'Creating', 'Updating', 'Running', 'Provisioning')) {
        if ($Mode -eq 'Deploy' -and $Settings.deploymentMode -eq 'Deploy') { return 'Wait' }
        throw "Azure Local $($Settings.deploymentMode) is already in progress. Let that operation finish before running $Mode."
    }
    if ($state -in @('Failed', 'Canceled', 'Cancelled')) {
        if ($AllowReset) { return 'Reset' }
        throw 'Azure Local deployment settings are failed or cancelled. Use Resume deployment in Azure if available. Only use -ResetFailedDeploymentSettings when a fresh submission is intended.'
    }
    if ($state -ne 'Succeeded') {
        throw "Existing Azure Local deployment settings are in state '$state'. No new operation was submitted."
    }
    if ($Settings.deploymentMode -eq 'Deploy') {
        if ($Mode -eq 'Deploy' -and $Settings.reportedProperties.deploymentStatus.status -in @('Success', 'Succeeded')) {
            return 'Reuse'
        }
        throw 'Azure already has Deploy settings for this cluster. No new operation was submitted.'
    }
    if ($Settings.deploymentMode -ne 'Validate') {
        throw "Azure Local deployment settings have an unexpected mode '$($Settings.deploymentMode)'."
    }
    return 'Submit'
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

function Get-AzureDeploymentParameter {
    param(
        [Parameter(Mandatory)]$Configuration,
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$ArcState,
        [Parameter(Mandatory)]$ManagementState,
        [Parameter(Mandatory)][PSCredential]$LocalCredential,
        [Parameter(Mandatory)][PSCredential]$DeploymentCredential,
        [Parameter(Mandatory)][string]$DeploymentMode
    )

    $suffix = Get-StableSuffix -InputValue "$($Context.subscriptionId)/$($Context.resourceGroupName)"
    $nodeConfigurations = @($Configuration.VMs | Where-Object Role -eq 'AzureLocalNode')

    return @{
        deploymentMode                    = $DeploymentMode
        keyVaultName                      = "azlsb-$suffix-kv"
        createNewKeyVault                 = $true
        softDeleteRetentionDays           = 30
        diagnosticStorageAccountName      = "azlsb${suffix}diag"
        logsRetentionInDays               = 30
        storageAccountType                = 'Standard_LRS'
        clusterName                       = $Configuration.Cluster.Name
        location                          = $Context.azureLocation
        tenantId                          = $Context.tenantId
        # A cloud witness authenticates with the storage account key, so it cannot be used where
        # shared key access is disallowed. This value only drives the template's own variables; the
        # deployment data is patched to a FileShare witness once the template hash is verified.
        witnessType                       = 'No Witness'
        clusterWitnessStorageAccountName  = "azlsb${suffix}wit"
        localAdminUserName                = $LocalCredential.UserName
        localAdminPassword                = $LocalCredential.Password
        AzureStackLCMAdminUsername         = $DeploymentCredential.UserName
        AzureStackLCMAdminPassword         = $DeploymentCredential.Password
        hciResourceProviderObjectID        = $Context.hciResourceProviderObjectId
        arcNodeResourceIds                 = @($ArcState.machines.ResourceId)
        domainFqdn                         = $Configuration.Domain.Fqdn
        namingPrefix                       = 'localbox'
        adouPath                           = $ManagementState.ouDistinguishedName
        securityLevel                      = 'Recommended'
        driftControlEnforced               = $true
        credentialGuardEnforced            = $true
        smbSigningEnforced                 = $true
        smbClusterEncryption               = $false
        bitlockerBootVolume                = $true
        bitlockerDataVolumes               = $true
        wdacEnforced                       = $false
        streamingDataClient                = $true
        euLocation                         = $false
        episodicDataUpload                 = $true
        configurationMode                  = 'Express'
        subnetMask                         = '255.255.255.0'
        defaultGateway                     = $Configuration.Networks.Management.Gateway
        startingIPAddress                  = '192.168.1.100'
        endingIPAddress                    = '192.168.1.199'
        dnsServers                         = @($Configuration.Domain.DomainControllerIp)
        useDhcp                            = $false
        physicalNodesSettings              = @(
            $nodeConfigurations | ForEach-Object {
                @{
                    name        = $_.Name
                    ipv4Address = $_.ManagementIpAddress
                }
            }
        )
        networkingType                     = 'switchlessMultiServerDeployment'
        networkingPattern                  = 'convergedManagementCompute'
        # Nested guests only get Hyper-V synthetic adapters, which report RDMA as enabled by the
        # driver but never operational, so validation fails unless both intents override it off.
        intentList                         = @(
            @{
                name                               = 'Compute_Management'
                trafficType                        = @('Management', 'Compute')
                adapter                            = @('FABRIC')
                overrideVirtualSwitchConfiguration = $false
                virtualSwitchConfigurationOverrides = @{
                    enableIov             = ''
                    loadBalancingAlgorithm = ''
                }
                overrideQosPolicy                  = $true
                qosPolicyOverrides                 = @{
                    priorityValue8021Action_Cluster = '7'
                    priorityValue8021Action_SMB     = '3'
                    bandwidthPercentage_SMB         = '50'
                }
                overrideAdapterProperty            = $true
                adapterPropertyOverrides           = @{
                    jumboPacket             = '1514'
                    networkDirect           = 'Disabled'
                    networkDirectTechnology = 'RoCEv2'
                }
            }
            @{
                name                               = 'Storage'
                trafficType                        = @('Storage')
                adapter                            = @('StorageA', 'StorageB')
                overrideVirtualSwitchConfiguration = $false
                virtualSwitchConfigurationOverrides = @{
                    enableIov             = ''
                    loadBalancingAlgorithm = ''
                }
                overrideQosPolicy                  = $true
                qosPolicyOverrides                 = @{
                    priorityValue8021Action_Cluster = '7'
                    priorityValue8021Action_SMB     = '3'
                    bandwidthPercentage_SMB         = '50'
                }
                overrideAdapterProperty            = $true
                adapterPropertyOverrides           = @{
                    jumboPacket             = '1514'
                    networkDirect           = 'Disabled'
                    networkDirectTechnology = 'RoCEv2'
                }
            }
        )
        storageNetworkList                  = @(
            @{
                name               = 'StorageA'
                networkAdapterName = 'StorageA'
                vlanId             = [string]$Configuration.Networks.StorageA.VlanId
            }
            @{
                name               = 'StorageB'
                networkAdapterName = 'StorageB'
                vlanId             = [string]$Configuration.Networks.StorageB.VlanId
            }
        )
        storageConnectivitySwitchless       = $false
        enableStorageAutoIp                 = $true
        customLocation                      = 'localbox'
        sbeVersion                          = ''
        sbeFamily                           = ''
        sbePublisher                        = ''
        sbeManifestSource                   = ''
        sbeManifestCreationDate             = ''
        partnerProperties                   = @()
        partnerCredentiallist               = @()
    }
}

if ($LocalAdministratorCredential.UserName -ne 'Administrator') {
    throw "LocalAdministratorCredential must use the built-in 'Administrator' account."
}
if ($LocalAdministratorCredential.Password.Length -lt 14) {
    throw 'The nested local Administrator password must be at least 14 characters long.'
}
if ($LcmCredential.Password.Length -lt 14) {
    throw 'The LCM deployment password must be at least 14 characters long.'
}

$configuration = Import-PowerShellDataFile -LiteralPath (Resolve-Path -LiteralPath $ConfigurationPath)
$dependencies = Import-PowerShellDataFile -LiteralPath (Resolve-Path -LiteralPath $DependenciesPath)
if ($dependencies.SchemaVersion -ne 1) {
    throw "Unsupported dependency schema '$($dependencies.SchemaVersion)'."
}

$quickstartDependency = $dependencies.AzureLocalQuickstart
if (-not $TemplateUri) {
    $TemplateUri = [uri](
        "https://raw.githubusercontent.com/$($quickstartDependency.Repository)/$($quickstartDependency.Commit)/$($quickstartDependency.TemplatePath)"
    )
}
if ($TemplateUri.Scheme -ne 'https') {
    throw 'The Azure Local deployment template must be downloaded over HTTPS.'
}
if ($LcmCredential.UserName -ne $configuration.Domain.DeploymentUserName) {
    throw "LcmCredential username must be '$($configuration.Domain.DeploymentUserName)'."
}
$context = Get-Content -LiteralPath $DeploymentContextPath -Raw | ConvertFrom-Json
$arcState = Get-Content -LiteralPath $ArcStatePath -Raw | ConvertFrom-Json
$managementState = Get-Content -LiteralPath $ManagementStatePath -Raw | ConvertFrom-Json

if ($arcState.phase -ne 'AzureLocalNodesArcConnected') {
    throw "Arc registration phase is '$($arcState.phase)', not 'AzureLocalNodesArcConnected'."
}
if (@($arcState.machines | Where-Object Status -ne 'Connected').Count -gt 0) {
    throw 'Both Azure Local nodes must be connected in Azure Arc before cloud deployment.'
}
if ($managementState.phase -ne 'ManagementPlaneReady') {
    throw "Management-plane phase is '$($managementState.phase)', not 'ManagementPlaneReady'."
}

$deploymentParameters = Get-AzureDeploymentParameter `
    -Configuration $configuration `
    -Context $context `
    -ArcState $arcState `
    -ManagementState $managementState `
    -LocalCredential $LocalAdministratorCredential `
    -DeploymentCredential $LcmCredential `
    -DeploymentMode $Mode

if ($GenerateParametersOnly) {
    $redactedParameters = [ordered]@{}
    foreach ($parameterName in @($deploymentParameters.Keys | Sort-Object)) {
        $redactedParameters[$parameterName] = if ($parameterName -match '(?i)password') {
            '<secure>'
        }
        else {
            $deploymentParameters[$parameterName]
        }
    }

    return $redactedParameters
}

Install-RequiredAzModule `
    -Name $dependencies.PowerShellModules.AzAccounts.Name `
    -Version $dependencies.PowerShellModules.AzAccounts.Version
Install-RequiredAzModule `
    -Name $dependencies.PowerShellModules.AzResources.Name `
    -Version $dependencies.PowerShellModules.AzResources.Version
Import-Module `
    -Name $dependencies.PowerShellModules.AzAccounts.Name `
    -RequiredVersion $dependencies.PowerShellModules.AzAccounts.Version `
    -Force
Import-Module `
    -Name $dependencies.PowerShellModules.AzResources.Name `
    -RequiredVersion $dependencies.PowerShellModules.AzResources.Version `
    -Force

Write-Step 'Signing in to Azure with the host managed identity...'
$null = Connect-AzAccount `
    -Identity `
    -Tenant $context.tenantId `
    -Subscription $context.subscriptionId

# The vault name is derived from subscription and resource group, so a rebuilt group hits its own soft-deleted vault.
$deletedVaultResponse = Invoke-AzRestMethod `
    -Method GET `
    -Path "/subscriptions/$($context.subscriptionId)/providers/Microsoft.KeyVault/locations/$($context.azureLocation)/deletedVaults/$($deploymentParameters.keyVaultName)?api-version=2023-07-01" `
    -ErrorAction SilentlyContinue
if ($deletedVaultResponse -and $deletedVaultResponse.StatusCode -eq 200) {
    $purgeInstruction = "Purge it first: az keyvault purge --name $($deploymentParameters.keyVaultName) --location $($context.azureLocation)"
    if (-not $PurgeSoftDeletedKeyVault) {
        throw "Key vault '$($deploymentParameters.keyVaultName)' is soft-deleted in '$($context.azureLocation)' and blocks redeployment. $purgeInstruction"
    }

    Write-Step "Purging the soft-deleted key vault '$($deploymentParameters.keyVaultName)'..."
    $purgeResponse = Invoke-AzRestMethod `
        -Method POST `
        -Path "/subscriptions/$($context.subscriptionId)/providers/Microsoft.KeyVault/locations/$($context.azureLocation)/deletedVaults/$($deploymentParameters.keyVaultName)/purge?api-version=2023-07-01" `
        -ErrorAction SilentlyContinue
    if (-not $purgeResponse -or $purgeResponse.StatusCode -notin @(200, 202, 204)) {
        $purgeStatus = if ($purgeResponse) { $purgeResponse.StatusCode } else { 'no response' }
        throw "Purging key vault '$($deploymentParameters.keyVaultName)' failed with status '$purgeStatus'. The managed identity likely lacks Microsoft.KeyVault/locations/deletedVaults/purge/action. $purgeInstruction"
    }

    Write-Step "Key vault '$($deploymentParameters.keyVaultName)' purged."
}

New-Item -Path $ArtifactsPath -ItemType Directory -Force | Out-Null
$templatePath = Join-Path $ArtifactsPath 'azure-local-create-cluster.json'
$templateDownloadPath = "${templatePath}.download"
try {
    Write-Step 'Downloading the pinned Azure Local Quickstart template...'
    Invoke-WebRequest -Uri $TemplateUri -OutFile $templateDownloadPath -UseBasicParsing -TimeoutSec 120
    $template = Get-Content -LiteralPath $templateDownloadPath -Raw | ConvertFrom-Json

    $requiredTemplateParameters = @(
        'AzureStackLCMAdminPassword'
        'AzureStackLCMAdminUsername'
        'clusterName'
        'diagnosticStorageAccountName'
        'enableStorageAutoIp'
        'hciResourceProviderObjectID'
        'keyVaultName'
        'localAdminPassword'
        'localAdminUserName'
    )
    $missingTemplateParameters = @(
        $requiredTemplateParameters |
            Where-Object { $_ -notin $template.parameters.PSObject.Properties.Name }
    )
    if ($missingTemplateParameters.Count -gt 0) {
        throw "The maintained template contract changed. Missing parameters: $($missingTemplateParameters -join ', ')."
    }

    Move-Item -LiteralPath $templateDownloadPath -Destination $templatePath -Force
}
finally {
    Remove-Item -LiteralPath $templateDownloadPath -Force -ErrorAction SilentlyContinue
}

$templateHash = (Get-FileHash -LiteralPath $templatePath -Algorithm SHA256).Hash
if (-not $PSBoundParameters.ContainsKey('TemplateUri') -and
    $templateHash -ne $quickstartDependency.Sha256) {
    throw "Pinned Quickstart template checksum mismatch. Expected $($quickstartDependency.Sha256); received $templateHash."
}

# deploymentSettings accepts a FileShare witness, but the template hardcodes an empty witnessPath and
# only ever emits Cloud or nothing, so the reviewed revision is patched after its hash is verified.
$witnessUncPath = "\\{0}.{1}\{2}" -f `
    $configuration.Domain.DomainControllerName,
    $configuration.Domain.Fqdn,
    $configuration.Cluster.WitnessShareName
$templateText = Get-Content -LiteralPath $templatePath -Raw
$patchedTemplateText = $templateText.
    Replace('"witnessType": "[variables(''witnessTypeVar'')]"', '"witnessType": "FileShare"').
    Replace('"witnessPath": ""', ('"witnessPath": "{0}"' -f $witnessUncPath.Replace('\', '\\')))
if ($patchedTemplateText -eq $templateText) {
    throw 'The maintained template no longer exposes the witnessType and witnessPath fields this deployment patches.'
}
Set-Content -LiteralPath $templatePath -Value $patchedTemplateText -Encoding UTF8
Write-Step "Cluster witness set to the file share '$witnessUncPath'."

$validationDeploymentName = 'azure-local-validate'
if ($Mode -eq 'Deploy') {
    $validationStatePath = 'C:\AzureLocalSandbox\State\azure-local-deployment.json'
    if (-not (Test-Path -LiteralPath $validationStatePath)) {
        throw 'Local validation state was not found. Execute this script with -Mode Validate first.'
    }
    $validationState = Get-Content -LiteralPath $validationStatePath -Raw | ConvertFrom-Json
    if ($validationState.phase -ne 'AzureLocalValidated' -or
        $validationState.templateSha256 -ne $templateHash) {
        throw 'The current maintained template revision differs from the successfully validated revision. Run Validate with this revision before Deploy.'
    }

    $validationDeployment = Get-AzResourceGroupDeployment `
        -ResourceGroupName $context.resourceGroupName `
        -Name $validationDeploymentName `
        -ErrorAction SilentlyContinue
    if (-not $validationDeployment -or $validationDeployment.ProvisioningState -ne 'Succeeded') {
        throw "Deployment requires a successful '$validationDeploymentName' run. Execute this script with -Mode Validate first."
    }
}

$deploymentName = if ($Mode -eq 'Validate') {
    $validationDeploymentName
}
else {
    'azure-local-deploy'
}

$deploymentSettingsPath = "/subscriptions/$($context.subscriptionId)/resourceGroups/$($context.resourceGroupName)" +
    "/providers/Microsoft.AzureStackHCI/clusters/$($deploymentParameters.clusterName)/deploymentSettings/default?api-version=2024-04-01"
$existingSettings = Get-SandboxArmResource -Path $deploymentSettingsPath
$action = Get-CloudDeploymentAction -Settings $existingSettings -Mode $Mode `
    -NodeIds $deploymentParameters.arcNodeResourceIds -AllowReset:$ResetFailedDeploymentSettings
if ($action -eq 'Wait') {
    Write-Step 'An Azure Local deployment is already running. Waiting for Azure without resubmitting it.'
    $waitDeadline = (Get-Date).AddHours(6)
    do {
        if ((Get-Date) -ge $waitDeadline) {
            throw 'Azure Local is still running after six hours of monitoring. Check Azure before resuming; no new deployment was submitted.'
        }
        Start-Sleep -Seconds 60
        $existingSettings = Get-SandboxArmResource -Path $deploymentSettingsPath
        if (-not $existingSettings) {
            throw 'The active Azure Local deployment settings disappeared. No new deployment was submitted.'
        }
        $action = Get-CloudDeploymentAction -Settings $existingSettings -Mode $Mode -NodeIds $deploymentParameters.arcNodeResourceIds
    } while ($action -eq 'Wait')
    if ($action -ne 'Reuse') {
        throw 'The monitored Azure Local deployment did not complete successfully.'
    }
}

$correlationId = $null
$completionSource = 'DeploymentSettings'
if ($action -eq 'Reuse') {
    Write-Step "Azure reports the existing deployment for '$($deploymentParameters.clusterName)' succeeded; recording completion without resubmitting."
    $deploymentName = $null
}
else {
    $arcDeadline = (Get-Date).AddMinutes(10)
    do {
        $disconnectedNodes = @(
            foreach ($nodeId in $deploymentParameters.arcNodeResourceIds) {
                $node = Get-SandboxArmResource -Path "${nodeId}?api-version=2024-07-10"
                if (-not $node -or $node.status -ne 'Connected') { Split-Path -Leaf $nodeId }
            }
        )
        if ($disconnectedNodes.Count -eq 0) { break }
        if ((Get-Date) -ge $arcDeadline) {
            throw "Azure Arc did not report Connected within 10 minutes for: $($disconnectedNodes -join ', '). No deployment was submitted."
        }
        Write-Step "Waiting for Azure Arc connectivity: $($disconnectedNodes -join ', ')."
        Start-Sleep -Seconds 30
    } while ($true)

    $existingSettings = Get-SandboxArmResource -Path $deploymentSettingsPath
    $currentAction = Get-CloudDeploymentAction -Settings $existingSettings -Mode $Mode `
        -NodeIds $deploymentParameters.arcNodeResourceIds -AllowReset:$ResetFailedDeploymentSettings
    if ($currentAction -ne $action) {
        throw 'Cloud deployment state changed while checking node connectivity. Rerun to use the current state. No deployment was submitted.'
    }
    $deploymentPath = "/subscriptions/$($context.subscriptionId)/resourceGroups/$($context.resourceGroupName)" +
        "/providers/Microsoft.Resources/deployments/${deploymentName}?api-version=2022-09-01"
    $previousDeployment = Get-SandboxArmResource -Path $deploymentPath
    if ($previousDeployment -and $previousDeployment.provisioningState -notin @('Succeeded', 'Failed', 'Canceled', 'Cancelled')) {
        throw "Resource group deployment '$deploymentName' is still in state '$($previousDeployment.provisioningState)'. No new deployment was submitted."
    }

    if ($action -eq 'Reset') {
        Write-Step 'Removing the failed deployment settings left by the previous attempt...'
        $deletion = Invoke-AzRestMethod -Method DELETE -Path $deploymentSettingsPath -ErrorAction Stop
        if ($deletion.StatusCode -notin @(200, 202, 204)) {
            throw "Removing the failed Azure Local deployment settings returned HTTP $($deletion.StatusCode)."
        }

        $removalDeadline = (Get-Date).AddMinutes(20)
        while (Get-SandboxArmResource -Path $deploymentSettingsPath) {
            if ((Get-Date) -ge $removalDeadline) {
                throw "The failed deployment settings on cluster '$($deploymentParameters.clusterName)' were not removed within 20 minutes."
            }
            Start-Sleep -Seconds 20
        }
    }

    Write-Step "Submitting deployment '$deploymentName' in $($context.resourceGroupName). Azure Local $Mode runs for a few hours; follow the deployment in the portal."
    $deployment = New-AzResourceGroupDeployment `
        -Name $deploymentName `
        -ResourceGroupName $context.resourceGroupName `
        -TemplateFile $templatePath `
        -TemplateParameterObject $deploymentParameters `
        -Mode Incremental `
        -ErrorAction Stop

    Write-Step "Deployment '$deploymentName' finished with state '$($deployment.ProvisioningState)'."
    if ($deployment.ProvisioningState -ne 'Succeeded') {
        throw "Azure Local $Mode deployment finished in state '$($deployment.ProvisioningState)'."
    }
    $correlationId = $deployment.CorrelationId
    $completionSource = 'ResourceGroupDeployment'
}

$stateFile = 'C:\AzureLocalSandbox\State\azure-local-deployment.json'
[ordered]@{
    phase             = if ($Mode -eq 'Validate') { 'AzureLocalValidated' } else { 'AzureLocalDeployed' }
    mode              = $Mode
    deploymentName    = $deploymentName
    provisioningState = 'Succeeded'
    correlationId      = $correlationId
    completionSource   = $completionSource
    templateUri       = $TemplateUri.AbsoluteUri
    templateSha256    = $templateHash
    updatedAt         = (Get-Date).ToUniversalTime().ToString('o')
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $stateFile -Encoding UTF8

[pscustomobject]@{
    Mode              = $Mode
    DeploymentName    = $deploymentName
    ProvisioningState = $deployment.ProvisioningState
    CorrelationId     = $deployment.CorrelationId
    TemplateSha256    = $templateHash
} | Format-List