[CmdletBinding()]
param(
    [string]$Odin,
    [string]$OutputDirectory,
    [switch]$Release,
    [switch]$TestUi,
    # Adds --capture, which writes a frame to PNG and JSON without a window.
    [switch]$Capture
)

$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$AlicornBuild = Join-Path $RepoRoot 'vendor/alicorn/tools/build.ps1'

$Profile = 'debug'
$CargoArgs = @('build', '-p', 'punks-caliber')
if ($Release) {
    $Profile = 'release'
    $CargoArgs += '--release'
}

Push-Location $RepoRoot
try {
    & cargo @CargoArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Cargo failed to build punks-caliber (exit $LASTEXITCODE)."
    }

    $CargoOutput = Join-Path $RepoRoot "target/$Profile"
    $CaliberImportLibrary = Join-Path $CargoOutput 'punks_caliber.dll.lib'
    $CaliberRuntime = Join-Path $CargoOutput 'punks_caliber.dll'
    foreach ($Artifact in @($CaliberImportLibrary, $CaliberRuntime)) {
        if (-not (Test-Path -LiteralPath $Artifact -PathType Leaf)) {
            throw "Expected Caliber build artifact is missing: '$Artifact'."
        }
    }

    if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
        $OutputDirectory = Join-Path $RepoRoot "target/windows-x86_64/$Profile"
    } elseif (-not [IO.Path]::IsPathRooted($OutputDirectory)) {
        $OutputDirectory = Join-Path $RepoRoot $OutputDirectory
    }
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    $Executable = Join-Path $OutputDirectory 'punks.exe'
    $OdinArgs = @("-collection:alikit=$(Join-Path $RepoRoot 'vendor/alicorn-kit')", "-extra-linker-flags:/LIBPATH:`"$CargoOutput`"")
    if ($Capture) { $OdinArgs += '-define:ALICORN_CAPTURE=true' }
    if (-not $Release) { $OdinArgs += @('-debug', "-pdb-name:$(Join-Path $OutputDirectory 'punks.pdb')") }
    $Json = & $AlicornBuild -PrintConfig -WebGPU -Release:$Release -Odin $Odin -OdinArgs $OdinArgs
    $Config = $Json | Out-String | ConvertFrom-Json
    if ($Config.schemaVersion -ne 1) { throw "Unsupported Alicorn build contract schemaVersion '$($Config.schemaVersion)'." }
    $Odin = $Config.odin.executable
    $Arguments = @($Config.odin.compilerArguments)
    foreach ($File in $Config.runtimeFiles) {
        if (-not $File.source) { throw "Alicorn needs $($File.name), which was not found." }
        Copy-Item -LiteralPath $File.source -Destination (Join-Path $OutputDirectory $File.name) -Force
    }
    Copy-Item -LiteralPath $CaliberRuntime -Destination (Join-Path $OutputDirectory 'punks_caliber.dll') -Force
    $LicenseDirectory = Join-Path $OutputDirectory 'licenses'
    New-Item -ItemType Directory -Force -Path $LicenseDirectory | Out-Null
    foreach ($Notice in $Config.licenses) {
        if (-not $Notice.source) { throw "The $($Notice.component) notice was not found." }
        Copy-Item -LiteralPath $Notice.source -Destination (Join-Path $LicenseDirectory $Notice.name) -Force
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'LICENSE') -Destination (Join-Path $LicenseDirectory 'Punks-LICENSE.txt') -Force
    foreach ($Name in 'LICENSE-APACHE', 'LICENSE-MIT') {
        Copy-Item -LiteralPath (Join-Path $RepoRoot "vendor/caliber/$Name") -Destination (Join-Path $LicenseDirectory "Caliber-$Name.txt") -Force
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'vendor/alicorn-kit/LICENSE') -Destination (Join-Path $LicenseDirectory 'AliKit-LICENSE.txt') -Force
    & $Odin build punks-standalone/odin @Arguments "-out:$Executable"
    if ($LASTEXITCODE -ne 0) {
        throw "Odin failed to build the Punks native frontend (exit $LASTEXITCODE)."
    }
    if ($TestUi) {
        & $Odin test punks-standalone/odin @Arguments "-out:$(Join-Path $OutputDirectory 'punks-ui-tests.exe')"
        if ($LASTEXITCODE -ne 0) { throw "Punks UI regression tests failed (exit $LASTEXITCODE)." }
    }

    Write-Host "Built runnable Windows x64 folder: $OutputDirectory"
    Write-Host "Executable: $Executable"
    Write-Host "Runtime files: $((@($Config.runtimeFiles.name) + 'punks_caliber.dll') -join ', ')"
} finally {
    Pop-Location
}
