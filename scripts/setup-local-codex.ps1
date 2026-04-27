param(
    [string]$CodexExe,
    [string]$InstallDir = (Join-Path $env:USERPROFILE ".codex-fork\bin"),
    [switch]$Build,
    [switch]$NoPathUpdate,
    [switch]$Uninstall
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = "Stop"

function Get-RepoRoot {
    $scriptDir = Split-Path -Parent $PSCommandPath
    (Resolve-Path (Join-Path $scriptDir "..")).Path
}

function Normalize-PathEntry([string]$PathEntry) {
    $PathEntry.Trim().TrimEnd('\', '/')
}

function Split-PathList([string]$PathList) {
    if ([string]::IsNullOrWhiteSpace($PathList)) {
        return @()
    }
    $PathList -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
}

function Remove-PathEntry([string[]]$Entries, [string]$EntryToRemove) {
    $normalizedTarget = Normalize-PathEntry $EntryToRemove
    @($Entries | Where-Object { (Normalize-PathEntry $_) -ine $normalizedTarget })
}

function Set-UserPathWithLocalCodex([string]$ShimDir) {
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $entries = Split-PathList $userPath
    $entries = Remove-PathEntry $entries $ShimDir
    $newPath = (@($ShimDir) + $entries) -join ';'
    [Environment]::SetEnvironmentVariable("Path", $newPath, "User")

    $currentEntries = Split-PathList $env:Path
    $currentEntries = Remove-PathEntry $currentEntries $ShimDir
    $env:Path = (@($ShimDir) + $currentEntries) -join ';'
}

function Remove-UserPathLocalCodex([string]$ShimDir) {
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $entries = Remove-PathEntry (Split-PathList $userPath) $ShimDir
    [Environment]::SetEnvironmentVariable("Path", ($entries -join ';'), "User")

    $currentEntries = Remove-PathEntry (Split-PathList $env:Path) $ShimDir
    $env:Path = $currentEntries -join ';'
}

function Quote-Single([string]$Value) {
    $Value -replace "'", "''"
}

function Get-InstalledCodexExePath([string]$SourceExe, [string]$DestinationDir) {
    $sourceItem = Get-Item -LiteralPath $SourceExe
    $stamp = $sourceItem.LastWriteTimeUtc.ToString("yyyyMMddHHmmss")
    Join-Path $DestinationDir "codex-local-$stamp-$($sourceItem.Length).exe"
}

function Install-CodexBinary([string]$SourceExe, [string]$DestinationDir) {
    $target = Get-InstalledCodexExePath $SourceExe $DestinationDir
    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
        Copy-Item -LiteralPath $SourceExe -Destination $target
    }
    $target
}

$repoRoot = Get-RepoRoot
$shimDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallDir)
$codexExeProvided = -not [string]::IsNullOrWhiteSpace($CodexExe)

if ($Uninstall) {
    Remove-UserPathLocalCodex $shimDir
    Remove-Item -LiteralPath (Join-Path $shimDir "codex.ps1") -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $shimDir "codex.cmd") -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $shimDir "codex") -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $shimDir -PathType Container) {
        Get-ChildItem -LiteralPath $shimDir -Filter "codex-local-*.exe" -File |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    Write-Host "Removed local Codex shim from $shimDir"
    Write-Host "Open a new terminal for PATH changes to take effect everywhere."
    exit 0
}

if ([string]::IsNullOrWhiteSpace($CodexExe)) {
    $CodexExe = Join-Path $repoRoot "codex-rs\target\release\codex.exe"
}

if ($Build) {
    Push-Location (Join-Path $repoRoot "codex-rs")
    try {
        $buildStartedAt = Get-Date
        $previousReleaseLto = $env:CARGO_PROFILE_RELEASE_LTO
        $previousReleaseCodegenUnits = $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS
        if ([string]::IsNullOrWhiteSpace($env:CARGO_PROFILE_RELEASE_LTO)) {
            $env:CARGO_PROFILE_RELEASE_LTO = "false"
        }
        if ([string]::IsNullOrWhiteSpace($env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS)) {
            $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "16"
        }
        & cargo build -p codex-cli --release
        if ($LASTEXITCODE -ne 0) {
            $depsExe = Join-Path $repoRoot "codex-rs\target\release\deps\codex.exe"
            if (-not $codexExeProvided -and (Test-Path -LiteralPath $depsExe -PathType Leaf)) {
                $depsItem = Get-Item -LiteralPath $depsExe
                if ($depsItem.LastWriteTime -ge $buildStartedAt) {
                    Write-Warning "cargo build could not replace target\release\codex.exe; using the freshly built release\deps binary instead."
                    $CodexExe = $depsItem.FullName
                } else {
                    throw "cargo build failed with exit code $LASTEXITCODE"
                }
            } else {
                throw "cargo build failed with exit code $LASTEXITCODE"
            }
        }
        if ([string]::IsNullOrWhiteSpace($previousReleaseLto)) {
            Remove-Item Env:\CARGO_PROFILE_RELEASE_LTO -ErrorAction SilentlyContinue
        } else {
            $env:CARGO_PROFILE_RELEASE_LTO = $previousReleaseLto
        }
        if ([string]::IsNullOrWhiteSpace($previousReleaseCodegenUnits)) {
            Remove-Item Env:\CARGO_PROFILE_RELEASE_CODEGEN_UNITS -ErrorAction SilentlyContinue
        } else {
            $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = $previousReleaseCodegenUnits
        }
    }
    finally {
        Pop-Location
    }
}

if (-not (Test-Path -LiteralPath $CodexExe -PathType Leaf)) {
    throw "Codex binary not found at '$CodexExe'. Run this script with -Build or build codex-rs first."
}

$codexExePath = (Resolve-Path -LiteralPath $CodexExe).Path
New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
$sourceCodexExePath = $codexExePath
$codexExePath = Install-CodexBinary $codexExePath $shimDir

$ps1Exe = Quote-Single $codexExePath
$ps1Shim = @"
#!/usr/bin/env pwsh
`$exe = '$ps1Exe'
`$env:CODEX_DISABLE_ANNOUNCEMENT_TIPS = '1'
if (`$MyInvocation.ExpectingInput) {
    `$input | & `$exe @args
} else {
    & `$exe @args
}
exit `$LASTEXITCODE
"@
Set-Content -LiteralPath (Join-Path $shimDir "codex.ps1") -Value $ps1Shim -Encoding UTF8

$cmdShim = @"
@echo off
set CODEX_DISABLE_ANNOUNCEMENT_TIPS=1
"$codexExePath" %*
exit /b %ERRORLEVEL%
"@
Set-Content -LiteralPath (Join-Path $shimDir "codex.cmd") -Value $cmdShim -Encoding ASCII

$shExe = ($codexExePath -replace '\\', '/')
$shExe = Quote-Single $shExe
$shShim = @"
#!/usr/bin/env sh
export CODEX_DISABLE_ANNOUNCEMENT_TIPS=1
exec '$shExe' "`$@"
"@
Set-Content -LiteralPath (Join-Path $shimDir "codex") -Value $shShim -Encoding ASCII

if (-not $NoPathUpdate) {
    Set-UserPathWithLocalCodex $shimDir
}

Write-Host "Local Codex shim installed at $shimDir"
Write-Host "Source binary: $sourceCodexExePath"
Write-Host "Shim target: $codexExePath"
if ($NoPathUpdate) {
    Write-Host "PATH was not changed because -NoPathUpdate was set."
} else {
    Write-Host "User PATH now prefers $shimDir"
    Write-Host "Open a new terminal for PATH changes to take effect everywhere."
}
