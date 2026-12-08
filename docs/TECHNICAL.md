# Technical Reference

Return to the [project overview](../README.md), [deployment guide](DEPLOYMENT.md), [stage contract](STAGE-CONTRACT.md), or [troubleshooting](TROUBLESHOOTING.md).

## Architecture

```text
Azure subscription
└── Sandbox resource group
    ├── VNet 172.31.0.0/16
    │   ├── Private host subnet + NAT Gateway
    │   └── Azure Bastion subnet (Basic and Standard SKUs only)
    ├── Log Analytics workspace + data collection rule
    └── LocalBox-Client (Windows Server 2025, Hyper-V)
        ├── AzLHOST1 (Azure Local node)
        ├── AzLHOST2 (Azure Local node)
        └── AzLMGMT (Windows Server 2025, nested Hyper-V)
            ├── JumpstartDC (AD DS, DNS, HCI deployment OU)
            └── Vm-Router (RRAS and NAT)
```

The editable diagram is [azure-local-sandbox-architecture.excalidraw](azure-local-sandbox-architecture.excalidraw).

## Networks

| Layer | Network | Purpose |
| --- | --- | --- |
| Azure VNet | `172.31.0.0/16` | Outer host and Bastion |
| Hyper-V management | `192.168.1.0/24` | Nodes, management VM, router, and domain controller |
| Host NAT | `192.168.128.0/24` | Bootstrap egress for `AzLMGMT` |
| Inner NAT | `192.168.46.0/24` | Egress for management-plane VMs |
| Provider VLAN 12 | `172.16.0.0/24` | Nested provider network |
| Workload VLAN 110 | `10.10.0.0/24` | AKS and workload network |
| Workload VLAN 200 | `192.168.200.0/24` | VM logical network |
| Simulated Internet VLAN 131 | `131.127.0.0/24` | SDN test network |
| Storage VLANs 711/712 | `10.71.1.0/24`, `10.71.2.0/24` | East-west storage traffic |

All outer and nested CIDRs must remain disjoint.

## Automation Stages

1. Deploy the Azure resource group, VNet, NAT Gateway, Bastion, host VM, identity, disks, and monitoring.
2. Install Hyper-V, combine data disks into an NTFS volume, and create host switches.
3. Verify or convert operating-system media.
4. Create `AzLMGMT`, `AzLHOST1`, and `AzLHOST2` with differencing disks.
5. Install offline Windows features and first-boot specialization.
6. Configure level-one networking, storage, and nested Hyper-V.
7. Create and configure `JumpstartDC` and `Vm-Router`.
8. Prepare AD objects and register both Azure Local nodes with Arc.
9. Run the pinned Microsoft Quickstart in `Validate` mode.
10. Run `Deploy` and live validation after review.

## Configuration

[config/lab.psd1](../config/lab.psd1) owns:

- VM sizing and parent disk paths.
- Domain and deployment-user names.
- IP ranges and VLANs.
- Node adapters and storage disks.

Keep:

- Two Azure Local nodes for this profile.
- Adapter names `FABRIC`, `StorageA`, and `StorageB` aligned with cloud intents.
- At least 16 GiB free for the outer host after nested VM allocation.
- WDAC disabled for this unsupported nested lab profile.
- A unique LCM account and OU for each instance.

[config/dependencies.psd1](../config/dependencies.psd1) pins:

- Microsoft Azure Local Quickstart commit and SHA-256.
- Bicep version and binary SHA-256.
- PowerShell module versions.
- Outer host marketplace image coordinates.
- Azure regions that offer the free Azure Bastion Developer SKU.

Dependency updates are explicit maintenance actions followed by local tests and a real Azure `Validate` deployment.

## Runtime Dependencies

There is no runtime import or execution from the retired `microsoft/azure_arc` or `Azure/arc_jumpstart_docs` repositories. They are methodology references only.

Runtime dependencies include:

- Azure Resource Manager, Microsoft Entra ID, Azure Arc, Azure Local, Storage, Key Vault, and Bastion.
- `Invoke-AzStackHciArcInitialization` from the Azure Local OS image.
- Pinned PowerShell Gallery modules.
- Pinned Microsoft Azure Local Quickstart template.
- Azure CLI, Bicep, Git, and PowerShell on the deployment workstation.
- User-supplied licensed Windows Server and Azure Local media.

## Source Artifact Chain

`scripts/Deploy.ps1` requires a clean Git commit that has been pushed. In `Deploy` mode it:

1. Resolves the exact commit and confirms it exists on a remote branch.
2. Builds immutable `raw.githubusercontent.com` and `codeload.github.com` URLs pinned to that commit SHA.
3. Downloads both artifacts and computes their SHA-256 values.
4. Passes the URLs through secure Bicep parameters.
5. Verifies both hashes again on the VM before executing anything.

Custom immutable HTTPS artifact URLs can be supplied instead.

## Identity And Secrets

- `LocalBox-Client` uses a system-assigned managed identity.
- The template grants sandbox-resource-group-scoped permissions. Arc bootstrap's platform update
  lookup is subscription-scoped and [requires a separate read grant](TROUBLESHOOTING.md#arc-registration-cannot-read-platform-updates).
- Arc initialization uses a short-lived ARM token sent through PowerShell Direct.
- Local and LCM passwords are passed to ARM as in-memory `SecureString` parameters.
- State JSON does not contain credential values.
- State files are resume markers, not a security boundary.

## Security And Cost

- The host has no public IP; Bastion is the default ingress.
- The default host region is `centralus`, where Bastion Developer is free. `Deploy.ps1 -BastionSku Auto` falls back to the Standard SKU, its dedicated subnet, and its public IP in regions without Developer.
- NAT Gateway provides explicit outbound access.
- Bootstrap, source archive, media, and Quickstart artifacts are hash-verified.
- The lab uses a 32-vCPU host, 1-TiB OS disk, eight Premium SSDs, Bastion, and NAT Gateway.
- Deallocating the VM does not stop disk, Bastion, or NAT charges.
- Spot pricing is intentionally unsupported.

## Host Storage Sizing

The eight 1-TiB Premium SSDs are P30 disks, each rated 5,000 IOPS and 200 MB/s, so the striped volume
offers roughly 40,000 IOPS and 1,600 MB/s. `Standard_E32s_v6`, the default size, allows 51,200 uncached
IOPS and 1,696 MB/s, so the disks remain the limit and the VM has headroom on both axes. The alternative
`Standard_E32s_v5` allows the same 51,200 IOPS but only 865 MB/s, which would waste about half the
available disk throughput. That is the reason for the default.

`Deploy.ps1 -HighPerformanceStorage` is a host provisioning profile with eight 1-TiB
[Premium SSD v2 disks](https://learn.microsoft.com/azure/virtual-machines/disks-deploy-premium-v2)
and an [E64s_v6 host](https://learn.microsoft.com/azure/virtual-machines/sizes/memory-optimized/esv6-series).
Each data disk is provisioned at 10,000 IOPS / 400 MB/s, for **80,000 IOPS / 3,200 MB/s**
aggregate, double the default. The VM's uncached limits for this disk type are 133,333 IOPS /
3,969 MB/s. The disks and VM use the same availability zone. The wrapper accepts retries against
a matching host and does not convert an existing standard host. These are provisioned limits,
not measured nested-VM performance, and do not speed up work performed by the Azure Local service.

On a fresh host, bootstrap builds `V:` from dedicated data disks. It excludes Windows boot and
system disks even if Storage Spaces advertises unused space on them as poolable. Existing pools are
left unchanged.

Host caching is `ReadOnly` on the default P30 data disks and `ReadWrite` on the OS disk, matching the Azure defaults
and the documented recommendation. Reads that hit the host cache are served from host memory and local
SSD and are not counted against the uncached ceiling above, so `ReadOnly` raises the effective total for
the read-heavy phases such as parent image hashing and differencing disk reads. `ReadWrite` is not used
on the data disks: it only completes a write once it reaches the cache, and Storage Spaces does not
guarantee the flush that would make that safe across a host crash. Caching is unavailable on disks of
4 TiB and larger, which is another reason the lab uses eight smaller disks rather than fewer large ones.
Premium SSD v2 data disks do not support host caching; the high-performance profile leaves OS disk caching unchanged.

### Nested disk provisioning

New guest data and S2D disks are dynamically expanding VHDXs, as used in Microsoft's
[virtual Azure Local deployment guide](https://learn.microsoft.com/en-us/azure/azure-local/deploy/deployment-virtual).
Guest-visible capacities and BitLocker settings are unchanged. Existing VHDXs are reused, not
converted. This avoids preallocating 2.72 TiB for the default topology, which took about 3 hours
38 minutes in one fixed-disk run. Dynamic files still incur allocation overhead on first writes;
the end-to-end savings have not been measured.

On a fresh run, use the deployment transcript to compare `NestedVMs` and later stage durations.
The transcript reports each new data disk's creation time and initial file size. Monitor `V:` free
space and compare VHDX file sizes after disk setup and after cloud deployment:

```powershell
Get-Volume -DriveLetter V | Select-Object Size, SizeRemaining
Get-VM -Name AzLMGMT, AzLHOST1, AzLHOST2 | Get-VMHardDiskDrive |
    Where-Object Path -Match '-(Data|S2D)-\d+\.vhdx$' |
    ForEach-Object { Get-VHD -Path $_.Path } |
    Select-Object Path, VhdType, FileSize, Size
```

On a deployed node, use `Get-VirtualDisk` to check cluster volume provisioning and
`manage-bde -status` to check BitLocker conversion mode. These are separate from the host VHDX type.

## Monitoring Containment

[infra/modules/monitoring.bicep](../infra/modules/monitoring.bicep) creates a Log Analytics workspace, a data collection rule, and the Azure Monitor Agent inside the sandbox resource group and region. The module accepts no workspace parameter, so the host can only ever report to the workspace the deployment owns.

- Ingestion is capped by `logAnalyticsDailyQuotaGb`, which defaults to 5 GB. Log Analytics stops ingesting for the rest of the UTC day once the cap is reached, so the worst-case bill for this workspace is bounded.
- Retention defaults to 30 days, inside the included allowance.
- The rule collects Critical, Error, and Warning events from `System`, `Application`, and two Hyper-V admin channels. It never collects the `Security` channel or Information-level events, which is the combination that makes a nested build expensive to ingest.
- The agent is sequenced behind the bootstrap Custom Script Extension so the two extensions do not provision concurrently.
- Set `deployMonitoring` to `false` to skip the workspace entirely.

A subscription- or management-group-scoped `DeployIfNotExists` policy assignment, or Microsoft Defender for Cloud auto-provisioning, can still attach a second agent and rule that report to a workspace outside this lab. `Deploy.ps1` checks for that after a `Deploy` run and warns when the host carries a data collection rule from another resource group or the legacy `MicrosoftMonitoringAgent` extension. Exempt the sandbox resource group from that assignment to stop it recurring.

This is an educational virtual deployment and is unsupported by Microsoft Support.

## Methodology And Attribution

The implementation is informed by:

- [Azure Jumpstart LocalBox](https://jumpstart.azure.com/azure_jumpstart_localbox)
- [Azure Arc Jumpstart documentation](https://github.com/Azure/arc_jumpstart_docs)
- [Jumpstart implementation](https://github.com/microsoft/azure_arc/tree/main/azure_jumpstart_localbox)
- [Azure Local ARM template deployment](https://learn.microsoft.com/azure/azure-local/deploy/deployment-azure-resource-manager-template)
- [Download Azure Local software](https://learn.microsoft.com/azure/azure-local/deploy/download-23h2-software)
- [Deploy a virtual Azure Local system](https://learn.microsoft.com/azure/azure-local/deploy/deployment-virtual)
- [Maintained Azure Local Quickstart template](https://github.com/Azure/azure-quickstart-templates/tree/master/quickstarts/microsoft.azurestackhci/create-cluster)

This repository is an independent clean-room implementation. It uses supported Microsoft product cmdlets for AD preparation, Arc initialization, and cluster deployment rather than copying the retired LocalBox PowerShell Gallery module.
