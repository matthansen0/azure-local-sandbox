# Troubleshooting

Return to the [project overview](../README.md) or the [deployment guide](DEPLOYMENT.md).

## Resume A Failed Run

The workflow is staged and resumable. Correct the reported problem, then launch **Azure Local Sandbox Setup** again or rerun `Invoke-SandboxDeployment.ps1` with the same credentials. Completed stages are skipped.

State markers are stored in:

```text
C:\AzureLocalSandbox\State
```

They are administrative resume markers, not signed security evidence. Final validation queries live Hyper-V and Azure state.

## Logs And State

Inspect state:

```powershell
Get-ChildItem C:\AzureLocalSandbox\State\*.json |
  ForEach-Object { Get-Content $_ -Raw | ConvertFrom-Json }
```

Important logs and checks:

```powershell
Get-Content C:\AzureLocalSandbox\Logs\Bootstrap.log
./scripts/Test-HostReadiness.ps1
Get-AzResourceGroupDeployment -ResourceGroupName 'rg-azure-local-sandbox'
```

## Force A Convergent Stage

Use `-ForceStage` only after understanding the stage boundary:

```powershell
./scripts/Invoke-SandboxDeployment.ps1 `
  -LocalAdministratorCredential $localCredential `
  -DomainAdministratorCredential $domainCredential `
  -LcmCredential $lcmCredential `
  -TargetSolutionVersion '<approved-four-part-version>' `
  -ForceStage ManagementPlane,ArcRegistration
```

Available values:

- `Images`
- `NestedVMs`
- `GuestDisks`
- `LevelOne`
- `ManagementPlane`
- `ArcRegistration`
- `Validation`
- `Deployment`

The orchestrator blocks unsafe image replacement after differencing disks exist and blocks guest-disk specialization after first boot. Rebuild the nested VMs in those cases.

## Common Problems

### ManagementPlane fails with WIN32 9901 creating the AD DNS zone

After promotion, `Get-ADDomain` can succeed before DNS has loaded `DomainDnsZones.<domain>`.
`WIN32 9901` reports that the DNS directory partition is not available to the zone creation
operation. The parent-zone DNS delegation warning during promotion is expected for this isolated
forest; it is not the error that stopped the run.

Current source retries zone creation for up to 10 minutes and accepts a zone created by promotion
in the meantime. Resume with the same credentials and deployment mode; do not force an earlier
stage or rebuild the VMs. If it still fails, run `Get-DnsServerDirectoryPartition` on `JumpstartDC`
and inspect its **DNS Server** event log. A domain that responds on LDAP is not proof that its SOA
and DC locator SRV records are published.

### AD preparation fails because the AD drive does not exist

On a freshly promoted domain controller, the Active Directory module can load before Netlogon has
published the domain locator records. The import prints this warning:

```text
Error initializing default drive: Unable to find a default server with Active Directory Web Services running.
```

Later AD cmdlets can succeed without repairing the missing `AD:` provider drive. The HCI preparation
module then creates the deployment OU and LCM user but fails when it uses `AD:` to grant the OU ACL.
Those two objects do not mean preparation completed.

Current source waits for the SOA and SRV records, reconstructs `AD:` through the local controller,
verifies the domain path, and invokes the convergent preparation module on every incomplete
ManagementPlane attempt. The failed attempt does not write `management-plane.json`, so update the
staged source and rerun `Invoke-SandboxDeployment.ps1` with the same arguments and credentials. It
will skip completed earlier stages and repair ManagementPlane; do not delete the nested VMs or force
an image stage.

### Host readiness fails

Confirm:

- The VM uses Windows Server 2025.
- The selected SKU exposes nested virtualization.
- Host RAM covers the configured topology plus a 16 GiB host reserve, which is 236 GiB for the default profile.
- `V:` provides at least 1.5 TiB of capacity.
- `V:` is formatted NTFS.
- Hyper-V, `InternalSwitch`, `InternalNAT`, and host NAT are present.
- `C:\AzureLocalSandbox\Source` contains the staged scripts and configuration.

### Image conversion stalls at ~94% and DISM stops using CPU

Bootstrap versions before this fix formatted `V:` as ReFS. Every disk this lab creates is a dynamically
expanding or differencing VHDX, and ReFS routes each allocating write through copy-on-write metadata.
Throughput collapses, `vhdmp` logs event 129 (`Reset to device ... was issued`) in the System log, and
the DISM apply deadlocks against the mounted VHDX with no CPU and no disk I/O.

Confirm the filesystem and the resets:

```powershell
Get-Volume -DriveLetter V | Select-Object FileSystem
Get-WinEvent -LogName System -MaxEvents 400 |
  Where-Object { $_.ProviderName -eq 'vhdmp' -and $_.Id -eq 129 }
```

`Test-HostReadiness.ps1` now fails on a ReFS `V:`. Reformat it before converting media. This destroys
every nested VM and parent image on the volume, so only do it on a lab that is being rebuilt:

```powershell
Get-VM | Where-Object State -ne 'Off' | Stop-VM -Force
Get-VM | Remove-VM -Force
Get-ChildItem V:\VHDs -Filter *.vhdx | ForEach-Object { Dismount-VHD -Path $_.FullName -ErrorAction SilentlyContinue }
Format-Volume -DriveLetter V -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel 'NestedVMs' -Confirm:$false
New-Item -Path 'V:\VMs', 'V:\VHDs' -ItemType Directory -Force
Remove-Item C:\AzureLocalSandbox\State\images.json -ErrorAction SilentlyContinue
```

A DISM process wedged by the ReFS timeouts cannot always be killed, because its threads are stuck in a
kernel wait. Reboot `LocalBox-Client` if `Dism.exe` still holds the VHDX after `Stop-Process -Force`.

Rerun:

```powershell
./scripts/Test-HostReadiness.ps1
Get-Content C:\AzureLocalSandbox\State\bootstrap.json
```

### Desktop launcher is missing

Run the guided setup directly from an elevated Windows PowerShell session:

```powershell
Set-Location C:\AzureLocalSandbox\Source
./scripts/Start-SandboxSetup.ps1
```

If the source directory is missing, inspect `Bootstrap.log` and the VM extension status in Azure.

### ISO is rejected

- Ensure the file contains `sources\install.wim` or `sources\install.esd`.
- Run `Convert-LabIsoMedia.ps1 -ListImages` and choose the correct indexes.
- Windows media must match `Windows Server 2025` and must be a `(Desktop Experience)` index. On evaluation media that is usually index 4, not index 3.
- Azure Local media must identify as `Azure Stack HCI` or `Azure Local`.
- Verify the expected SHA-256 before retrying.

### Image conversion sits on "Applying image index"

The apply now prints a progress line every five minutes with the bytes written and the CPU seconds
DISM has consumed. If those numbers keep rising, it is working: expect 10-30 minutes per image.

If Task Manager shows dism.exe with flat CPU *and* flat disk, DISM is hung rather than slow. The
converter stops it after 20 minutes of no progress (`-ApplyStallMinutes` tunes the threshold) and
fails with the log path. Collect evidence and clear the wedged servicing session:

```powershell
Get-Content "$env:TEMP\dism-apply-WindowsServer2025.log" -Tail 60
Get-Process dism, DismHost -ErrorAction SilentlyContinue |
    Select-Object Name, Id, StartTime, TotalProcessorTime
Get-Process dism, DismHost -ErrorAction SilentlyContinue | Stop-Process -Force
Clear-WindowsCorruptMountPoint
```

The last lines of the DISM log identify where it stopped. Runs from before this fix logged to
`C:\Windows\Logs\DISM\dism.log` instead. Rerun the stage afterwards; a partial VHDX is deleted on
failure, so the conversion restarts cleanly.

### Azure Local deployment fails with PrepareKvaTimeoutError

The cloud deployment fails while staging the Arc Resource Bridge:

```text
PrepareKvaTimeoutError: "Appliance Prepare timed out"
az arcappliance prepare hci --config-file ...hci-appliance.yaml
```

`prepare` downloads the appliance images and has a fixed timeout. It expires because every guest
behind `Vm-Router` is limited to roughly `0.01 MB/s`, so the images never finish downloading.

The cause is checksum offload on `Vm-Router`. RRAS NAT rewrites IP and TCP headers, and under nested
virtualisation the offload engines recompute those checksums incorrectly, so translated packets are
discarded upstream. Only *forwarded* traffic is affected, which disguises the fault: the router
itself downloads at full speed while everything behind it stalls, so it looks like a routing,
MTU or vSwitch problem. MTU changes, RRAS restarts and RSC/LSO changes all leave it unchanged.

Confirm it by comparing a guest with the router. `JumpstartDC` is the clearest control, because it
shares the nodes' subnet and default gateway:

```powershell
./scripts/Test-SandboxDeployment.ps1
```

Measured on an affected lab, before and after disabling checksum offload:

| Hop | Before | After |
|---|---|---|
| Host | 40.50 MB/s | 50.13 MB/s |
| `Vm-Router` | 27.70 MB/s | 34.70 MB/s |
| `JumpstartDC` | 0.01 MB/s | 30.25 MB/s |
| `AzLHOST1` | 0.01 MB/s | 22.92 MB/s |
| `AzLHOST2` | 0.01 MB/s | 27.05 MB/s |

`Initialize-ManagementPlane.ps1` now disables checksum offload, LSO and RSC on every `Vm-Router`
interface. On a lab built before this fix, apply it in place and rerun the deployment:

```powershell
$credentials = Import-Clixml -LiteralPath 'C:\AzureLocalSandbox\State\lab-credentials.xml'
Invoke-Command -VMName 'AzLMGMT' -Credential $credentials.Local -ArgumentList $credentials.Local -ScriptBlock {
    param([PSCredential]$Cred)
    Invoke-Command -VMName 'Vm-Router' -Credential $Cred -ScriptBlock {
        foreach ($nic in 'NAT', 'Mgmt', 'Provider', 'VLAN110', 'VLAN200', 'SIMInternet') {
            Disable-NetAdapterChecksumOffload -Name $nic -Confirm:$false -ErrorAction SilentlyContinue
            Disable-NetAdapterLso -Name $nic -Confirm:$false -ErrorAction SilentlyContinue
            Disable-NetAdapterRsc -Name $nic -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}
```

The setting persists across restarts. Note that SMB is a poor probe for this fault: an SMB pull
between guests can report a collapse even when the underlying TCP path is healthy, so measure with
a plain HTTP download or a raw TCP stream.

`Register-AzureLocalNodes.ps1` also retries `Invoke-AzStackHciArcInitialization` up to
`-ArcInitializationAttempts` times, defaulting to 3, when and only when the failure is
`PrepareKvaTimeoutError`. That covers a download that times out for an unrelated transient reason. It is
not a substitute for the offload fix above: if throughput is collapsed, every attempt times out.

### Azure Local provider principal is not found

Register `Microsoft.AzureStackHCI`, then retry, or provide the tenant-specific object ID:

```powershell
./scripts/Deploy.ps1 `
  -Mode Deploy `
  -HciResourceProviderObjectId '<guid>'
```

The resource-provider application ID is `1412d89f-b8a8-4111-b4fd-e82905cbd85d`.

### Public IP creation fails with SubscriptionNotRegisteredForFeature

The `localbox-network` module fails with:

```text
SubscriptionNotRegisteredForFeature ... is not registered for feature
Microsoft.Network/AllowBringYourOwnPublicIpAddress
```

The template requests ordinary Azure-allocated Standard public IPs, so this is a subscription restriction rather than a template problem. `Deploy.ps1 -Mode Deploy` registers that feature during preflight, waits for the `Registered` state, and re-registers `Microsoft.Network` so the flag propagates. Rerun the deployment.

Registration requires subscription-level rights. If preflight reports that it cannot register the feature, have a subscription owner run:

```powershell
az feature register --namespace Microsoft.Network --name AllowBringYourOwnPublicIpAddress
az provider register --namespace Microsoft.Network
```

Passing `deployBastion = false` in `infra/main.bicepparam` is not a workaround. It removes only the Bastion public IP, which the Developer SKU does not create anyway; the NAT Gateway still requires one for outbound access.

### Bastion deployment fails on the Developer SKU

The Developer SKU is offered only in the regions listed in `config/dependencies.psd1`. `Deploy.ps1 -BastionSku Auto` picks Standard elsewhere and retries once with Standard if Azure rejects the Developer SKU. If the region list is stale, deploy with an explicit `-BastionSku Standard` and update the list.

The Developer SKU also allows only one VM session at a time and does not support virtual network peering. Use `-BastionSku Standard` when either limit matters.

### Arc registration cannot read platform updates

If Arc bootstrap returns `AuthorizationFailed` for
`Microsoft.AzureStackHCI/locations/platformUpdates/read`, have a subscription administrator grant
that action to the **system-assigned managed identity of LocalBox-Client**. Use a
[custom role](https://learn.microsoft.com/azure/role-based-access-control/custom-roles)
containing only that action, assigned at subscription scope. If Azure does not accept the
individual preview action in a custom role, use `Microsoft.AzureStackHCI/*/read` to limit reads
to the Azure Local provider. In a dedicated lab subscription, built-in **Reader** at subscription
scope also covers this action but can read other resources. Keep the existing sandbox
resource-group assignments; they are still needed for Azure writes.

Before resuming, retry the exact ARM GET URL from the error as the host identity, not as an
interactive Azure administrator:

```powershell
$context = Get-Content C:\AzureLocalSandbox\State\deployment-context.json -Raw | ConvertFrom-Json
$updateUri = [uri]'<ARM update URL from the error, on one line>'
Disable-AzContextAutosave -Scope Process | Out-Null
Connect-AzAccount -Identity -Tenant $context.tenantId -Subscription $context.subscriptionId -Scope Process | Out-Null
(Invoke-AzRestMethod -Method GET -Path $updateUri.PathAndQuery).StatusCode
```

Wait for HTTP `200` before resuming with the original arguments and credentials. A `403` after
the grant can mean it has not propagated yet. Do not rebuild the VMs, rerun host provisioning,
or force completed stages.

### Arc registration asks to select an update

Older staged scripts omitted `-TargetSolutionVersion` and can pause at Microsoft's interactive
update menu. Choose the same full solution version on both nodes, or cancel only the paused
setup command and rerun it with `-TargetSolutionVersion '<approved-four-part-version>'` and the
original arguments. Completed stages are reused. Do not reboot the host or launch two concurrent
setup commands. Current scripts choose a compatible same-release patch during preflight when
they have the original ISO filename, or require an explicit version before starting deployment.

### Arc registration waits or times out

Check from each Azure Local node:

- DNS resolves the lab domain.
- `management.azure.com`, `login.microsoftonline.com`, `gbl.his.arc.azure.com`, and `aka.ms` are reachable on port 443. The registration script probes all four before it starts onboarding, so a blocked endpoint fails fast instead of part way through a 20 minute run.
- Time is synchronized.
- The node still belongs to `WORKGROUP` before cloud deployment.
- `Invoke-AzStackHciArcInitialization` is available in the Azure Local image.

The registration script prints each node's current Arc status while polling.

### Arc initialization disconnects after a zero-day update

If the last update status was `RebootPending` and PowerShell Direct reported `2100,PSSessionStateBroken`,
the guest may have restarted as part of the update. Microsoft requires
[rerunning Arc initialization after the reboot](https://learn.microsoft.com/azure/azure-local/deploy/deployment-without-azure-arc-gateway?tabs=script).
The current script confirms that the guest rebooted, then resumes it automatically using a
fresh ARM token and the same target version. If recovery stops, check `Get-ArcBootstrapStatus`
inside the guest and rerun the sandbox with the same `-TargetSolutionVersion`. Do not reboot the
outer host, delete the VM, or force any completed stage.

### Cloud validation fails

Review the deterministic `azure-local-validate` deployment in the sandbox resource group. Do not repeatedly rerun validation after Microsoft reports the environment in a deployment-failed state unless the documented recovery procedure requires it.

`Deploy-AzureLocal.ps1 -Mode Deploy` requires a successful validation and the exact same pinned Quickstart template hash.

### The Azure host shut down during cloud deployment

Check the host VM's Azure Activity Log for **Deallocate Virtual Machine** or **Power Off Virtual
Machine**. A passing preflight rules out an enabled standard auto-shutdown schedule only when
it could check the schedule; external automation can still stop the VM. Arrange an uninterrupted
window before continuing. Wait for both nodes to return to **Connected** in Azure Arc.

If Azure offers **Resume deployment**, use it rather than resetting deployment settings. A
subsequent sandbox run with `-Deploy` can wait on that operation or record its successful result
and proceed to final checks. Use `-ResetFailedDeploymentSettings` only when you intend a fresh
submission and have ruled out an Azure resume.

### Key vault name is already in use after deleting the resource group

The key vault name is derived from the subscription ID and resource group name, so it is identical every time you rebuild the same sandbox. Azure always soft-deletes key vaults, so deleting the resource group leaves the old vault reserving that name for its 30 day retention window and the next validation fails to create it.

`Test-DeploymentPreflight.ps1` checks for this at the start of a run, hours before the cloud deployment
stage would hit it, and prints the vault name to purge. `Deploy-AzureLocal.ps1` repeats the check before
submitting. Purge protection is not enabled, so recovery is:

```powershell
az keyvault purge --name <vault-name> --location <azure-location>
```

Passing `-PurgeSoftDeletedKeyVault` to `Invoke-SandboxDeployment.ps1` purges it automatically if
the host identity has permission. Otherwise, ask a subscription administrator to purge it from
outside the lab. Purging is irreversible and only needed to reuse the name before retention
expires. Using a different resource group name avoids the collision.

The managed identity is scoped to the resource group and may not be able to read subscription-level deleted vaults, in which case the preflight check is skipped and Azure reports the conflict during validation instead. Run `az keyvault list-deleted --resource-type vault` from your workstation to confirm.

### Commit has not been pushed

`Deploy.ps1` pins the artifact URLs to the current commit SHA and the host downloads them from GitHub, so the commit must exist on a remote branch. Push the branch, or pass `-BootstrapScriptUri` and `-SourceArchiveUri` to use your own immutable HTTPS artifacts.

### Source archive SHA-256 mismatch on the VM

`Deploy.ps1` hashes the GitHub archive at deployment time and the VM re-verifies it. A mismatch means GitHub regenerated the archive for that commit between the two downloads. Rerun `Deploy.ps1` to recompute the hash.

## Cleanup

Deallocating the VM stops compute charges, but disks, Bastion, and NAT Gateway can still incur
charges. For permanent teardown, delete the dedicated sandbox resource group. This also deletes
the outer VM and all nested VMs. Save any logs you need and run the deletion **from outside
`LocalBox-Client`**, in the correct subscription. If Azure blocks the deletion, check the
resource group and its resources for [deletion locks](https://learn.microsoft.com/azure/azure-local/manage/decommission-azure-local#prerequisites).

```powershell
az group delete --name rg-azure-local-sandbox --yes --no-wait
```

Use your actual resource group name if you overrode the default. `--no-wait` only submits the
request; confirm the resource group is gone in the portal.

- **Key Vault:** No purge is required for permanent teardown. For a same-name rebuild within
  the vault's retention window, see [key vault name conflicts](#key-vault-name-is-already-in-use-after-deleting-the-resource-group).
- **Shared subscription:** Leave external monitoring resources alone. If a custom
  subscription-scoped Arc update read role was created just for this lab, review its assignments
  before removing it. Resource group deletion does not remove that role definition.
- **Keeping the outer VM:** Do not delete the resource group. Remove any temporary encrypted
  credential exports once you no longer need them.
