# Deployment Guide

This guide covers the supported two-phase workflow:

1. Deploy and bootstrap `LocalBox-Client` in Azure.
2. Connect through Azure Bastion, download licensed ISO media, and continue from the desktop launcher.

Return to the [project overview](../README.md) or see the [stage contract](STAGE-CONTRACT.md) and [troubleshooting](TROUBLESHOOTING.md).

## Prerequisites

### Azure

- A subscription where you can register resource providers, create role assignments, and deploy resources. Subscription `Owner` is the simplest sandbox permission model.
- Quota for the selected host SKU: 32 vCPUs for the default `Standard_E32s_v6`, or
  64 vCPUs for `Standard_E64s_v6` with `-HighPerformanceStorage`.
- An Azure Local-supported registration region, which can differ from the host region.
- Policies that allow VM extensions, managed identities, Key Vault, Storage, Hybrid Compute, Azure Local, and role assignments.
- Direct outbound HTTPS access. Proxy and Azure Arc Gateway modes are not implemented.

The deployment registers the required Azure resource providers, plus the `Microsoft.Network/AllowBringYourOwnPublicIpAddress` subscription feature that some subscriptions require before any public IP can be allocated.

### Deployment workstation

- PowerShell 7.2 or later.
- Azure CLI.
- Git.
- An authenticated Azure CLI session targeting the intended subscription.
- A clean Git commit, pushed to GitHub, containing the exact source to deploy.

The deployment script pins `Bootstrap.ps1` and the source archive to that commit SHA on GitHub, hashes both, and supplies the URLs and SHA-256 values to the VM extension through secure Bicep parameters. The VM re-verifies both hashes before executing anything. Pass `-BootstrapScriptUri` and `-SourceArchiveUri` to use your own immutable HTTPS artifacts instead.

### Media

The guided workflow uses:

- Windows Server 2025 ISO from a licensed Microsoft channel or the [Microsoft Evaluation Center](https://www.microsoft.com/evalcenter/download-windows-server-2025).
- Azure Local ISO from **Azure portal > Azure Local > Get started > Download software**. Select the subscription and release, accept the license terms, and download the ISO.

The project does not redistribute media or accept license terms for you. Use a publisher-provided SHA-256 when available. Otherwise, calculate and record the digest on the trusted download workstation before transferring the file.

### Nested credentials

The setup wizard prompts for three credentials:

| Credential | Default username | Requirement |
| --- | --- | --- |
| Local administrator | `Administrator` | At least 14 characters |
| Domain administrator | `JUMPSTART\Administrator` | At least 14 characters |
| LCM deployment user | `LocalBoxDeployUser` | At least 14 characters and Azure Local complexity requirements |

Credential values remain in memory and are not written to state files.

## 1. Deploy The Host

Authenticate and select the subscription:

```powershell
az login
az account set --subscription '<subscription-id>'
```

The outer VM administrator username is `localadmin`. Set its password:

```powershell
$env:AZURE_LOCAL_SANDBOX_ADMIN_PASSWORD = '<strong-password>'
```

Preview the deployment:

```powershell
./scripts/Deploy.ps1 -Mode WhatIf -Location centralus
```

If `Microsoft.AzureStackHCI` has never been registered, the tenant resource-provider principal might not exist for a side-effect-free preview. Register that provider, pass `-HciResourceProviderObjectId`, or proceed with `-Mode Deploy`, which registers the provider baseline first.

Deploy:

```powershell
./scripts/Deploy.ps1 `
  -Mode Deploy `
  -Location centralus `
  -AzureLocalLocation eastus
```

The host region and the Azure Local region are independent. `-Location` places the outer VM and
its supporting resources, and `-AzureLocalLocation` places the Arc machines and the cluster.
Azure Local is only offered in the regions listed under `AzureLocal.SupportedRegions` in
[config/dependencies.psd1](../config/dependencies.psd1), and `centralus` is not one of them, so a
host region is not necessarily usable as the Azure Local region:

```powershell
./scripts/Deploy.ps1 `
  -Mode Deploy `
  -Location westus3 `
  -AzureLocalLocation eastus
```

For media that scans for platform updates during Arc registration, a subscription administrator
must grant the host VM's system-assigned managed identity
`Microsoft.AzureStackHCI/locations/platformUpdates/read` at subscription scope. The template's
sandbox resource-group role assignment does not cover that lookup. See
[Arc registration authorization](TROUBLESHOOTING.md#arc-registration-cannot-read-platform-updates)
for least-privilege access and verification.

### Azure Bastion SKU

`-BastionSku` defaults to `Auto`:

- `Developer` is selected when the host region offers it. The Developer SKU is free, uses shared infrastructure, needs no `AzureBastionSubnet` or public IP, allows one VM session at a time, and does not support virtual network peering. `centralus` is a Developer region.
- `Standard` is selected in every other region, and the deployment creates the `AzureBastionSubnet` and a Bastion public IP.
- If Azure rejects the auto-selected Developer SKU, the script retries once with `Standard`.

Pass `-BastionSku Developer`, `-BastionSku Basic`, or `-BastionSku Standard` to override the choice. The supported Developer regions are listed in [config/dependencies.psd1](../config/dependencies.psd1).

### Optional higher storage performance

For a **new** host, use `-HighPerformanceStorage` to select an E64s_v6 VM and eight
1-TiB Premium SSD v2 data disks. This doubles the default profile's provisioned data disk
limits to 80,000 IOPS and 3,200 MB/s, below the VM's limits. Preview first:

```powershell
./scripts/Deploy.ps1 `
  -Mode WhatIf `
  -Location centralus `
  -AzureLocalLocation eastus `
  -ResourceGroupName 'rg-azure-local-sandbox-fast' `
  -HighPerformanceStorage
```

Change `-Mode WhatIf` to `-Mode Deploy` when ready. The wrapper picks a zone supporting both
SKUs, or stops before provisioning if none is available. Check the region's E-family vCPU quota
and the [cost comparison](../README.md#prerequisites) before deploying. To retry host provisioning,
rerun with the same resource group, region, and flag. The wrapper reuses the existing zone and
image version after verifying the VM and all eight disk attachments match. It will not convert
a standard or mismatched host. See [storage sizing](TECHNICAL.md#host-storage-sizing).

### Monitoring

The deployment creates its own Log Analytics workspace in the sandbox resource group and region, and onboards `LocalBox-Client` to it with the Azure Monitor Agent. Ingestion is capped at 5 GB per day and the rule collects only Critical, Error, and Warning events, never the `Security` channel. Override `logAnalyticsDailyQuotaGb` and `logAnalyticsRetentionInDays` in [infra/main.bicepparam](../infra/main.bicepparam), or set `deployMonitoring = false` to skip it.

After a `Deploy` run the script reports any data collection rule attached to the host from outside the sandbox resource group. That indicates a subscription-wide monitoring policy or Defender for Cloud auto-provisioning is billing this lab's telemetry to a workspace the sandbox does not own. See [monitoring containment](TECHNICAL.md#monitoring-containment).

The script resolves an exact Windows Server marketplace image, verifies the pinned Bicep version, creates private deployment artifacts, and deploys the resource group.

Bootstrap installs Hyper-V and initiates one reboot. Connect through Bastion as `localadmin`, using the password set in `AZURE_LOCAL_SANDBOX_ADMIN_PASSWORD`, and wait for readiness:

```powershell
Set-Location C:\AzureLocalSandbox\Source
./scripts/Test-HostReadiness.ps1
```

Readiness checks the host OS, virtualization extensions, memory, storage, Hyper-V, switches, NAT, and staged source.

## 2. Continue Inside The VM

1. Connect to `LocalBox-Client` through Azure Bastion using **VM Password** authentication:
   - **Username:** `localadmin` (or `.\localadmin` if Windows requires a local-account prefix), unless you changed `adminUsername` in `infra/main.bicepparam`.
   - **Password:** the value you set in `AZURE_LOCAL_SANDBOX_ADMIN_PASSWORD` before deployment.
   - This is the outer VM's local administrator account, not your Azure sign-in or the nested VM credentials requested by setup.
2. Download these two ISO files inside `LocalBox-Client`:
  - **Windows Server 2025** from a licensed Microsoft channel or the [Microsoft Evaluation Center](https://www.microsoft.com/evalcenter/download-windows-server-2025). This becomes the parent disk for the nested management host, so a `(Desktop Experience)` image index is required.
  - **Azure Local** from **Azure portal > Azure Local > Get started > Download software**. Select the subscription and release, accept the license terms, and download the ISO. This becomes the parent disk for the two Azure Local nodes.
3. Double-click **Azure Local Sandbox Setup** on the public desktop.
4. Approve elevation.
5. Select both ISO files.
6. Confirm their trusted origin and choose the displayed image indexes. For Windows Server, pick a **(Desktop Experience)** index. A Server Core index cannot install the management tools the nested management host needs, and the conversion rejects it.
7. Enter the three nested credentials.
8. Choose **Validate** for the first run.

The wizard checks Azure's update catalog first and selects the highest eligible patch on the
Azure Local ISO's release. It then converts the ISOs into generation-2 UEFI VHDX parents, creates
both Hyper-V levels, configures AD DS, DNS, and routing, registers both nodes with the selected
version, and invokes cloud validation.

After validation succeeds, launch **Azure Local Sandbox Setup** again and choose **Deploy**. Completed stages and verified parent images are reused.

To run validation and deployment in one go, choose **Deploy** at the initial setup prompt. Leave
the deployment process running; disconnecting Remote Desktop is fine, but signing out or
stopping the host ends the local process. Arrange a window without Azure or organization
shutdown schedules before starting.

Microsoft documents Azure Local cloud deployment as a 2.5 to 3 hour operation. Individual steps can take 40 to 50 minutes.

## Command-Line Alternative

From an elevated Windows PowerShell 5.1 session on `LocalBox-Client`:

```powershell
Set-Location C:\AzureLocalSandbox\Source

$localCredential = Get-Credential -UserName 'Administrator'
$domainCredential = Get-Credential -UserName 'JUMPSTART\Administrator'
$lcmCredential = Get-Credential -UserName 'LocalBoxDeployUser'
```

To update the staged scripts from GitHub without touching downloaded media or deployment state, run this from an elevated PowerShell session on `LocalBox-Client`:

```powershell
Set-Location C:\AzureLocalSandbox\Source
./scripts/Update-SandboxSource.ps1
```

If the command is not found because the bastion was created before the updater was added, bootstrap it once with:

```powershell
$updater = Join-Path $env:TEMP 'Update-SandboxSource.ps1'
Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/matthansen0/azure-local-sandbox/main/scripts/Update-SandboxSource.ps1' -OutFile $updater
& $updater -SourceRoot 'C:\AzureLocalSandbox\Source'
```

The updater downloads the `main` branch, overlays `C:\AzureLocalSandbox\Source`, and preserves `C:\AzureLocalSandbox\Media`, `C:\AzureLocalSandbox\State`, and `C:\AzureLocalSandbox\Artifacts`. Rerun the command after each pushed change, then continue with the normal command-line workflow below.

List ISO image indexes:

```powershell
./scripts/Convert-LabIsoMedia.ps1 `
  -WindowsServerIsoPath 'C:\AzureLocalSandbox\Media\WindowsServer2025.iso' `
  -AzureLocalIsoPath 'C:\AzureLocalSandbox\Media\AzureLocal.iso' `
  -ListImages
```

Choose the Windows Server index whose name ends in `(Desktop Experience)`. On evaluation media that is index 4, not index 3. Server Core indexes are rejected because the nested management host cannot install its Hyper-V management tools from them.

Run the preflight before committing hours to a run:

```powershell
./scripts/Invoke-SandboxDeployment.ps1 `
  -LocalAdministratorCredential $localCredential `
  -DomainAdministratorCredential $domainCredential `
  -LcmCredential $lcmCredential `
  -PreflightOnly
```

This runs the host readiness and Azure checks, then stops before any stage. It checks for the
standard VM auto-shutdown schedule, managed identity and resource group access, the Azure Local
region, explicit denials of the Arc platform update lookup, and a soft-deleted key vault when
the identity can read it. Results are written to
`C:\AzureLocalSandbox\State\preflight.json`.

Include `-AzureLocalIsoPath` in a preflight-only run to check the automatic solution-version
selection. Keep the original Microsoft filename (`AzureLocal24H2.*.LCM.*.x64.en-us.iso`). Preflight
queries the platform-specific catalog using the verified release baseline in
[config/dependencies.psd1](../config/dependencies.psd1) and never switches release automatically.
If the catalog or media release cannot be verified, the deployment stops before conversion.
Use `-TargetSolutionVersion '<approved-four-part-version>'` with either setup entry point to pin
a version explicitly. An explicit version is required for prebuilt VHDX media, older image
markers without the ISO name, or unattended runs with `-SkipAzurePreflight` unless Arc is already
complete or has a saved target.

A key vault is soft-deleted for 30 days after the resource group is removed, and its name is derived from
the subscription and resource group, so a rebuilt group collides with its own previous vault. Preflight
reports the collision and prints the `az keyvault purge` command. Pass `-PurgeSoftDeletedKeyVault` to have
it purged automatically; purging is irreversible, so it never happens unless asked for.

Run validation:

```powershell
./scripts/Invoke-SandboxDeployment.ps1 `
  -LocalAdministratorCredential $localCredential `
  -DomainAdministratorCredential $domainCredential `
  -LcmCredential $lcmCredential `
  -WindowsServerIsoPath 'C:\AzureLocalSandbox\Media\WindowsServer2025.iso' `
  -WindowsServerIsoSha256 '<trusted-sha256>' `
  -WindowsServerImageIndex <index> `
  -AzureLocalIsoPath 'C:\AzureLocalSandbox\Media\<original-Microsoft-Azure-Local-filename>.iso' `
  -AzureLocalIsoSha256 '<trusted-sha256>' `
  -AzureLocalImageIndex <index>
```

After successful validation, rerun with credentials and `-Deploy`; media arguments are no longer required because verified images are reused.

Prebuilt generalized VHDX media is also supported through the `WindowsServerUri`, `WindowsServerSha256`, `AzureLocalUri`, and `AzureLocalSha256` parameters.

## Validation

Run repository checks from a development workstation:

```powershell
Set-PSRepository PSGallery -InstallationPolicy Trusted
Install-Module Pester -RequiredVersion 6.0.1 -Scope CurrentUser -Force
Install-Module PSScriptAnalyzer -RequiredVersion 1.25.0 -Scope CurrentUser -Force
./tests/Invoke-Tests.ps1
```

`./tests/Invoke-Tests.ps1` needs the pinned Bicep version on `PATH` and reaches GitHub to re-verify the
pinned Quickstart template. Use `-Offline` to skip the tests that need network access, and `-SkipBicep`
to skip the template build. The test that runs `Test-HostReadiness.ps1` needs an elevated session and
skips itself otherwise.

Run live checks inside `LocalBox-Client`:

```powershell
./scripts/Test-SandboxDeployment.ps1 `
  -LocalAdministratorCredential $localCredential

./scripts/Test-SandboxDeployment.ps1 `
  -LocalAdministratorCredential $localCredential `
  -RequireAzureLocalDeployment
```

Repository checks validate source and contracts. A real `Validate` and `Deploy` are still required to prove quota, policy, media, regional capacity, and service behavior in your tenant.
