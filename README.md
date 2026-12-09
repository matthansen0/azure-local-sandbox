# Azure Local Sandbox

Deploy a two-node Azure Local learning environment inside one Azure VM. The outer
Windows Server 2025 VM runs Hyper-V and hosts two Azure Local nodes plus a nested
management host for Active Directory, DNS, and routing.

## Project Origin

This project was inspired by [Arc Jumpstart](https://jumpstart.azure.com/) and
specifically [Jumpstart LocalBox](https://jumpstart.azure.com/azure_jumpstart_localbox).
Jumpstart remains available for use and exploration, but the program is now in
maintenance mode.

This project is intended for labs and demonstrations. Virtual Azure Local is not
supported by Microsoft Support and the environment is not suitable for production
workloads.

![Azure Local Sandbox architecture](docs/azure-local-sandbox-architecture.svg)

[Deployment guide](docs/DEPLOYMENT.md) |
[Troubleshooting](docs/TROUBLESHOOTING.md) |
[Technical reference](docs/TECHNICAL.md) |
[Stage contract](docs/STAGE-CONTRACT.md)

## What It Builds

- A private Azure VM with Bastion and NAT Gateway: `Standard_E32s_v6` by default, or
  `Standard_E64s_v6` with [high-performance storage](docs/DEPLOYMENT.md#optional-higher-storage-performance).
- `AzLHOST1` and `AzLHOST2` as nested Azure Local nodes.
- `AzLMGMT` as a nested Hyper-V host running `JumpstartDC` and `Vm-Router`.
- Active Directory, DNS, routing, Azure Arc registration, and Azure Local cloud deployment.
- A sandbox-owned Log Analytics workspace with a capped daily ingestion budget.
- A guided desktop setup for selecting licensed ISO media and resuming failed stages.

## Prerequisites

- An Azure subscription with sufficient permissions and VM quota (32 vCPUs by default,
  64 with `-HighPerformanceStorage`).
- PowerShell 7.2+, Azure CLI, and Git on the deployment workstation.
- Windows Server 2025 and Azure Local ISO media downloaded from authorized Microsoft sources.
- A clean Git commit containing the exact source being deployed.

The lab is expensive while running and continues to incur disk, Bastion, and NAT
charges while the VM is deallocated. The default `centralus` host region offers
the free Azure Bastion Developer SKU, which the deployment selects automatically.

Approximate Central US pay-as-you-go costs in USD for the Windows host VM and its disks,
using [Azure retail rates](https://learn.microsoft.com/azure/cost-management-billing/automate/retail-prices-api)
checked December 8, 2026 (no discounts; 730 hours/month for P30 disks):

| Host profile | Running (VM + disks) | Deallocated (disks only) |
|---|---:|---:|
| Default: `E32s_v6`, 1 P30 OS disk + 8 P30 data disks | ~$5.53/hour | ~$1.67/hour |
| `-HighPerformanceStorage`: `E64s_v6`, 1 P30 OS disk + 8 Premium SSD v2 data disks at 10,000 IOPS and 400 MB/s each | ~$9.51/hour | ~$1.79/hour |

These estimates exclude networking, paid Bastion, monitoring, and any Azure Local service
charges. Deallocating the VM stops compute charges, not disk or network charges. Delete the
resource group when the lab is no longer needed. See [cleanup and same-name rebuilds](docs/TROUBLESHOOTING.md#cleanup).

Allow a full day. The December 8, 2026 unattended in-VM rebuild took about 7 hours 50 minutes
on an existing host with ISOs already available, including both nodes' required updates.
Provisioning the outer host and downloading the ISOs are additional. See
[nested disk provisioning](docs/TECHNICAL.md#nested-disk-provisioning) for how to measure the
local storage work.

## Quick Start

Authenticate and select the subscription:

```powershell
az login
az account set --subscription '<subscription-id>'
```

Set the outer VM administrator password and deploy:

```powershell
$env:AZURE_LOCAL_SANDBOX_ADMIN_PASSWORD = '<strong-password>'

./scripts/Deploy.ps1 `
  -Mode Deploy `
  -Location centralus `
  -AzureLocalLocation eastus
```

The deployment installs Hyper-V, creates storage and networking, stages the exact
Git commit through temporary private Azure Storage, and reboots the VM once.

For a new host, add `-HighPerformanceStorage` to double the provisioned data disk limits to
80,000 IOPS and 3,200 MB/s. See the [high-performance setup example](docs/DEPLOYMENT.md#optional-higher-storage-performance).

### Preflight, Validate, and Deploy

These are separate parts of the in-VM workflow:

| Action | When it runs | What it does |
| --- | --- | --- |
| **Preflight** | Automatically at the start of every **Validate** or **Deploy** run | Performs fast prerequisite checks for host readiness, configuration, managed-identity access, Azure Local region support, resource-group access, and a conflicting soft-deleted key vault. It does not build the nested environment. |
| **Validate** | Recommended for the first full in-VM run | Runs preflight, builds and configures the nested environment, registers the nodes with Arc, invokes Azure Local cloud validation, and runs live checks. It stops before Azure Local deployment. |
| **Deploy** | After a successful **Validate** run | Reuses the validated environment and completes Azure Local cloud deployment. If selected on the first run, it automatically performs **Validate** before deployment. |

**Validate** is therefore more than a prerequisite check. Running it separately creates
a review point before the additional 2.5-to-3-hour Azure Local deployment. Command-line
users can run only the prerequisite checks by passing `-PreflightOnly` to
`Invoke-SandboxDeployment.ps1`; see the [deployment guide](docs/DEPLOYMENT.md#command-line-alternative).

After deployment:

1. Connect to `LocalBox-Client` through Azure Bastion using **VM Password** authentication:
   - **Username:** `localadmin` (or `.\localadmin` if Windows requires a local-account prefix), unless you changed `adminUsername` in `infra/main.bicepparam`.
   - **Password:** the value you set in `AZURE_LOCAL_SANDBOX_ADMIN_PASSWORD` before deployment.
   - This is the outer VM's local administrator account, not your Azure sign-in or the nested VM credentials requested by setup.
2. Download the Windows Server 2025 and Azure Local ISOs inside the VM.
3. Double-click **Azure Local Sandbox Setup** on the desktop.
4. Select both ISOs, choose their image indexes, and enter the requested credentials.
   The Windows Server index must be a `(Desktop Experience)` image.
5. Choose **Validate** first.
6. After validation succeeds, launch setup again and choose **Deploy**.

Cloud deployment normally takes 2.5 to 3 hours. Completed stages and verified
images are reused when setup is launched again.

See the [deployment guide](docs/DEPLOYMENT.md) for media requirements, regional
options, command-line setup, and validation commands.

## Project Status

[![repologbook.com](https://repoanalyticsprod4rquhaw.z19.web.core.windows.net/badges/N-oTHIKR4bsdkuh0IUTsHA.svg)](https://repologbook.com/)


## License

Licensed under the [MIT License](LICENSE). Microsoft products, services,
trademarks, operating-system media, and third-party dependencies remain subject
to their respective terms.
