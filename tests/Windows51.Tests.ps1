# Evaluated at discovery so the elevation-only test skips instead of failing on a non-elevated dev host.
$isElevatedWindows = $false
if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
    $isElevatedWindows = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe 'Host script execution under Windows PowerShell' -Skip:([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
    }

    It 'runs Test-HostReadiness.ps1 to completion against a simulated ready host' -Skip:(-not $isElevatedWindows) {
        Set-StrictMode -Version Latest

        function Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName)

            switch ($ClassName) {
                'Win32_OperatingSystem' {
                    [pscustomobject]@{ Caption = 'Microsoft Windows Server 2025 Datacenter'; BuildNumber = '26100' }
                }
                'Win32_ComputerSystem' {
                    [pscustomobject]@{ TotalPhysicalMemory = 256GB; HypervisorPresent = $true }
                }
                'Win32_Processor' {
                    # False once the hypervisor owns the CPU, which is why the script also checks HypervisorPresent.
                    [pscustomobject]@{ VirtualizationFirmwareEnabled = $false }
                }
                default { throw "Unexpected CIM class '$ClassName'." }
            }
        }

        function Get-WindowsFeature {
            [CmdletBinding()]
            param([string]$Name)
            [pscustomobject]@{ InstallState = 'Installed' }
        }

        function Get-Service {
            [CmdletBinding()]
            param([string]$Name)
            [pscustomobject]@{ Status = 'Running' }
        }

        function Get-Volume {
            [CmdletBinding()]
            param([char]$DriveLetter)
            [pscustomobject]@{
                FileSystem      = 'NTFS'
                FileSystemLabel = 'NestedVMs'
                Size            = 2045GB
                SizeRemaining   = 643GB
            }
        }

        function Get-VMSwitch {
            [CmdletBinding()]
            param([string]$Name)
            [pscustomobject]@{ SwitchType = 'Internal' }
        }

        function Get-NetNat {
            [CmdletBinding()]
            param([string]$Name)
            [pscustomobject]@{ InternalIPInterfaceAddressPrefix = '192.168.128.0/24' }
        }

        function Get-ItemProperty {
            [CmdletBinding()]
            param([string]$Path, [string]$Name)
            [pscustomobject]@{ NoAutoUpdate = 1 }
        }

        # lab.psd1 is read for real so the memory calculation executes; only fixed host paths are simulated.
        function Test-Path {
            [CmdletBinding()]
            param([string]$LiteralPath)

            if ($LiteralPath -like 'C:\AzureLocalSandbox\*') {
                return $true
            }

            # Answered directly so a servicing restart pending on the test runner cannot fail the run.
            if ($LiteralPath -like 'HKLM:\*') {
                return $false
            }

            return Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
        }

        function Get-Content {
            [CmdletBinding()]
            param([string]$LiteralPath, [switch]$Raw)
            return '{"phase":"HostReady"}'
        }

        { . (Join-Path $repoRoot 'scripts\Test-HostReadiness.ps1') } | Should -Not -Throw
    }

    It 'pools only identifiable non-boot, non-system data disks even if Windows can pool the OS disk' {
        Set-StrictMode -Version Latest
        $bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Bootstrap.ps1'), [ref]$null, [ref]$null
        )
        $poolFunction = $bootstrapAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Get-PoolableDataDisk'
            }, $true)
        . ([scriptblock]::Create($poolFunction.Extent.Text))

        function Get-Disk {
            [pscustomobject]@{ UniqueId = 'boot'; IsBoot = $true; IsSystem = $false }
            [pscustomobject]@{ UniqueId = 'system'; IsBoot = $false; IsSystem = $true }
            [pscustomobject]@{ UniqueId = 'DATA'; IsBoot = $false; IsSystem = $false }
            [pscustomobject]@{ UniqueId = 'in-use'; IsBoot = $false; IsSystem = $false }
            [pscustomobject]@{ UniqueId = ''; IsBoot = $false; IsSystem = $false }
        }

        function Get-PhysicalDisk {
            [pscustomobject]@{ UniqueId = 'boot'; CanPool = $true }
            [pscustomobject]@{ UniqueId = 'system'; CanPool = $true }
            [pscustomobject]@{ UniqueId = 'data'; CanPool = $true }
            [pscustomobject]@{ UniqueId = 'in-use'; CanPool = $false }
            [pscustomobject]@{ UniqueId = 'unidentified'; CanPool = $true }
            [pscustomobject]@{ UniqueId = ''; CanPool = $true }
        }

        $eligibleDisks = @(Get-PoolableDataDisk)
        $eligibleDisks.Count | Should -Be 1
        $eligibleDisks[0].UniqueId | Should -Be 'data'
    }

    It '<Scenario>' -TestCases @(
        @{ Scenario = 'creates a missing nested data disk as dynamic at the requested capacity'; DiskExists = $false }
        @{ Scenario = 'reattaches an existing nested data disk without replacing it'; DiskExists = $true }
    ) {
        param($DiskExists)

        Set-StrictMode -Version Latest
        $nestedVmAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\New-NestedLab.ps1'), [ref]$null, [ref]$null
        )
        $dataDiskFunction = $nestedVmAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Add-LabDataDisk'
            }, $true)
        . ([scriptblock]::Create($dataDiskFunction.Extent.Text))

        $diskPath = 'V:\VMs\AzLHOST1\AzLHOST1-S2D-1.vhdx'
        $calls = @{ Created = $null; Attached = $null }

        function Test-Path { param([string]$LiteralPath) $DiskExists -and $LiteralPath -eq $diskPath }
        function Write-Step { param([string]$Message) }
        function Get-VMHardDiskDrive { param([string]$VMName) }

        function New-VHD {
            param([string]$Path, [long]$SizeBytes, [switch]$Dynamic, [switch]$Fixed)
            $calls.Created = @{ Path = $Path; Size = $SizeBytes; Dynamic = $Dynamic.IsPresent; Fixed = $Fixed.IsPresent }
            [pscustomobject]@{ FileSize = 4MB }
        }

        function Add-VMHardDiskDrive {
            param([string]$VMName, [string]$Path)
            $calls.Attached = @{ VM = $VMName; Path = $Path }
        }

        Add-LabDataDisk -VirtualMachineName AzLHOST1 -Path $diskPath -SizeBytes 170GB

        if ($DiskExists) {
            $calls.Created | Should -BeNullOrEmpty
        }
        else {
            $calls.Created.Path | Should -Be $diskPath
            $calls.Created.Size | Should -Be 170GB
            $calls.Created.Dynamic | Should -BeTrue
            $calls.Created.Fixed | Should -BeFalse
        }
        $calls.Attached.VM | Should -Be 'AzLHOST1'
        $calls.Attached.Path | Should -Be $diskPath
    }

    It 'derives the host memory requirement from the lab topology' {
        Set-StrictMode -Version Latest

        $configuration = Import-PowerShellDataFile (Join-Path $repoRoot 'config\lab.psd1')
        $nestedMemory = (@($configuration.VMs) | ForEach-Object { $_.MemoryStartupBytes } | Measure-Object -Sum).Sum

        $nestedMemory | Should -Be 220GB
    }

    It 'builds install image metadata that includes Version' {
        Set-StrictMode -Version Latest

        # Windows PowerShell 5.1 Join-Path resolves the drive, so the simulated mount point must exist.
        if (-not (Get-PSDrive -Name 'X' -ErrorAction SilentlyContinue)) {
            $null = New-PSDrive -Name 'X' -PSProvider FileSystem -Root $env:TEMP
        }

        $convertScript = Join-Path $repoRoot 'scripts\Convert-LabIsoMedia.ps1'
        $convertAst = [System.Management.Automation.Language.Parser]::ParseFile($convertScript, [ref]$null, [ref]$null)
        $functionAst = $convertAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Get-IsoInstallImage'
            }, $true)
        . ([scriptblock]::Create($functionAst.Extent.Text))

        function Write-Step {
            param([string]$Message)
        }

        function Mount-DiskImage {
            [CmdletBinding()]
            param([string]$ImagePath, [switch]$PassThru)
            [pscustomobject]@{ ImagePath = $ImagePath }
        }

        function Dismount-DiskImage {
            [CmdletBinding()]
            param([string]$ImagePath)
        }

        function Get-Volume {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline)]$InputObject)
            process { [pscustomobject]@{ DriveLetter = 'X' } }
        }

        function Test-Path {
            [CmdletBinding()]
            param([string]$LiteralPath)
            return ($LiteralPath -eq 'X:\sources\install.wim')
        }

        # Mirrors DISM: the list form returns BasicImageInfoObject with no Version, only -Index carries it.
        function Get-WindowsImage {
            [CmdletBinding()]
            param([string]$ImagePath, [int]$Index)

            if ($PSBoundParameters.ContainsKey('Index')) {
                return [pscustomobject]@{
                    ImageIndex = $Index
                    ImageName  = "Edition $Index"
                    Version    = '10.0.26100.1'
                }
            }

            return @(
                [pscustomobject]@{ ImageIndex = 1; ImageName = 'Edition 1' }
                [pscustomobject]@{ ImageIndex = 2; ImageName = 'Edition 2' }
            )
        }

        $installImage = Get-IsoInstallImage -IsoPath (Join-Path $repoRoot 'README.md')

        @($installImage.Images).Count | Should -Be 2
        @($installImage.Images)[0].Version | Should -Not -BeNullOrEmpty
    }

    It 'restarts the router until the RemoteAccess cmdlet is available' {
        Set-StrictMode -Version Latest

        $managementScript = Join-Path $repoRoot 'scripts\Initialize-ManagementPlane.ps1'
        $managementAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $managementScript,
            [ref]$null,
            [ref]$null
        )
        $featureScriptAst = @(
            $managementAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.ScriptBlockAst] -and
                    $node.Extent.Text -match 'Install-WindowsFeature' -and
                    $node.Extent.Text -match 'Get-Command -Name Install-RemoteAccess'
                }, $true) |
                Sort-Object { $_.Extent.Text.Length }
        )[0]
        $featureScript = $featureScriptAst.GetScriptBlock()

        function Invoke-FeatureInstallSimulation {
            param(
                [string]$FeatureRestartNeeded,
                [bool]$RemoteAccessAvailable
            )

            function Install-WindowsFeature {
                [CmdletBinding()]
                param([string[]]$Name, [switch]$IncludeManagementTools)
                [pscustomobject]@{ RestartNeeded = $FeatureRestartNeeded }
            }

            function Get-WindowsFeature {
                [CmdletBinding()]
                param([string]$Name)
                [pscustomobject]@{ InstallState = 'Installed' }
            }

            function Get-Command {
                [CmdletBinding()]
                param([string]$Name)
                if ($RemoteAccessAvailable) {
                    [pscustomobject]@{ Name = $Name }
                }
            }

            & $featureScript
        }

        (Invoke-FeatureInstallSimulation -FeatureRestartNeeded Yes -RemoteAccessAvailable $true).RestartNeeded |
            Should -Be 'Yes'
        (Invoke-FeatureInstallSimulation -FeatureRestartNeeded No -RemoteAccessAvailable $false).RestartNeeded |
            Should -Be 'Yes'
        (Invoke-FeatureInstallSimulation -FeatureRestartNeeded No -RemoteAccessAvailable $true).RestartNeeded |
            Should -Be 'No'
    }

    It 'handles an Arc platform update preflight response of HTTP <StatusCode>' -TestCases @(
        @{ StatusCode = 403; Content = 'AuthorizationFailed: Microsoft.AzureStackHCI/locations/platformUpdates/read' }
        @{ StatusCode = 404; Content = 'The probe version was not found.' }
    ) {
        param($StatusCode, $Content)

        $preflightAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Test-DeploymentPreflight.ps1'), [ref]$null, [ref]$null
        )
        foreach ($functionAst in $preflightAst.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -in @('Add-PreflightCheck', 'Add-ArcPlatformUpdateCheck')
            }, $true)) {
            . ([scriptblock]::Create($functionAst.Extent.Text))
        }

        $results = [System.Collections.Generic.List[object]]::new()
        function Invoke-AzRestMethod {
            param([string]$Method, [string]$Path)
            $Method | Should -Be 'GET'
            $Path | Should -Match '^/subscriptions/test-subscription/providers/Microsoft\.AzureStackHCI/locations/eastus/platformUpdates/[^/?]+\?api-version='
            [pscustomobject]@{ StatusCode = $StatusCode; Content = $Content }
        }

        $warnings = @(Add-ArcPlatformUpdateCheck -SubscriptionId 'test-subscription' -Location 'eastus' 3>&1)
        if ($StatusCode -eq 403) {
            $results.Count | Should -Be 1
            $results[0].Passed | Should -BeFalse
            $results[0].Detail | Should -Match 'platformUpdates/read.*?/subscriptions/test-subscription'
        }
        else {
            $results.Count | Should -Be 0
            $warnings | Should -Match 'does not verify'
        }
    }

    It 'uses only zones that the subscription can deploy the high-performance SKUs in' {
        Set-StrictMode -Version Latest
        $deployAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Deploy.ps1'), [ref]$null, [ref]$null
        )
        $zoneFunction = $deployAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-AvailableSkuZone'
        }
        $zoneFunction | Should -Not -BeNullOrEmpty
        . ([scriptblock]::Create($zoneFunction.Extent.Text))

        $sku = ConvertFrom-Json '{"locationInfo":[{"location":"centralus","zones":["1","2","3"]}],"restrictions":[{"type":"Zone","restrictionInfo":{"locations":["centralus"],"zones":["1"]}},{"type":"Zone","restrictionInfo":{"locations":["eastus"],"zones":["2"]}}]}'
        $zones = @(Get-AvailableSkuZone -Sku $sku -Region centralus)
        ($zones -join ',') | Should -Be '2,3'

        $sku.restrictions += ConvertFrom-Json '{"type":"Location","restrictionInfo":{"locations":["centralus"]}}'
        @(Get-AvailableSkuZone -Sku $sku -Region centralus).Count | Should -Be 0
    }

    It 'handles high-performance host provisioning for <Scenario>' -TestCases @(
        @{ Scenario = 'a new host'; VmSize = $null; DiskIops = 10000; ExpectedZone = '2'; ExpectedImage = '2030.02.01'; ExpectedError = $null }
        @{ Scenario = 'a retry against a matching host'; VmSize = 'Standard_E64s_v6'; DiskIops = 10000; ExpectedZone = '3'; ExpectedImage = '2030.01.01'; ExpectedError = $null }
        @{ Scenario = 'a standard host'; VmSize = 'Standard_E32s_v6'; DiskIops = 10000; ExpectedError = '*cannot convert*Expected a zonal*' }
        @{ Scenario = 'a disk with different provisioned IOPS'; VmSize = 'Standard_E64s_v6'; DiskIops = 5000; ExpectedError = '*Disk at LUN 0 does not match*' }
    ) {
        param($VmSize, $DiskIops, $ExpectedZone, $ExpectedImage, $ExpectedError)

        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        $deployAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Deploy.ps1'), [ref]$null, [ref]$null
        )
        $statements = $deployAst.EndBlock.Statements
        foreach ($helper in $statements | Where-Object {
                $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $_.Name -in @('Get-AvailableSkuZone', 'Get-ExistingHighPerformanceHost')
            }) {
            . ([scriptblock]::Create($helper.Extent.Text))
        }
        $start = ($statements | Where-Object { $_.Extent.Text -like '$env:AZURE_LOCAL_SANDBOX_SOURCE_URI = *' }).Extent.EndOffset
        $end = ($statements | Where-Object { $_.Extent.Text -like '$env:AZURE_LOCAL_SANDBOX_HOST_IMAGE_VERSION = *' }).Extent.StartOffset
        $selectStorage = [scriptblock]::Create($deployAst.Extent.Text.Substring($start, $end - $start))

        $Location = 'centralus'
        $ResourceGroupName = 'rg-test'
        $selectedVmSize = 'Standard_E64s_v6'
        $HighPerformanceStorage = $true
        $HostImageVersion = ''
        $dependencies = @{ OuterHostImage = @{ Publisher = 'test'; Offer = 'test'; Sku = 'test' } }
        $computeScope = '/subscriptions/test/resourceGroups/rg-test/providers/Microsoft.Compute'
        $diskCalls = [System.Collections.Generic.List[string]]::new()

        function Write-Step { param([string]$Message) }
        function Invoke-AzureCli {
            param([string[]]$Arguments, [switch]$ParseJson)

            switch ($Arguments[0..1] -join ' ') {
                'group exists' { $true }
                'vm list' {
                    if ($VmSize) {
                        [pscustomobject]@{
                            name         = 'LocalBox-Client'
                            id           = "$computeScope/virtualMachines/LocalBox-Client"
                            size         = $VmSize
                            location     = $Location
                            zone         = '3'
                            imageVersion = '2030.01.01'
                            dataDisks    = @(0..7 | ForEach-Object {
                                [pscustomobject]@{ lun = $_; id = "$computeScope/disks/LocalBox-Client-performance-data-$_"; caching = 'None' }
                            })
                        }
                    }
                }
                'rest --method' {
                    $url = $Arguments[$Arguments.IndexOf('--url') + 1]
                    $url | Should -Match "^$computeScope/disks/LocalBox-Client-performance-data-[0-7]\?api-version="
                    $diskCalls.Add($url)
                    [pscustomobject]@{ sku = 'PremiumV2_LRS'; location = $Location; zone = '3'; size = 1024; iops = $DiskIops; throughput = 400 }
                }
                'vm list-skus' {
                    if ($VmSize) { throw 'A retry must not try to select a new zone.' }
                    $isVmSku = $Arguments -contains 'virtualMachines'
                    [pscustomobject]@{
                        name         = if ($isVmSku) { $selectedVmSize } else { 'PremiumV2_LRS' }
                        locationInfo = @([pscustomobject]@{ location = $Location; zones = if ($isVmSku) { @('1', '2') } else { @('2', '3') } })
                        restrictions = @()
                    }
                }
                'vm image' {
                    if ($VmSize) { throw 'A retry must not try to select a new image.' }
                    '2030.02.01'
                }
                default { throw "Unexpected Azure CLI call: $Arguments" }
            }
        }

        if ($ExpectedError) {
            { . $selectStorage } | Should -Throw -ExpectedMessage $ExpectedError
        }
        else {
            . $selectStorage
            $storageZoneArgument | Should -Be "storageAvailabilityZone=$ExpectedZone"
            $HostImageVersion | Should -Be $ExpectedImage
            if ($VmSize) {
                $diskCalls.Count | Should -Be 8
                ($diskCalls | Sort-Object -Unique).Count | Should -Be 8
            }
        }
    }

    It 'fails preflight when Azure native auto-shutdown is enabled' {
        $preflightAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Test-DeploymentPreflight.ps1'), [ref]$null, [ref]$null
        )
        foreach ($functionAst in $preflightAst.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -in @('Add-PreflightCheck', 'Add-HostAutoShutdownCheck')
            }, $true)) {
            . ([scriptblock]::Create($functionAst.Extent.Text))
        }

        $results = [System.Collections.Generic.List[object]]::new()
        function Invoke-RestMethod {
            param([switch]$UseBasicParsing, [hashtable]$Headers, [int]$TimeoutSec, [string]$Uri)
            [pscustomobject]@{ subscriptionId = 'test-subscription'; resourceGroupName = 'rg-test'; name = 'LocalBox-Client' }
        }
        function Invoke-AzRestMethod {
            [CmdletBinding()]
            param([string]$Method, [string]$Path)
            $Path | Should -Match '/schedules/shutdown-computevm-LocalBox-Client\?'
            [pscustomobject]@{ StatusCode = 200; Content = '{"properties":{"status":"Enabled"}}' }
        }

        Add-HostAutoShutdownCheck -SubscriptionId 'test-subscription' -ResourceGroupName 'rg-test'
        $results.Count | Should -Be 1
        $results[0].Passed | Should -BeFalse
        $results[0].Detail | Should -Match 'Enabled'
    }

    It 'selects a compatible same-release Arc patch or fails when none is available (<Scenario>)' -TestCases @(
        @{ Scenario = 'multiple release and patch options'; HasEligible = $true }
        @{ Scenario = 'only a downgrade and a newer release'; HasEligible = $false }
    ) {
        param([bool]$HasEligible)

        Set-StrictMode -Version Latest
        $preflightAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Test-DeploymentPreflight.ps1'), [ref]$null, [ref]$null
        )
        $resolverAst = $preflightAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Resolve-ArcSolutionVersion'
            }, $true)
        . ([scriptblock]::Create($resolverAst.Extent.Text))

        function Invoke-AzRestMethod {
            param([string]$Method, [string]$Path)

            $Method | Should -Be 'GET'
            $Path | Should -Match '/locations/eastus/platformUpdates/12\.2610\.1004\.0\?.*platform-version=12\.2610\.0\.3098$'
            $updates = @(
                @{ validatedSolutionRecipeVersion = '12.2611.1004.10'; platformVersion = '12.2611.0.3028' }
                @{ validatedSolutionRecipeVersion = '12.2610.1004.999'; platformVersion = '12.2610.0.3000' }
                if ($HasEligible) {
                    @{ validatedSolutionRecipeVersion = '12.2610.1004.57'; platformVersion = '12.2610.0.3116' }
                    @{ validatedSolutionRecipeVersion = '12.2610.1004.100'; platformVersion = '12.2610.0.3150' }
                }
            )
            [pscustomobject]@{
                StatusCode = 200
                Content    = @{ properties = @{ platformUpdateDetails = $updates } } | ConvertTo-Json -Depth 5 -Compress
            }
        }

        $parameters = @{
            IsoFileName      = 'AzureLocal24H2.26100.32230.LCM.12.2610.0.3098.x64.en-us.iso'
            CatalogBaselines = @{ '12.2610' = '12.2610.1004.0' }
            SubscriptionId   = 'test-subscription'
            Location         = 'eastus'
        }
        if ($HasEligible) {
            Resolve-ArcSolutionVersion @parameters | Should -Be '12.2610.1004.100'
        }
        else {
            { Resolve-ArcSolutionVersion @parameters } | Should -Throw -ExpectedMessage '*no eligible*12.2610.0.3098*'
        }
    }

    It 'handles an Arc initialization transport failure when <Scenario>' -TestCases @(
        @{ Scenario = 'the guest reboots'; Code = 2100; Message = 'Simulated transport failure'; Rebooted = $true; ExpectedError = $null }
        @{ Scenario = 'the socket closes without a confirmed reboot'; Code = 0; Message = 'The Hyper-V socket target process has ended.'; Rebooted = $false; ExpectedError = '*could not confirm a guest reboot*' }
        @{ Scenario = 'a different transport failure occurs'; Code = 0; Message = 'Simulated transport failure'; Rebooted = $true; ExpectedError = '*Simulated transport failure*' }
    ) {
        param([int]$Code, [string]$Message, [bool]$Rebooted, [string]$ExpectedError)

        Set-StrictMode -Version Latest
        $registrationAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Register-AzureLocalNodes.ps1'), [ref]$null, [ref]$null
        )
        foreach ($helper in $registrationAst.EndBlock.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $_.Name -in @('Wait-ArcNodeRestart', 'Receive-ArcInitializationJob')
            }) {
            . ([scriptblock]::Create($helper.Extent.Text))
        }
        $registrationLoop = $registrationAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.ForStatementAst] -and
                $node.Condition.Extent.Text -match 'ArcInitializationAttempts'
            }, $true)

        $state = @{ Queries = 0; Tokens = 0; Sleeps = 0; Arguments = [System.Collections.Generic.List[object]]::new() }
        $started = [datetime]'2026-01-01T00:00:00Z'
        $nodeConfiguration = @{ Name = 'AzLHOST1' }
        $LocalAdministratorCredential = [PSCredential]::new('Administrator', [securestring]::new())
        $context = @{ azureLocation = 'eastus' }
        $accountId = 'simulated-identity'
        $solutionVersion = '12.2610.1004.57'
        $ArcInitializationAttempts = 1
        $rebootCount = 0
        $initializationResult = $null

        function Get-Date {
            if ($Rebooted) { return $started.AddSeconds(10 * $state.Sleeps) }
            return $started.AddMinutes(15 * $state.Sleeps)
        }
        function Start-Sleep { param([int]$Seconds) $state.Sleeps++ }
        function Write-Step { param([string]$Message) }
        function Get-ArcNodeBootTime {
            param([string]$VirtualMachineName, [PSCredential]$Credential, [switch]$RequireBootstrapService)
            $state.Queries++
            if ($Rebooted -and $state.Queries -eq 2) {
                throw [System.Management.Automation.Remoting.PSRemotingDataStructureException]::new('Guest is still booting.')
            }
            if ($Rebooted -and $state.Queries -eq 3 -and $RequireBootstrapService) { return }
            if ($Rebooted -and $state.Queries -ge 3) { return $started.AddMinutes(1) }
            return $started
        }
        function Get-AzAccessToken {
            param([string]$ResourceUrl)
            $state.Tokens++
            @{ Token = "test-token-$($state.Tokens)" }
        }
        function ConvertFrom-SecureToken { param([string]$Token) $Token }
        function Invoke-Command {
            [CmdletBinding()]
            param([string]$VMName, [PSCredential]$Credential, [object[]]$ArgumentList, [scriptblock]$ScriptBlock, [switch]$AsJob)
            if (-not $AsJob) { throw 'Expected an asynchronous initialization.' }
            $state.Arguments.Add($ArgumentList)
            return $testJob
        }
        function Remove-Job { param($Job, [switch]$Force) }
        function Receive-Job {
            [CmdletBinding()]
            param([System.Management.Automation.Job]$Job)
            if ($state.Arguments.Count -eq 1) {
                $exception = [System.Management.Automation.Remoting.PSRemotingTransportException]::new($Message)
                $exception.ErrorCode = $Code
                $record = [System.Management.Automation.ErrorRecord]::new($exception, "$Code,PSSessionStateBroken", 'OpenError', $nodeConfiguration.Name)
                $PSCmdlet.ThrowTerminatingError($record)
            }
            Microsoft.PowerShell.Core\Receive-Job -Job $Job -ErrorAction Stop
        }

        $runInitialization = [scriptblock]::Create($registrationLoop.Extent.Text)
        $testJob = Start-Job -ScriptBlock { 'guest bootstrap output' }
        try {
            (Wait-Job -Job $testJob -Timeout 30).State | Should -Be 'Completed'
            if ($ExpectedError) {
                { & $runInitialization } | Should -Throw -ExpectedMessage $ExpectedError
                $state.Tokens | Should -Be 1
                $state.Arguments.Count | Should -Be 1
            }
            else {
                (& $runInitialization) | Should -Be 'guest bootstrap output'
                $state.Arguments.Count | Should -Be 2
                $state.Sleeps | Should -Be 2
                $state.Arguments[0][1] | Should -Be 'test-token-1'
                $state.Arguments[1][1] | Should -Be 'test-token-2'
                $state.Arguments[1][3] | Should -Be $state.Arguments[0][3]
            }
        }
        finally {
            Microsoft.PowerShell.Core\Remove-Job -Job $testJob -Force
        }
    }

    It 'guards cloud retries and adopts a reported success (<Scenario>)' -TestCases @(
        @{ Scenario = 'the portal is resuming'; Provisioning = 'Provisioning'; Reported = 'InProgress'; Expected = 'Wait' }
        @{ Scenario = 'the portal already completed'; Provisioning = 'Succeeded'; Reported = 'Success'; Expected = 'Reuse' }
        @{ Scenario = 'the previous operation failed'; Provisioning = 'Failed'; Reported = 'Cancelled'; Expected = 'Blocked' }
    ) {
        param([string]$Provisioning, [string]$Reported, [string]$Expected)

        $cloudAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Deploy-AzureLocal.ps1'), [ref]$null, [ref]$null
        )
        $actionFunction = $cloudAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Get-CloudDeploymentAction'
            }, $true)
        . ([scriptblock]::Create($actionFunction.Extent.Text))

        $nodes = @('/machines/host1', '/machines/host2')
        $settings = @{
            provisioningState  = $Provisioning
            deploymentMode     = 'Deploy'
            arcNodeResourceIds = @($nodes[1], $nodes[0])
            reportedProperties = @{ deploymentStatus = @{ status = $Reported } }
        }
        if ($Expected -eq 'Blocked') {
            { Get-CloudDeploymentAction -Settings $settings -Mode Deploy -NodeIds $nodes } |
                Should -Throw -ExpectedMessage '*Use Resume deployment in Azure*'
            Get-CloudDeploymentAction -Settings $settings -Mode Deploy -NodeIds $nodes -AllowReset |
                Should -Be 'Reset'
        }
        else {
            Get-CloudDeploymentAction -Settings $settings -Mode Deploy -NodeIds $nodes | Should -Be $Expected
            { Get-CloudDeploymentAction -Settings $settings -Mode Deploy -NodeIds @('/machines/another1', '/machines/another2') } |
                Should -Throw -ExpectedMessage '*different set of Arc nodes*'
        }
    }

    It 'handles DNS zone startup when <Scenario>' -TestCases @(
        @{ Scenario = 'the partition becomes ready'; FailureCode = 9901; FailedAttempts = 1; ZoneAppears = $false; ExpectedAttempts = 2; ExpectedRefresh = 1; ExpectedError = $null }
        @{ Scenario = 'promotion creates the zone concurrently'; FailureCode = 9609; FailedAttempts = 1; ZoneAppears = $true; ExpectedAttempts = 1; ExpectedRefresh = 0; ExpectedError = $null }
        @{ Scenario = 'the partition remains unavailable'; FailureCode = 9901; FailedAttempts = 100; ZoneAppears = $false; ExpectedAttempts = 41; ExpectedRefresh = 0; ExpectedError = '*Check ''DomainDnsZones.jumpstart.local''*WIN32 9901*' }
        @{ Scenario = 'zone creation fails with access denied'; FailureCode = 5; FailedAttempts = 1; ZoneAppears = $false; ExpectedAttempts = 1; ExpectedRefresh = 0; ExpectedError = 'Simulated DNS error 5.' }
    ) {
        param($FailureCode, $FailedAttempts, $ZoneAppears, $ExpectedAttempts, $ExpectedRefresh, $ExpectedError)

        Set-StrictMode -Version Latest
        $managementAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $repoRoot 'scripts\Initialize-ManagementPlane.ps1'),
            [ref]$null,
            [ref]$null
        )
        $zoneFunctionAst = $managementAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Initialize-DomainDnsZone'
            }, $true)
        . ([scriptblock]::Create($zoneFunctionAst.Extent.Text))

        $state = @{ Attempts = 0; ElapsedSeconds = 0; NetlogonRestarts = 0; Registrations = 0 }
        $started = [datetime]'2026-01-01T00:00:00Z'

        function Get-Date { $started.AddSeconds($state.ElapsedSeconds) }
        function Start-Sleep { param([int]$Seconds) $state.ElapsedSeconds += $Seconds }
        function Write-Warning { param([string]$Message) }

        function Get-DnsServerZone {
            [CmdletBinding()]
            param()

            if ($ZoneAppears -and $state.Attempts -gt 0) {
                [pscustomobject]@{ ZoneName = 'jumpstart.local' }
            }
        }

        function Add-DnsServerPrimaryZone {
            [CmdletBinding()]
            param([string]$Name, [string]$ReplicationScope, [string]$DynamicUpdate)

            if ($Name -ne 'jumpstart.local' -or $ReplicationScope -ne 'Domain' -or $DynamicUpdate -ne 'Secure') {
                throw 'Expected a secure, domain-replicated zone.'
            }
            $state.Attempts++
            if ($state.Attempts -le $FailedAttempts) {
                $exception = [InvalidOperationException]::new("Simulated DNS error $FailureCode.")
                $errorRecord = [System.Management.Automation.ErrorRecord]::new(
                    $exception, "WIN32 $FailureCode", 'NotSpecified', $Name
                )
                $PSCmdlet.ThrowTerminatingError($errorRecord)
            }
        }

        function Restart-Service {
            param([string]$Name, [switch]$Force)
            if ($Name -eq 'Netlogon' -and $Force) { $state.NetlogonRestarts++ }
        }
        function Register-DnsClient { $state.Registrations++ }

        if ($ExpectedError) {
            { Initialize-DomainDnsZone -DomainName 'jumpstart.local' } | Should -Throw -ExpectedMessage $ExpectedError
        }
        else {
            Initialize-DomainDnsZone -DomainName 'jumpstart.local'
        }
        $state.Attempts | Should -Be $ExpectedAttempts
        $state.NetlogonRestarts | Should -Be $ExpectedRefresh
        $state.Registrations | Should -Be $ExpectedRefresh
    }

    It 'recreates a missing AD provider drive through the local domain controller' {
        Set-StrictMode -Version Latest

        $managementScript = Join-Path $repoRoot 'scripts\Initialize-ManagementPlane.ps1'
        $managementAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $managementScript,
            [ref]$null,
            [ref]$null
        )
        $providerFunctionAst = $managementAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Wait-ActiveDirectoryProviderDrive'
            }, $true)
        $providerFunctionAst | Should -Not -BeNullOrEmpty
        . ([scriptblock]::Create($providerFunctionAst.Extent.Text))

        $simulationResult = & {
            $state = [ordered]@{
                DriveExists  = $false
                NewDrive     = $null
                RequestedPath = $null
            }

            function Get-PSDrive {
                [CmdletBinding()]
                param([string]$Name)

                if ($state.DriveExists) {
                    return [pscustomobject]@{ Name = $Name }
                }
            }

            function New-PSDrive {
                [CmdletBinding()]
                param(
                    [string]$Name,
                    [string]$PSProvider,
                    [string]$Root,
                    [string]$Server,
                    [string]$Scope
                )

                $state.NewDrive = [pscustomobject]@{
                    Name       = $Name
                    PSProvider = $PSProvider
                    Root       = $Root
                    Server     = $Server
                    Scope      = $Scope
                }
                $state.DriveExists = $true
                return [pscustomobject]@{ Name = $Name }
            }

            function Get-Item {
                [CmdletBinding()]
                param([string]$LiteralPath)

                if (-not $state.DriveExists) {
                    throw 'The simulated AD: drive does not exist.'
                }
                $state.RequestedPath = $LiteralPath
                return [pscustomobject]@{ DistinguishedName = 'DC=jumpstart,DC=local' }
            }

            Wait-ActiveDirectoryProviderDrive `
                -Server 'JumpstartDC' `
                -DomainDistinguishedName 'DC=jumpstart,DC=local' `
                -TimeoutMinutes 1

            return [pscustomobject]@{
                NewDrive      = $state.NewDrive
                RequestedPath = $state.RequestedPath
            }
        }

        $simulationResult.NewDrive.Name | Should -Be 'AD'
        $simulationResult.NewDrive.PSProvider | Should -Be 'ActiveDirectory'
        $simulationResult.NewDrive.Root | Should -Be '//RootDSE/'
        $simulationResult.NewDrive.Server | Should -Be 'JumpstartDC'
        $simulationResult.NewDrive.Scope | Should -Be 'Global'
        $simulationResult.RequestedPath | Should -Be 'AD:\DC=jumpstart,DC=local'
    }
}
