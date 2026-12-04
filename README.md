# RobotPlanet Buzz Machines

An independent archive of machine plug-ins originally published on [RobotPlanet](https://buzz.robotplanet.dk/) for [Jeskola Buzz](https://jeskola.net/buzz/) and ReBuzz.

The repository preserves the original download packages and their source details. It also contains a catalog and scripts for preparing a ReBuzz install package.

## Repository contents

| Path | Purpose |
| --- | --- |
| `machine-packages/` | Original RobotPlanet downloads, kept by machine and download. |
| `catalog/machines.csv` | Canonical catalog: one row per download, including machine type, source links, recovery status, and SHA-256. |
| `catalog/rebuzz-placement-overrides.csv` | Reviewed ReBuzz runtime-type corrections used when the catalog's original type is wrong. |
| `catalog/checksums.sha256` | Checksums for the archived source packages. |
| `scripts/` | PowerShell scripts to extract and inventory the packages, then build a ReBuzz install ZIP. |
| `staging/` | Generated files and build output. This folder is ignored by Git. |

## Build the ReBuzz package

From the repository root on Windows, run:

```powershell
powershell -ExecutionPolicy Bypass -File scripts/validate-catalog.ps1
powershell -ExecutionPolicy Bypass -File scripts/prepare-rebuzz-staging.ps1
powershell -ExecutionPolicy Bypass -File scripts/build-rebuzz-install-package.ps1
```

7-Zip is needed to extract the archived RAR packages.

The install package is written to `staging/RobotPlanet-ReBuzz-Machines.zip`. Close ReBuzz, extract the complete ZIP into the ReBuzz installation folder, then start ReBuzz and rescan the machines if needed.

## Releases

Pull requests and pushes to main build downloadable workflow artifacts. Pushing a version tag builds both archives and creates a draft release for review. Published releases are available from [GitHub Releases](../../releases).

Check the included documentation for machine-specific requirements. The collection contains files from different authors and periods; some may be outdated or incompatible with newer software.

## Rights and removal requests

No single license applies to this collection. Public availability on RobotPlanet does not by itself establish permission to redistribute a machine. Original authors retain their rights; if you are a rights holder and want a file reviewed or removed, open an issue with the machine name and details.

This is an independent community archive and is not affiliated with RobotPlanet or the Jeskola Buzz maintainers.
