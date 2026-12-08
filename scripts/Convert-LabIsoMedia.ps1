#Requires -Version 5.1
#Requires -RunAsAdministrator
#Requires -Modules Dism, Hyper-V, Storage

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$WindowsServerIsoPath,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$AzureLocalIsoPath,

    [ValidatePattern('^[A-Fa-f0-9]{64}$')]
    [string]$WindowsServerIsoSha256,

    [ValidatePattern('^[A-Fa-f0-9]{64}$')]
    [string]$AzureLocalIsoSha256,

    [ValidateRange(0, 100)]
    [int]$WindowsServerImageIndex = 0,

    [ValidateRange(0, 100)]
    [int]$AzureLocalImageIndex = 0,

    [ValidateRange(127GB, 2TB)]
    [long]$BootDiskSizeBytes = 256GB,

    # A DISM apply that burns no CPU and writes no bytes for this long is hung, not slow.
    [ValidateRange(5, 240)]
    [int]$ApplyStallMinutes = 20,

    [string]$DestinationDirectory = 'V:\VHDs',

    [string]$StateFile = 'C:\AzureLocalSandbox\State\images.json',

    [string]$ListImagesJsonPath = (Join-Path $env:TEMP 'AzureLocalSandboxIsoImages.json'),

    [ValidateSet('WindowsServer', 'AzureLocal')]
    [string]$Worker,

    [string]$WorkerResultPath,

    [ValidatePattern('^[D-Zd-z]$')]
    [string]$EfiDriveLetter,

    [ValidatePattern('^[D-Zd-z]$')]
    [string]$WindowsDriveLetter,

    [switch]$ListImages,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Step {
    param(
        [Parameter(Mandatory)]
        [string]$Message
    )

    Write-Information "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] $Message" -InformationAction Continue
}

function Get-FreeDriveLetter {
    param(
        # Letters already handed out to a sibling conversion worker are not visible as volumes yet.
        [string[]]$Exclude = @()
    )

    $usedDriveLetters = @(Get-Volume | Where-Object DriveLetter | Select-Object -ExpandProperty DriveLetter) +
        @($Exclude | ForEach-Object { [char]$_ })
    foreach ($driveLetter in [char[]](90..70)) {
        if ($driveLetter -notin $usedDriveLetters) {
            return [string]$driveLetter
        }
    }

    throw 'No temporary drive letter is available.'
}

function Get-IsoInstallImage {
    param(
        [Parameter(Mandatory)]
        [string]$IsoPath
    )

    $resolvedIsoPath = (Resolve-Path -LiteralPath $IsoPath).Path
    Write-Step "Mounting $(Split-Path -Leaf $resolvedIsoPath)..."
    $diskImage = Mount-DiskImage -ImagePath $resolvedIsoPath -PassThru
    try {
        $volume = $diskImage | Get-Volume | Where-Object DriveLetter | Select-Object -First 1
        if (-not $volume) {
            throw "Mounted ISO '$resolvedIsoPath' has no accessible volume."
        }

        $sourceRoot = "$($volume.DriveLetter):\sources"
        $installImagePath = @(
            Join-Path $sourceRoot 'install.wim'
            Join-Path $sourceRoot 'install.esd'
        ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $installImagePath) {
            throw "ISO '$resolvedIsoPath' does not contain sources\install.wim or sources\install.esd."
        }

        # Only the -Index form returns Version; the list form omits it and strict mode then throws.
        $images = @(
            Get-WindowsImage -ImagePath $installImagePath | ForEach-Object {
                Get-WindowsImage -ImagePath $installImagePath -Index $_.ImageIndex
            }
        )
        return [pscustomobject]@{
            IsoPath          = $resolvedIsoPath
            InstallImagePath = $installImagePath
            Images           = $images
        }
    }
    catch {
        Dismount-DiskImage -ImagePath $resolvedIsoPath -ErrorAction SilentlyContinue
        throw
    }
}

function Dismount-IsoInstallImage {
    param($InstallImage)

    if ($InstallImage -and $InstallImage.IsoPath) {
        Dismount-DiskImage -ImagePath $InstallImage.IsoPath -ErrorAction SilentlyContinue
    }
}

function Assert-SourceHash {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$ExpectedSha256
    )

    $actualHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    if ($actualHash -ne $ExpectedSha256.ToUpperInvariant()) {
        throw "SHA-256 mismatch for '$Path'. Expected $ExpectedSha256; received $actualHash."
    }

    Write-Step "Verified $(Split-Path -Leaf $Path)."
    return $actualHash
}

function Convert-InstallImageToVhdx {
    param(
        [Parameter(Mandatory)]
        $InstallImage,

        [Parameter(Mandatory)]
        [int]$ImageIndex,

        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [Parameter(Mandatory)]
        [long]$DiskSizeBytes,

        [Parameter(Mandatory)]
        [string]$ExpectedImageNamePattern,

        [Parameter(Mandatory)]
        [int]$StallMinutes,

        [string]$RequestedEfiDriveLetter,

        [string]$RequestedWindowsDriveLetter,

        [switch]$Overwrite
    )

    $selectedImage = @($InstallImage.Images | Where-Object ImageIndex -eq $ImageIndex)
    if ($selectedImage.Count -ne 1) {
        $availableImages = $InstallImage.Images |
            ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" }
        throw "Image index $ImageIndex was not found in '$($InstallImage.IsoPath)'. Available images: $($availableImages -join '; ')"
    }
    if ($selectedImage[0].ImageName -notmatch $ExpectedImageNamePattern) {
        $availableImages = $InstallImage.Images |
            ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" }
        throw "Image index $ImageIndex ('$($selectedImage[0].ImageName)') does not match the required media pattern '$ExpectedImageNamePattern'. Available images: $($availableImages -join '; ')"
    }

    if (Test-Path -LiteralPath $DestinationPath) {
        if (-not $Overwrite) {
            throw "Destination '$DestinationPath' already exists. Use -Force only before nested differencing disks are created."
        }
        Remove-Item -LiteralPath $DestinationPath -Force
    }

    $efiDriveLetter = if ($RequestedEfiDriveLetter) { $RequestedEfiDriveLetter } else { Get-FreeDriveLetter }
    $windowsDriveLetter = $null
    $conversionSucceeded = $false
    $mountedVhd = $null

    try {
        Write-Step "Creating $(Split-Path -Leaf $DestinationPath) and partitioning it..."
        New-VHD -Path $DestinationPath -SizeBytes $DiskSizeBytes -Dynamic -BlockSizeBytes 1MB | Out-Null
        $mountedVhd = Mount-VHD -Path $DestinationPath -Passthru
        $disk = $mountedVhd | Get-Disk | Initialize-Disk -PartitionStyle GPT -PassThru

        $efiPartition = New-Partition `
            -DiskNumber $disk.Number `
            -Size 260MB `
            -DriveLetter $efiDriveLetter `
            -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
        $efiPartition | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false | Out-Null

        New-Partition `
            -DiskNumber $disk.Number `
            -Size 16MB `
            -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null

        $windowsDriveLetter = if ($RequestedWindowsDriveLetter) { $RequestedWindowsDriveLetter } else { Get-FreeDriveLetter -Exclude $efiDriveLetter }
        $windowsPartition = New-Partition `
            -DiskNumber $disk.Number `
            -UseMaximumSize `
            -DriveLetter $windowsDriveLetter `
            -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
        $windowsPartition | Format-Volume `
            -FileSystem NTFS `
            -AllocationUnitSize 4096 `
            -NewFileSystemLabel 'Windows' `
            -Confirm:$false | Out-Null

        # DISM logs sit with the other run logs so they outlive the session that produced them.
        $dismLogDirectory = 'C:\AzureLocalSandbox\Logs'
        if (-not (Test-Path -LiteralPath $dismLogDirectory)) {
            $dismLogDirectory = $env:TEMP
        }
        $dismLogPath = Join-Path $dismLogDirectory "dism-apply-$([IO.Path]::GetFileNameWithoutExtension($DestinationPath)).log"
        Write-Step "Applying image index $ImageIndex ('$($selectedImage[0].ImageName)') with DISM. Expect 10-30 minutes; progress is reported every 5 minutes and logged to $dismLogPath."

        # Redirection is deliberately avoided: capturing DISM's progress output hides it and can block
        # the child process on a full pipe under Windows PowerShell 5.1.
        $dismArguments = '/Apply-Image /ImageFile:"{0}" /Index:{1} /ApplyDir:{2}:\ /LogPath:"{3}"' -f
            $InstallImage.InstallImagePath, $ImageIndex, $windowsDriveLetter, $dismLogPath
        $dismProcess = Start-Process -FilePath 'dism.exe' -ArgumentList $dismArguments -NoNewWindow -PassThru

        # Windows PowerShell 5.1 releases the native handle behind a -PassThru process once the child
        # exits, and ExitCode then reads back as $null. Caching the handle keeps the exit code readable.
        $null = $dismProcess.Handle

        $applyStopwatch = [Diagnostics.Stopwatch]::StartNew()
        $lastProcessorSeconds = -1
        $lastAppliedBytes = -1L
        $lastProgressAt = [datetime]::UtcNow
        $heartbeatAt = [datetime]::UtcNow.AddMinutes(5)
        while (-not $dismProcess.WaitForExit(30000)) {
            $dismProcess.Refresh()
            $processorSeconds = $dismProcess.TotalProcessorTime.TotalSeconds
            $appliedBytes = (Get-Item -LiteralPath $DestinationPath).Length

            if ($processorSeconds -gt $lastProcessorSeconds -or $appliedBytes -gt $lastAppliedBytes) {
                $lastProcessorSeconds = $processorSeconds
                $lastAppliedBytes = $appliedBytes
                $lastProgressAt = [datetime]::UtcNow
            }
            elseif (([datetime]::UtcNow - $lastProgressAt).TotalMinutes -ge $StallMinutes) {
                Stop-Process -Id $dismProcess.Id -Force -ErrorAction SilentlyContinue
                throw "DISM (PID $($dismProcess.Id)) used no CPU and wrote no data for $StallMinutes minutes and was stopped. That is a hang, not slow media: inspect $dismLogPath, then clear any wedged servicing session with 'Get-Process dism, DismHost -ErrorAction SilentlyContinue | Stop-Process -Force' and rerun."
            }

            if ([datetime]::UtcNow -ge $heartbeatAt) {
                Write-Step ('Applying image index {0}: {1:N1} GB written, {2:N0} s CPU, {3} elapsed.' -f
                    $ImageIndex, ($appliedBytes / 1GB), $processorSeconds, $applyStopwatch.Elapsed.ToString('hh\:mm\:ss'))
                $heartbeatAt = [datetime]::UtcNow.AddMinutes(5)
            }
        }
        $applyStopwatch.Stop()

        # The parameterless overload waits for the process to be fully reaped, not just signalled.
        $dismProcess.WaitForExit()
        $dismExitCode = $dismProcess.ExitCode
        if ($dismExitCode -ne 0) {
            $dismLogTail = if (Test-Path -LiteralPath $dismLogPath) {
                (Get-Content -LiteralPath $dismLogPath -Tail 20) -join [Environment]::NewLine
            }
            else {
                'No DISM log was produced.'
            }
            $reportedExitCode = if ($null -eq $dismExitCode) { '<unavailable>' } else { $dismExitCode }
            throw "DISM failed to apply image index ${ImageIndex} (exit code $reportedExitCode). Last log lines from ${dismLogPath}:$([Environment]::NewLine)$dismLogTail"
        }

        Write-Step "Applied image index $ImageIndex in $($applyStopwatch.Elapsed.ToString('hh\:mm\:ss'))."

        # The host's bcdboot is used rather than the one in the freshly applied image: launching
        # bcdboot.exe out of an offline image directory resolves its side-by-side dependencies against
        # the live system root and terminates with 0xC0E90002 before writing any output. The outer host
        # and both supported media are build 26100, so the host copy writes the same boot files.
        $bcdOutput = & "$env:SystemRoot\System32\bcdboot.exe" `
            "${windowsDriveLetter}:\Windows" `
            /s "${efiDriveLetter}:" `
            /f UEFI 2>&1
        $bcdExitCode = $LASTEXITCODE
        if ($bcdExitCode -ne 0) {
            $bcdDetail = ($bcdOutput | Out-String).Trim()
            if (-not $bcdDetail) { $bcdDetail = 'BCDBoot produced no output.' }
            throw "BCDBoot failed with exit code ${bcdExitCode}: $bcdDetail"
        }

        $conversionSucceeded = $true
        Write-Step "Applied boot files to $(Split-Path -Leaf $DestinationPath)."
    }
    finally {
        if ($mountedVhd) {
            Dismount-VHD -Path $DestinationPath -ErrorAction SilentlyContinue
        }
        if (-not $conversionSucceeded) {
            Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Step "Hashing $(Split-Path -Leaf $DestinationPath)..."
    $destinationHash = (Get-FileHash -LiteralPath $DestinationPath -Algorithm SHA256).Hash
    return [pscustomobject]@{
        Path       = $DestinationPath
        Sha256     = $destinationHash
        ImageIndex = $ImageIndex
        ImageName  = $selectedImage[0].ImageName
        Version    = [string]$selectedImage[0].Version
        Result     = 'ConvertedFromIso'
    }
}

$windowsInstallImage = $null
$azureLocalInstallImage = $null

# A worker mounts only its own media. Mounting both would make the first worker to finish dismount the
# ISO the other one is still applying from.
$useWindowsMedia = -not $Worker -or $Worker -eq 'WindowsServer'
$useAzureLocalMedia = -not $Worker -or $Worker -eq 'AzureLocal'

try {
    if ($useWindowsMedia) {
        $windowsInstallImage = Get-IsoInstallImage -IsoPath $WindowsServerIsoPath
    }
    if ($useAzureLocalMedia) {
        $azureLocalInstallImage = Get-IsoInstallImage -IsoPath $AzureLocalIsoPath
    }

    if ($ListImages) {
        $imageList = @(
            $windowsInstallImage.Images | ForEach-Object {
                [pscustomobject]@{
                    Media      = 'WindowsServer'
                    ImageIndex = $_.ImageIndex
                    ImageName  = $_.ImageName
                    Version    = $_.Version
                }
            }
            $azureLocalInstallImage.Images | ForEach-Object {
                [pscustomobject]@{
                    Media      = 'AzureLocal'
                    ImageIndex = $_.ImageIndex
                    ImageName  = $_.ImageName
                    Version    = $_.Version
                }
            }
        )
        $imageList | Format-Table -AutoSize

        # Written to disk rather than returned: Storage-module cmdlets (Mount-DiskImage, etc.) can emit
        # extra objects to the success stream, which would silently corrupt a caller capturing this
        # script's pipeline output instead of reading a file.
        $imageList | ConvertTo-Json | Set-Content -LiteralPath $ListImagesJsonPath -Encoding UTF8
        return
    }

    if (-not $WindowsServerIsoSha256 -or -not $AzureLocalIsoSha256) {
        throw 'Both publisher-provided ISO SHA-256 values are required for conversion.'
    }
    if ($WindowsServerImageIndex -eq 0 -or $AzureLocalImageIndex -eq 0) {
        throw 'Specify both image indexes. Run this script with -ListImages to inspect the media.'
    }

    Write-Step 'Verifying the publisher SHA-256 of both ISOs. Large media takes several minutes...'
    $windowsSourceHash = $null
    $azureLocalSourceHash = $null
    if ($useWindowsMedia) {
        $windowsSourceHash = Assert-SourceHash `
            -Path $windowsInstallImage.IsoPath `
            -ExpectedSha256 $WindowsServerIsoSha256
    }
    if ($useAzureLocalMedia) {
        $azureLocalSourceHash = Assert-SourceHash `
            -Path $azureLocalInstallImage.IsoPath `
            -ExpectedSha256 $AzureLocalIsoSha256
    }

    if ($Force -and (Test-Path -LiteralPath 'C:\AzureLocalSandbox\State\nested-vms.json')) {
        throw 'ISO-derived parent images cannot be replaced after nested differencing disks exist.'
    }

    New-Item -Path $DestinationDirectory -ItemType Directory -Force | Out-Null
    $conversionRequests = @(
        [pscustomobject]@{
            Name             = 'WindowsServer'
            InstallImage     = $windowsInstallImage
            ImageIndex       = $WindowsServerImageIndex
            DestinationPath  = Join-Path $DestinationDirectory 'WindowsServer2025.vhdx'
            ImageNamePattern = 'Windows Server 2025.*\(Desktop Experience\)'
        }
        [pscustomobject]@{
            Name             = 'AzureLocal'
            InstallImage     = $azureLocalInstallImage
            ImageIndex       = $AzureLocalImageIndex
            DestinationPath  = Join-Path $DestinationDirectory 'AzureLocal.vhdx'
            ImageNamePattern = 'Azure Stack HCI|Azure Local'
        }
    )

    if ($Worker) {
        $conversionRequests = @($conversionRequests | Where-Object Name -eq $Worker)
    }

    if ($Worker) {
        $images = @(
            foreach ($request in $conversionRequests) {
                $result = Convert-InstallImageToVhdx `
                    -InstallImage $request.InstallImage `
                    -ImageIndex $request.ImageIndex `
                    -DestinationPath $request.DestinationPath `
                    -DiskSizeBytes $BootDiskSizeBytes `
                    -ExpectedImageNamePattern $request.ImageNamePattern `
                    -StallMinutes $ApplyStallMinutes `
                    -RequestedEfiDriveLetter $EfiDriveLetter `
                    -RequestedWindowsDriveLetter $WindowsDriveLetter `
                    -Overwrite:$Force

                if ($WorkerResultPath) {
                    $result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $WorkerResultPath -Encoding UTF8
                }
                $result
            }
        )
        return
    }

    # Each conversion formats two temporary partitions, so the letters are reserved up front rather than
    # resolved again inside the conversion.
    $reservedDriveLetters = @()
    foreach ($request in $conversionRequests) {
        $requestEfiDriveLetter = Get-FreeDriveLetter -Exclude $reservedDriveLetters
        $reservedDriveLetters += $requestEfiDriveLetter
        $requestWindowsDriveLetter = Get-FreeDriveLetter -Exclude $reservedDriveLetters
        $reservedDriveLetters += $requestWindowsDriveLetter

        $request | Add-Member -NotePropertyName 'EfiDriveLetter' -NotePropertyValue $requestEfiDriveLetter
        $request | Add-Member -NotePropertyName 'WindowsDriveLetter' -NotePropertyValue $requestWindowsDriveLetter
    }

    # Conversions run one at a time in this process. A VHDX mounted from a Start-Job worker, or from a
    # second concurrent conversion, drops into ERROR_VHD_INVALID_STATE (0xC03A001C) about 30 seconds
    # into the DISM apply and takes the apply down with it.
    $images = @(
        foreach ($request in $conversionRequests) {
            Write-Step "Converting $($request.Name) media..."
            Convert-InstallImageToVhdx `
                -InstallImage $request.InstallImage `
                -ImageIndex $request.ImageIndex `
                -DestinationPath $request.DestinationPath `
                -DiskSizeBytes $BootDiskSizeBytes `
                -ExpectedImageNamePattern $request.ImageNamePattern `
                -StallMinutes $ApplyStallMinutes `
                -RequestedEfiDriveLetter $request.EfiDriveLetter `
                -RequestedWindowsDriveLetter $request.WindowsDriveLetter `
                -Overwrite:$Force
        }
    )

    $stateDirectory = Split-Path -Parent $StateFile
    if ($stateDirectory) {
        New-Item -Path $stateDirectory -ItemType Directory -Force | Out-Null
    }
    [ordered]@{
        phase       = 'ImagesVerified'
        updatedAt   = (Get-Date).ToUniversalTime().ToString('o')
        sourceMedia = @(
            @{ Media = 'WindowsServer'; Sha256 = $windowsSourceHash; ImageIndex = $WindowsServerImageIndex }
            @{
                Media       = 'AzureLocal'
                Sha256      = $azureLocalSourceHash
                ImageIndex  = $AzureLocalImageIndex
                IsoFileName = [IO.Path]::GetFileName($AzureLocalIsoPath)
            }
        )
        images      = $images
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StateFile -Encoding UTF8

    $images | Format-Table -AutoSize
}
finally {
    Dismount-IsoInstallImage -InstallImage $windowsInstallImage
    Dismount-IsoInstallImage -InstallImage $azureLocalInstallImage
}