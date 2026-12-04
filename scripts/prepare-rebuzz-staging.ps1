[CmdletBinding()]
param(
    [string]$ArchiveRoot = '',
    [string]$CatalogPath = '',
    [string]$StagingRoot = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($ArchiveRoot)) { $ArchiveRoot = Join-Path $scriptRoot '..\machine-packages' }
if ([string]::IsNullOrWhiteSpace($CatalogPath)) { $CatalogPath = Join-Path $scriptRoot '..\catalog\machines.csv' }
if ([string]::IsNullOrWhiteSpace($StagingRoot)) { $StagingRoot = Join-Path $scriptRoot '..\staging' }

$archiveRootPath = [IO.Path]::GetFullPath($ArchiveRoot)
$stagingRootPath = [IO.Path]::GetFullPath($StagingRoot)
$archiveRootPrefix = $archiveRootPath.TrimEnd('\') + '\'
$stagingRootPrefix = $stagingRootPath.TrimEnd('\') + '\'
$extractRoot = Join-Path $stagingRootPath 'extracted'
$catalog = @(Import-Csv -LiteralPath $CatalogPath)
$uncategorizedMachineIds = @($catalog | Where-Object { [string]::IsNullOrWhiteSpace($_.MachineType) } | Select-Object -ExpandProperty MachineId -Unique)
if ($uncategorizedMachineIds.Count -gt 0) {
    throw "MachineType missing from catalog for MachineId(s): $($uncategorizedMachineIds -join ', ')"
}
$categoryByMachineId = @{}
foreach ($row in $catalog) {
    if (-not [string]::IsNullOrWhiteSpace($row.MachineType)) {
        $categoryByMachineId[$row.MachineId] = $row.MachineType
    }
}

if (-not (Test-Path -LiteralPath $archiveRootPath -PathType Container)) {
    throw "Archive directory not found: $archiveRootPath"
}
if (-not (Test-Path -LiteralPath $CatalogPath -PathType Leaf)) {
    throw "Catalog not found: $CatalogPath"
}

New-Item -ItemType Directory -Path $extractRoot -Force | Out-Null
$catalogByPath = @{}
foreach ($row in $catalog) {
    if (-not $catalogByPath.ContainsKey($row.RelativePath)) {
        $catalogByPath[$row.RelativePath] = $row
    }
}

function Get-PeArchitecture([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5A4D) { return 'Unknown' }
        $stream.Position = 0x3C
        $peOffset = $reader.ReadInt32()
        if ($peOffset -lt 0 -or $peOffset + 6 -gt $stream.Length) { return 'Unknown' }
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) { return 'Unknown' }
        switch ($reader.ReadUInt16()) {
            0x014C { return 'x86' }
            0x8664 { return 'x64' }
            0xAA64 { return 'ARM64' }
            default { return 'Unknown' }
        }
    }
    finally {
        $reader.Dispose()
        $stream.Dispose()
    }
}

$fileRows = [Collections.Generic.List[object]]::new()
$archiveRows = [Collections.Generic.List[object]]::new()
$archives = @(Get-ChildItem -LiteralPath $archiveRootPath -Recurse -File | Where-Object { $_.Extension.ToLowerInvariant() -in @('.zip', '.rar', '.dll') } | Sort-Object FullName)
$sevenZipPath = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
if (-not (Test-Path -LiteralPath $sevenZipPath -PathType Leaf)) {
    $sevenZipCommand = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    $sevenZipPath = if ($sevenZipCommand) { $sevenZipCommand.Source } else { '' }
}

function Add-StagedFileRecord([object]$Metadata, [string]$MachineFolder, [string]$RelativeArchive, [string]$SourcePath, [string]$EntryPath, [long]$SizeBytes) {
    $normalizedEntryPath = $EntryPath.Replace('/', '\')
    $extension = [IO.Path]::GetExtension($normalizedEntryPath).ToLowerInvariant()
    $category = ''
    if ($normalizedEntryPath -match '(?i)(?:^|\\)Effects(?:\\|$)') { $category = 'Effects' }
    elseif ($normalizedEntryPath -match '(?i)(?:^|\\)Generators(?:\\|$)') { $category = 'Generators' }
    elseif ($Metadata -and $categoryByMachineId.ContainsKey($Metadata.MachineId)) { $category = $categoryByMachineId[$Metadata.MachineId] }
    $fileRows.Add([pscustomobject]@{
        MachineId = if ($Metadata) { $Metadata.MachineId } else { '' }
        DownloadId = if ($Metadata) { $Metadata.DownloadId } else { '' }
        MachineName = if ($Metadata) { $Metadata.MachineName } else { $MachineFolder }
        Archive = $RelativeArchive
        EntryPath = $EntryPath.Replace('\', '/')
        StagedPath = [IO.Path]::GetFullPath($SourcePath).Substring($stagingRootPrefix.Length).Replace('\', '/')
        Extension = $extension
        SizeBytes = $SizeBytes
        CategoryHint = $category
        Architecture = if ($extension -eq '.dll') { Get-PeArchitecture $SourcePath } else { '' }
    })
}
$index = 0

foreach ($archive in $archives) {
    $index++
    Write-Progress -Activity 'Preparing RobotPlanet package staging' -Status "$index of $($archives.Count): $($archive.Name)" -PercentComplete (($index / $archives.Count) * 100)
    $relativeArchive = $archive.FullName.Substring($archiveRootPrefix.Length).Replace('\', '/')
    $metadata = $catalogByPath["machine-packages/$relativeArchive"]
    $machineFolder = Split-Path -Leaf (Split-Path -Parent $archive.FullName)
    $destinationRoot = Join-Path $extractRoot (Join-Path $machineFolder ([IO.Path]::GetFileNameWithoutExtension($archive.Name)))
    $resolvedDestinationRoot = [IO.Path]::GetFullPath($destinationRoot)
    $archivePrefix = $resolvedDestinationRoot.TrimEnd('\') + '\'
    $status = 'Extracted'
    $errorMessage = ''
    $entryCount = 0

    try {
        if ($archive.Extension -ieq '.zip') {
            # RobotPlanet's legacy ZIPs may omit the UTF-8 filename flag and
            # store names in the DOS/CP437 code page. OpenRead uses the runtime
            # default, which can turn names such as Argüelles into mojibake.
            $zipFileStream = [IO.File]::OpenRead($archive.FullName)
            $zip = [IO.Compression.ZipArchive]::new(
                $zipFileStream,
                [IO.Compression.ZipArchiveMode]::Read,
                $false,
                [Text.Encoding]::GetEncoding(437)
            )
            try {
                foreach ($entry in $zip.Entries) {
                    if ([string]::IsNullOrWhiteSpace($entry.FullName)) { continue }
                    $entryPath = $entry.FullName.Replace('/', '\')
                    if ($entryPath.StartsWith('\') -or $entryPath -match '^[A-Za-z]:' -or ($entryPath -split '\\' | Where-Object { $_ -eq '..' })) {
                        throw "Unsafe path in archive: $($entry.FullName)"
                    }

                    $target = [IO.Path]::GetFullPath((Join-Path $resolvedDestinationRoot $entryPath))
                    if (-not $target.StartsWith($archivePrefix, [StringComparison]::OrdinalIgnoreCase)) {
                        throw "Archive entry escapes its staging directory: $($entry.FullName)"
                    }
                    if ($entry.FullName.EndsWith('/')) {
                        New-Item -ItemType Directory -Path $target -Force | Out-Null
                        continue
                    }

                    New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                    $inputStream = $entry.Open()
                    $outputStream = [IO.File]::Create($target)
                    try { $inputStream.CopyTo($outputStream) }
                    finally { $outputStream.Dispose(); $inputStream.Dispose() }

                    $entryCount++
                    Add-StagedFileRecord $metadata $machineFolder $relativeArchive $target $entry.FullName $entry.Length
                }
            }
            finally { $zip.Dispose(); $zipFileStream.Dispose() }
        }
        elseif ($archive.Extension -ieq '.rar') {
            if ([string]::IsNullOrWhiteSpace($sevenZipPath)) { throw '7-Zip is required to extract RAR machine packages.' }
            $listing = @(& $sevenZipPath l -slt $archive.FullName 2>&1 | ForEach-Object { [string]$_ })
            if ($LASTEXITCODE -gt 1) { throw "7-Zip could not inspect the RAR package (exit code $LASTEXITCODE)." }
            if ($listing -match '^(Symbolic Link|Hard Link) = .+$') { throw 'RAR package contains a link entry and was not extracted.' }
            $separatorIndex = [Array]::IndexOf($listing, '----------')
            if ($separatorIndex -lt 0) { throw '7-Zip did not return a readable RAR file listing.' }
            $entryPaths = @()
            for ($lineIndex = $separatorIndex + 1; $lineIndex -lt $listing.Count; $lineIndex++) {
                if ($listing[$lineIndex] -match '^Path = (.*)$') { $entryPaths += $Matches[1] }
            }
            foreach ($entryPath in $entryPaths) {
                $normalizedEntryPath = $entryPath.Replace('/', '\')
                if ([string]::IsNullOrWhiteSpace($normalizedEntryPath) -or $normalizedEntryPath.StartsWith('\') -or $normalizedEntryPath -match '^[A-Za-z]:' -or ($normalizedEntryPath -split '\\' | Where-Object { $_ -eq '..' })) {
                    throw "Unsafe path in RAR package: $entryPath"
                }
            }
            New-Item -ItemType Directory -Path $resolvedDestinationRoot -Force | Out-Null
            $null = & $sevenZipPath x -y "-o$resolvedDestinationRoot" $archive.FullName 2>&1
            if ($LASTEXITCODE -gt 1) { throw "7-Zip could not extract the RAR package (exit code $LASTEXITCODE)." }
            $extractedFiles = @(Get-ChildItem -LiteralPath $resolvedDestinationRoot -Recurse -File)
            foreach ($extractedFile in $extractedFiles) {
                $resolvedFile = [IO.Path]::GetFullPath($extractedFile.FullName)
                if (-not $resolvedFile.StartsWith($archivePrefix, [StringComparison]::OrdinalIgnoreCase)) { throw "RAR entry escaped its staging directory: $($extractedFile.FullName)" }
                $entryPath = $resolvedFile.Substring($archivePrefix.Length)
                $entryCount++
                Add-StagedFileRecord $metadata $machineFolder $relativeArchive $resolvedFile $entryPath $extractedFile.Length
            }
        }
        elseif ($archive.Extension -ieq '.dll') {
            New-Item -ItemType Directory -Path $resolvedDestinationRoot -Force | Out-Null
            $target = Join-Path $resolvedDestinationRoot $archive.Name
            Copy-Item -LiteralPath $archive.FullName -Destination $target -Force
            $entryCount = 1
            Add-StagedFileRecord $metadata $machineFolder $relativeArchive $target $archive.Name $archive.Length
        }
    }
    catch {
        $status = 'Failed'
        $errorMessage = $_.Exception.Message
    }

    $archiveRows.Add([pscustomobject]@{
        MachineId = if ($metadata) { $metadata.MachineId } else { '' }
        MachineName = if ($metadata) { $metadata.MachineName } else { $machineFolder }
        Archive = $relativeArchive
        SHA256 = (Get-FileHash -LiteralPath $archive.FullName -Algorithm SHA256).Hash
        EntryCount = $entryCount
        Status = $status
        Error = $errorMessage
    })
}
Write-Progress -Activity 'Preparing RobotPlanet package staging' -Completed

$fileRows | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'file-inventory.csv') -NoTypeInformation -Encoding UTF8
$archiveRows | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'archive-inventory.csv') -NoTypeInformation -Encoding UTF8

$dllRows = @($fileRows | Where-Object Extension -eq '.dll')
$uncategorizedDlls = @($dllRows | Where-Object { [string]::IsNullOrWhiteSpace($_.CategoryHint) })
$failedArchives = @($archiveRows | Where-Object Status -eq 'Failed')
$machineReview = foreach ($group in ($fileRows | Group-Object MachineId)) {
    $machineFiles = @($group.Group)
    $machineDlls = @($machineFiles | Where-Object Extension -eq '.dll')
    $categories = @($machineDlls | Where-Object CategoryHint | Select-Object -ExpandProperty CategoryHint -Unique)
    $architectures = @($machineDlls | Where-Object Architecture | Select-Object -ExpandProperty Architecture -Unique)
    $categoryStatus = if ($categories.Count -eq 1) { $categories[0] } elseif ($categories.Count -gt 1) { 'Mixed' } else { 'Unknown' }
    [pscustomobject]@{
        MachineId = $group.Name
        MachineName = ($machineFiles | Select-Object -First 1 -ExpandProperty MachineName)
        PackageCount = @($machineFiles | Select-Object -ExpandProperty Archive -Unique).Count
        DllCount = $machineDlls.Count
        Category = $categoryStatus
        Architectures = $architectures -join '; '
        DllNames = (@($machineDlls | ForEach-Object { Split-Path -Leaf $_.EntryPath } | Select-Object -Unique) -join '; ')
        NeedsReview = ($categoryStatus -eq 'Unknown' -or $categoryStatus -eq 'Mixed' -or $categoryStatus -in @('Control', 'Waveout') -or $architectures -contains 'Unknown')
    }
}
$machineReview | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'machine-review.csv') -NoTypeInformation -Encoding UTF8
$uncategorizedDlls | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'uncategorized-dlls.csv') -NoTypeInformation -Encoding UTF8
$dllCollisions = foreach ($group in ($dllRows | Group-Object { Split-Path -Leaf $_.EntryPath } | Where-Object Count -gt 1)) {
    [pscustomobject]@{
        FileName = $group.Name
        Occurrences = $group.Count
        MachineIds = (@($group.Group | Select-Object -ExpandProperty MachineId -Unique) -join '; ')
        Architectures = (@($group.Group | Select-Object -ExpandProperty Architecture -Unique) -join '; ')
        Archives = (@($group.Group | Select-Object -ExpandProperty Archive -Unique) -join '; ')
    }
}
$dllCollisions | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'dll-name-collisions.csv') -NoTypeInformation -Encoding UTF8

@(
    '# ReBuzz staging review'
    ''
    'This directory contains a safe extraction of the original RobotPlanet machine packages. The original ZIP files remain unchanged in `../machine-packages`.'
    ''
    '`catalog/machines.csv` is the canonical source for machine types and download metadata. The package builder applies reviewed ReBuzz runtime-type corrections from `catalog/rebuzz-placement-overrides.csv`, then selects the newest archived package per machine and architecture. It records filename alternatives in `package-alternatives.csv`.'
    ''
    'Reports:'
    '- `archive-inventory.csv`: source archive, SHA-256, extracted entry count, and extraction status.'
    '- `file-inventory.csv`: extracted files, source path, DLL architecture, and any category indicated by the package path.'
    '- `machine-review.csv`: per-machine summary and whether category or architecture needs review.'
    '- `uncategorized-dlls.csv`: DLL entries that do not identify their ReBuzz machine category in their path.'
    '- `dll-name-collisions.csv`: repeated DLL basenames across versions or packages.'
) | Set-Content -LiteralPath (Join-Path $stagingRootPath 'README.md') -Encoding UTF8

Write-Host "Archives processed: $($archiveRows.Count)"
Write-Host "Archives failed: $($failedArchives.Count)"
Write-Host "Files staged: $($fileRows.Count)"
Write-Host "DLL files found: $($dllRows.Count)"
Write-Host "DLLs without a folder-based category hint: $($uncategorizedDlls.Count)"
Write-Host "Machine IDs requiring review: $(@($machineReview | Where-Object NeedsReview).Count)"
Write-Host "Repeated DLL basenames: $($dllCollisions.Count)"
Write-Host "Staging directory: $stagingRootPath"
