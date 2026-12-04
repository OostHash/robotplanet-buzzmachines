[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$catalogPath = Join-Path $repositoryRoot 'catalog\machines.csv'
$checksumPath = Join-Path $repositoryRoot 'catalog\checksums.sha256'
$packageRoot = [IO.Path]::GetFullPath((Join-Path $repositoryRoot 'machine-packages'))
$packagePrefix = $packageRoot.TrimEnd('\') + '\'
$requiredColumns = @(
    'MachineId',
    'MachineName',
    'MachineType',
    'DownloadId',
    'FileName',
    'RelativePath',
    'SourceMachinePage',
    'OriginalDownloadUrl',
    'RecoveryStatus',
    'SHA256'
)
$allowedMachineTypes = @('Control', 'Effect', 'Generator', 'Utility', 'Waveout')

foreach ($requiredFile in @($catalogPath, $checksumPath)) {
    if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) {
        throw "Required catalog file not found: $requiredFile"
    }
}

$catalog = @(Import-Csv -LiteralPath $catalogPath)
if ($catalog.Count -eq 0) { throw 'The machine catalog is empty.' }

$actualColumns = @($catalog[0].PSObject.Properties.Name)
$missingColumns = @($requiredColumns | Where-Object { $_ -notin $actualColumns })
if ($missingColumns.Count -gt 0) {
    throw "Required catalog column(s) missing: $($missingColumns -join ', ')"
}

$checksumByPath = @{}
foreach ($line in (Get-Content -LiteralPath $checksumPath)) {
    if ($line -notmatch '^([A-Fa-f0-9]{64}) \*(.+)$') {
        throw "Invalid checksum line: $line"
    }
    $relativePath = $Matches[2].Replace('\', '/')
    if ($checksumByPath.ContainsKey($relativePath)) {
        throw "Duplicate checksum path: $relativePath"
    }
    $checksumByPath[$relativePath] = $Matches[1].ToLowerInvariant()
}

$seenPaths = @{}
$typeByMachineId = @{}
foreach ($row in $catalog) {
    if ([string]::IsNullOrWhiteSpace($row.MachineId)) { throw 'Catalog row has no MachineId.' }
    if ([string]::IsNullOrWhiteSpace($row.MachineType) -or $row.MachineType -notin $allowedMachineTypes) {
        throw "Invalid or missing MachineType for MachineId $($row.MachineId): '$($row.MachineType)'"
    }
    if ($row.SHA256 -notmatch '^[A-Fa-f0-9]{64}$') {
        throw "Invalid SHA256 for MachineId $($row.MachineId), DownloadId $($row.DownloadId)."
    }

    $relativePath = $row.RelativePath.Replace('\', '/')
    if (-not $relativePath.StartsWith('machine-packages/')) {
        throw "Catalog path is outside machine-packages: $relativePath"
    }
    if ([IO.Path]::GetExtension($relativePath).ToLowerInvariant() -notin @('.zip', '.rar', '.dll')) {
        throw "Unsupported source package type for $relativePath"
    }
    if ([IO.Path]::GetFileName($relativePath) -ne $row.FileName) {
        throw "FileName does not match RelativePath for $relativePath"
    }
    if ($seenPaths.ContainsKey($relativePath)) {
        throw "Duplicate catalog path: $relativePath"
    }
    $seenPaths[$relativePath] = $true

    $fullPath = [IO.Path]::GetFullPath((Join-Path $repositoryRoot $relativePath.Replace('/', '\')))
    if (-not $fullPath.StartsWith($packagePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Catalog path escapes machine-packages: $relativePath"
    }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        throw "Catalog source file not found: $relativePath"
    }

    $actualHash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $row.SHA256.ToLowerInvariant()) {
        throw "SHA256 mismatch for $relativePath"
    }
    if (-not $checksumByPath.ContainsKey($relativePath) -or $checksumByPath[$relativePath] -ne $actualHash) {
        throw "Checksum file does not match catalog/source for $relativePath"
    }

    if ($typeByMachineId.ContainsKey($row.MachineId) -and $typeByMachineId[$row.MachineId] -ne $row.MachineType) {
        throw "Conflicting machine types for MachineId $($row.MachineId)."
    }
    $typeByMachineId[$row.MachineId] = $row.MachineType
}

if ($checksumByPath.Count -ne $catalog.Count) {
    throw "Catalog has $($catalog.Count) rows but checksum file has $($checksumByPath.Count) entries."
}

$sourceFiles = @(Get-ChildItem -LiteralPath $packageRoot -Recurse -File)
if ($sourceFiles.Count -ne $catalog.Count) {
    throw "Catalog has $($catalog.Count) rows but machine-packages contains $($sourceFiles.Count) files."
}
foreach ($sourceFile in $sourceFiles) {
    $relativePath = $sourceFile.FullName.Substring($repositoryRoot.TrimEnd('\').Length + 1).Replace('\', '/')
    if (-not $seenPaths.ContainsKey($relativePath)) {
        throw "Source file is missing from the catalog: $relativePath"
    }
}

Write-Host "Catalog rows: $($catalog.Count)"
Write-Host "Machines: $($typeByMachineId.Count)"
Write-Host "Source files and SHA-256 checksums: valid"
