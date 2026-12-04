[CmdletBinding()]
param(
    [string]$StagingRoot = '',
    [string]$CatalogPath = ''
)

$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($StagingRoot)) { $StagingRoot = Join-Path $scriptRoot '..\staging' }
if ([string]::IsNullOrWhiteSpace($CatalogPath)) { $CatalogPath = Join-Path $scriptRoot '..\catalog\machines.csv' }

$stagingRootPath = [IO.Path]::GetFullPath($StagingRoot)
$inventoryPath = Join-Path $stagingRootPath 'file-inventory.csv'
$extractedRoot = Join-Path $stagingRootPath 'extracted'
$packageRoot = Join-Path $stagingRootPath 'rebuzz-install-package'
$zipPath = Join-Path $stagingRootPath 'RobotPlanet-ReBuzz-Machines.zip'
$placementOverridesPath = Join-Path $scriptRoot '..\catalog\rebuzz-placement-overrides.csv'

foreach ($required in @($inventoryPath, $CatalogPath, $placementOverridesPath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "Required input not found: $required" }
}
if (-not (Test-Path -LiteralPath $extractedRoot -PathType Container)) { throw "Staged files not found: $extractedRoot" }

$stagePrefix = $stagingRootPath.TrimEnd('\') + '\'
foreach ($path in @($packageRoot, $zipPath)) {
    $resolved = [IO.Path]::GetFullPath($path)
    if (-not $resolved.StartsWith($stagePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Output path must remain inside staging: $resolved"
    }
}

$catalogByArchive = @{}
$typeByMachine = @{}
$catalog = @(Import-Csv -LiteralPath $CatalogPath)
$uncategorizedMachineIds = @($catalog | Where-Object { [string]::IsNullOrWhiteSpace($_.MachineType) } | Select-Object -ExpandProperty MachineId -Unique)
if ($uncategorizedMachineIds.Count -gt 0) {
    throw "MachineType missing from catalog for MachineId(s): $($uncategorizedMachineIds -join ', ')"
}
foreach ($row in $catalog) {
    $key = $row.RelativePath.Replace('\', '/')
    $catalogByArchive[$key] = $row
    if (-not [string]::IsNullOrWhiteSpace($row.MachineType)) {
        $typeByMachine[$row.MachineId] = $row.MachineType
    }
}
$placementOverrides = @(Import-Csv -LiteralPath $placementOverridesPath)
$seenOverrideIds = @{}
foreach ($override in $placementOverrides) {
    if ([string]::IsNullOrWhiteSpace($override.MachineId) -or $override.MachineType -notin @('Effect', 'Generator', 'Waveout', 'Utility', 'Control')) {
        throw "Invalid ReBuzz placement override for MachineId '$($override.MachineId)' with type '$($override.MachineType)'"
    }
    if ($seenOverrideIds.ContainsKey($override.MachineId)) { throw "Duplicate ReBuzz placement override for MachineId $($override.MachineId)" }
    if (-not $typeByMachine.ContainsKey($override.MachineId)) { throw "ReBuzz placement override references unknown MachineId $($override.MachineId)" }
    $seenOverrideIds[$override.MachineId] = $true
    $typeByMachine[$override.MachineId] = $override.MachineType
}
$files = @(Import-Csv -LiteralPath $inventoryPath)
$dllFiles = @($files | Where-Object Extension -eq '.dll')

# Keep the newest archived package for each machine and available architecture.
$latestPackage = @{}
foreach ($dll in $dllFiles) {
    if ($dll.Architecture -notin @('x86', 'x64') -or [string]::IsNullOrWhiteSpace($dll.MachineId)) { continue }
    $archiveKey = "machine-packages/$($dll.Archive)"
    $source = $catalogByArchive[$archiveKey]
    if (-not $source) { continue }
    $downloadId = 0
    [void][int]::TryParse($source.DownloadId, [ref]$downloadId)
    $key = "$($dll.MachineId)|$($dll.Architecture)"
    if (-not $latestPackage.ContainsKey($key) -or $downloadId -gt $latestPackage[$key].DownloadId) {
        $latestPackage[$key] = [pscustomobject]@{
            MachineId = $dll.MachineId
            Architecture = $dll.Architecture
            DownloadId = $downloadId
            Archive = $dll.Archive
        }
    }
}

$selectedArchives = @{}
foreach ($selection in $latestPackage.Values) {
    $selectedArchives[$selection.Archive] = $true
}

function Get-InstallRelativePath($Row, [string]$MachineType) {
    $entry = $Row.EntryPath.Replace('/', '\').TrimStart('\')
    if ([string]::IsNullOrWhiteSpace($entry)) { return $null }

    # RobotPlanet sometimes prefixes uploaded machine filenames with
    # "<MachineId>_file_". Keep the original in machine-packages, but give
    # ReBuzz a clean filename in the generated install package. Utility files
    # are excluded because they may be dependencies whose filenames matter.
    if ($MachineType -ne 'Utility') {
        $machinePrefixPattern = '^' + [regex]::Escape([string]$Row.MachineId) + '_file_(?<cleanName>.+)$'
        $entryLeaf = Split-Path -Leaf $entry
        if ($entryLeaf -match $machinePrefixPattern) {
            $cleanName = $Matches['cleanName']
            $entryParent = Split-Path -Parent $entry
            $entry = if ([string]::IsNullOrWhiteSpace($entryParent)) { $cleanName } else { Join-Path $entryParent $cleanName }
        }
    }

    if ($entry -match '^(?i:Win 95 98 ME)\\') { return $null }
    $legacyArchitecturePath = $false
    if ($entry -match '^(?i:Buzz 32-bit|Buzz 64-bit|x86|x64|32-bit|64-bit)\\(?<rest>.+)$') {
        $prefix = $Matches[0]
        $rest = $Matches['rest']
        $legacyArchitecturePath = $prefix -match '^(?i:Buzz 64-bit|x64|64-bit)\\'
        $entry = $rest
    }
    elseif ($entry -match '^(?i:Win NT 2k XP)\\(?<rest>.+)$') {
        $entry = $Matches['rest']
    }

    $gearCategory = switch -Regex ($MachineType) {
        '^(?i:Effect|Effects)$' { 'Effects'; break }
        '^(?i:Generator|Generators|Control)$' { 'Generators'; break }
        '^(?i:Waveout|WaveOut)$' { 'WaveOutput'; break }
        default { '' }
    }

    if ($Row.Extension -in @('.bmx', '.bmw') -and $entry -notmatch '^(?i:Songs)\\') {
        $target = Join-Path 'Songs' (Split-Path -Leaf $entry)
    }
    elseif ($entry -match '^(?i:Gear)\\(?<category>Effects|Generators)\\(?<rest>.+)$') {
        $folder = if ($gearCategory -in @('Effects', 'Generators')) { $gearCategory } else { $Matches['category'] }
        $target = Join-Path (Join-Path 'Gear' $folder) $Matches['rest']
    }
    elseif ($entry -match '^(?i:Gear|bin32|bin64|Songs|Tools)\\') {
        $target = $entry
    }
    elseif ($entry -match '^(?i:WaveOutput)\\(?<rest>.+)$') {
        $target = Join-Path 'WaveOutput' $Matches['rest']
    }
    elseif ($entry -match '^(?i:Effects|Generators)\\(?<rest>.+)$') {
        $rest = $Matches['rest']
        $sourceFolder = if ($entry -match '^(?i:Effects)\\') { 'Effects' } else { 'Generators' }
        $folder = if ($gearCategory -in @('Effects', 'Generators')) { $gearCategory } else { $sourceFolder }
        $target = Join-Path (Join-Path 'Gear' $folder) $rest
    }
    elseif ($MachineType -eq 'Utility') {
        # Utility packages often contain their own Gear/Vst and bin64 layout.
        # Any root-level companion files stay at the ReBuzz root as in the source package.
        $target = $entry
    }
    else {
        $folder = $gearCategory
        if ([string]::IsNullOrWhiteSpace($folder)) { return $null }
        $target = Join-Path (Join-Path 'Gear' $folder) $entry
    }

    if ($legacyArchitecturePath -and $Row.Extension -eq '.dll' -and $Row.Architecture -eq 'x64' -and $target -notmatch '(?i)\.x64\.dll$') {
        $target = [IO.Path]::ChangeExtension($target, $null) + '.x64.dll'
    }
    return $target.Replace('/', '\')
}

$candidateFiles = [Collections.Generic.List[object]]::new()
$skippedFiles = [Collections.Generic.List[object]]::new()
$packageExtensions = @('.dll', '.prs', '.html', '.htm', '.txt', '.xml', '.jpg', '.jpeg', '.gif', '.png', '.bmp', '.wav', '.raw', '.dat', '.exe', '.bmx', '.bmw')

foreach ($row in $files) {
    if (-not $selectedArchives.ContainsKey($row.Archive)) { continue }
    if (-not $typeByMachine.ContainsKey($row.MachineId)) {
        throw "MachineType missing from catalog for MachineId $($row.MachineId)"
    }
    $type = $typeByMachine[$row.MachineId]

    if ($row.Extension -eq '.dll') {
        if ($row.Architecture -notin @('x86', 'x64')) {
            $skippedFiles.Add([pscustomobject]@{ MachineId=$row.MachineId; Archive=$row.Archive; EntryPath=$row.EntryPath; Reason='Unknown DLL architecture' })
            continue
        }
        $selected = $latestPackage["$($row.MachineId)|$($row.Architecture)"]
        if (-not $selected -or $selected.Archive -ne $row.Archive) { continue }
    }

    if ($row.Extension -eq '.zip' -or $row.Extension -in @('.cpp', '.c', '.h', '.hpp', '.lib', '.obj', '.pdb', '.sln', '.vcxproj', '.dsw', '.dsp', '.py', '.css')) { continue }
    if ($row.Extension -and $row.Extension -notin $packageExtensions) { continue }

    $relative = Get-InstallRelativePath $row $type
    if ([string]::IsNullOrWhiteSpace($relative)) {
        $skippedFiles.Add([pscustomobject]@{ MachineId=$row.MachineId; Archive=$row.Archive; EntryPath=$row.EntryPath; Reason="No ReBuzz path mapping for type '$type'" })
        continue
    }

    $sourcePath = Join-Path $stagingRootPath $row.StagedPath.Replace('/', '\')
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        $skippedFiles.Add([pscustomobject]@{ MachineId=$row.MachineId; Archive=$row.Archive; EntryPath=$row.EntryPath; Reason='Staged source file missing' })
        continue
    }
    $hash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
    $archiveKey = "machine-packages/$($row.Archive)"
    $sourceMeta = $catalogByArchive[$archiveKey]
    $candidateFiles.Add([pscustomobject]@{
        MachineId = $row.MachineId
        MachineName = $row.MachineName
        MachineType = $type
        Architecture = $row.Architecture
        DownloadId = if ($sourceMeta) { $sourceMeta.DownloadId } else { '' }
        Archive = $row.Archive
        EntryPath = $row.EntryPath
        RelativePath = $relative
        SHA256 = $hash
        SourcePath = $sourcePath
    })
}

# One source archive contains both a RobotPlanet-prefixed and a clean-named
# Oppressor 3 DLL. They have different contents, so preserve both without a
# destination collision by marking the prefixed copy as an alternate build.
foreach ($group in ($candidateFiles | Group-Object { $_.RelativePath.ToLowerInvariant() } | Where-Object Count -gt 1)) {
    $differentHashes = @($group.Group | Select-Object -ExpandProperty SHA256 -Unique)
    if ($differentHashes.Count -le 1) { continue }
    $prefixedCopies = @($group.Group | Where-Object {
        $leaf = Split-Path -Leaf $_.EntryPath
        $leaf -match ('^' + [regex]::Escape([string]$_.MachineId) + '_file_')
    })
    $plainCopies = @($group.Group | Where-Object {
        $leaf = Split-Path -Leaf $_.EntryPath
        $leaf -notmatch ('^' + [regex]::Escape([string]$_.MachineId) + '_file_')
    })
    if ($prefixedCopies.Count -eq 1 -and $plainCopies.Count -eq 1 -and $prefixedCopies[0].MachineId -eq $plainCopies[0].MachineId) {
        $alternate = $prefixedCopies[0]
        $extension = [IO.Path]::GetExtension($alternate.RelativePath)
        $stem = [IO.Path]::GetFileNameWithoutExtension($alternate.RelativePath)
        $parent = Split-Path -Parent $alternate.RelativePath
        $alternateName = "$stem (alternate)$extension"
        $alternate.RelativePath = if ($parent) { Join-Path $parent $alternateName } else { $alternateName }
    }
}

# Avoid overwriting different files with the same destination; identical copies are deduplicated.
$x86Targets = @{}
foreach ($candidate in $candidateFiles | Where-Object { $_.Architecture -eq 'x86' -and $_.RelativePath -match '(?i)\.dll$' }) {
    $x86Targets["$($candidate.MachineId)|$($candidate.RelativePath.ToLowerInvariant())"] = $true
}
foreach ($candidate in $candidateFiles | Where-Object { $_.Architecture -eq 'x64' -and $_.RelativePath -match '(?i)\.dll$' -and $_.RelativePath -notmatch '(?i)\.x64\.dll$' }) {
    $key = "$($candidate.MachineId)|$($candidate.RelativePath.ToLowerInvariant())"
    if ($x86Targets.ContainsKey($key)) {
        $candidate.RelativePath = [IO.Path]::ChangeExtension($candidate.RelativePath, $null) + '.x64.dll'
    }
}

# Generic README files are documentation, not machine dependencies; keep them per machine.
foreach ($candidate in $candidateFiles | Where-Object { (Split-Path -Leaf $_.RelativePath) -match '^(?i:readme|readme\.txt)$' }) {
    $candidate.RelativePath = Join-Path (Join-Path 'Documentation' $candidate.MachineId) (Split-Path -Leaf $candidate.RelativePath)
}

$readyFiles = [Collections.Generic.List[object]]::new()
$alternatives = [Collections.Generic.List[object]]::new()
foreach ($group in ($candidateFiles | Group-Object { $_.RelativePath.ToLowerInvariant() })) {
    $hashes = @($group.Group | Select-Object -ExpandProperty SHA256 -Unique)
    if ($hashes.Count -gt 1) {
        $ordered = @($group.Group | Sort-Object @{Expression={ [int]$_.DownloadId };Descending=$true}, @{Expression={ [int]$_.MachineId };Descending=$true})
        $winner = $ordered[0]
        $readyFiles.Add($winner)
        foreach ($candidate in $ordered | Select-Object -Skip 1) {
            $alternatives.Add([pscustomobject]@{
                RelativePath = $candidate.RelativePath
                SelectedMachineId = $winner.MachineId
                SelectedDownloadId = $winner.DownloadId
                OmittedMachineId = $candidate.MachineId
                OmittedDownloadId = $candidate.DownloadId
                OmittedArchive = $candidate.Archive
                OmittedSHA256 = $candidate.SHA256
                Resolution = 'Selected the candidate with the highest RobotPlanet DownloadId for this destination path.'
            })
        }
        continue
    }
    $readyFiles.Add($group.Group[0])
}

if (Test-Path -LiteralPath $packageRoot) { Remove-Item -LiteralPath $packageRoot -Recurse -Force }
New-Item -ItemType Directory -Path $packageRoot -Force | Out-Null
$installedRows = [Collections.Generic.List[object]]::new()
foreach ($item in $readyFiles) {
    $target = [IO.Path]::GetFullPath((Join-Path $packageRoot $item.RelativePath))
    $packagePrefix = [IO.Path]::GetFullPath($packageRoot).TrimEnd('\') + '\'
    if (-not $target.StartsWith($packagePrefix, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe package target: $target" }
    New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
    Copy-Item -LiteralPath $item.SourcePath -Destination $target -Force
    $installedRows.Add([pscustomobject]@{
        MachineId=$item.MachineId; MachineName=$item.MachineName; MachineType=$item.MachineType
        Architecture=$item.Architecture; DownloadId=$item.DownloadId; SourceArchive=$item.Archive
        SourceEntry=$item.EntryPath; InstalledPath=$item.RelativePath; SHA256=$item.SHA256
    })
}

$installedRows | Export-Csv -LiteralPath (Join-Path $packageRoot 'package-manifest.csv') -NoTypeInformation -Encoding UTF8
$alternatives | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'package-alternatives.csv') -NoTypeInformation -Encoding UTF8
$skippedFiles | Export-Csv -LiteralPath (Join-Path $stagingRootPath 'package-skipped-files.csv') -NoTypeInformation -Encoding UTF8
Copy-Item -LiteralPath (Join-Path $stagingRootPath 'package-alternatives.csv') -Destination (Join-Path $packageRoot 'package-alternatives.csv') -Force

$machineManifest = foreach ($group in ($installedRows | Group-Object MachineId)) {
    $rows = @($group.Group)
    [pscustomobject]@{
        MachineId=$group.Name
        MachineName=($rows | Select-Object -First 1 -ExpandProperty MachineName)
        MachineType=(@($rows | Select-Object -ExpandProperty MachineType -Unique) -join '; ')
        Architectures=(@($rows | Select-Object -ExpandProperty Architecture -Unique) -join '; ')
        DownloadIds=(@($rows | Select-Object -ExpandProperty DownloadId -Unique) -join '; ')
        InstalledFiles=$rows.Count
    }
}
$machineManifest | Export-Csv -LiteralPath (Join-Path $packageRoot 'machines.csv') -NoTypeInformation -Encoding UTF8

@(
    'RobotPlanet machine package for ReBuzz'
    ''
    'This package combines the newest archived RobotPlanet release found for each machine and architecture. The original downloads remain preserved separately in the RobotPlanet archive.'
    ''
    'INSTALL'
    '1. Close ReBuzz.'
    '2. Extract the entire ZIP into the ReBuzz installation folder, allowing its folders to merge.'
    '3. Start ReBuzz and let it rescan its machines.'
    ''
    'RobotPlanet-generated <MachineId>_file_ prefixes are removed from installed machine filenames. Original downloads remain unchanged in the archive. When a prefixed and an already clean DLL from the same package have different contents, the prefixed copy is labeled (alternate) to avoid overwriting either file.'
    'Effects and generators are placed under Gear\Effects or Gear\Generators according to the machine type selected during the package build. Reviewed runtime-type corrections are applied where ReBuzz identifies a different type. Misleading Effects/Generators folders inside source archives do not override the machine type.'
    'Control machines are placed under Gear\Generators. Wave output drivers use the top-level WaveOutput folder when their source package specifies it.'
    'When different packages contained different files with the same destination path, this package keeps the candidate with the highest RobotPlanet DownloadId. Omitted alternatives are listed in package-alternatives.csv.'
    ''
    'Some older machines may need additional runtimes or may not work with current Windows or ReBuzz. The archive is not a compatibility certification. Check package-manifest.csv for source and checksum details.'
) | Set-Content -LiteralPath (Join-Path $packageRoot 'INSTALL.txt') -Encoding UTF8

if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
Compress-Archive -Path (Join-Path $packageRoot '*') -DestinationPath $zipPath -CompressionLevel Optimal

$machineCount = @($machineManifest).Count
$machineArchCount = $latestPackage.Count
Write-Host "Selected machine/architecture releases: $machineArchCount"
Write-Host "Machines represented in package: $machineCount"
Write-Host "Files included: $($installedRows.Count)"
Write-Host "Alternative files omitted by destination conflict rule: $($alternatives.Count)"
Write-Host "Other files skipped: $($skippedFiles.Count)"
Write-Host "Package folder: $packageRoot"
Write-Host "Install ZIP: $zipPath"
