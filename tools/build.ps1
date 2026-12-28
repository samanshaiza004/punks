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
$AlicornRoot = Join-Path $RepoRoot 'vendor/alicorn'
$AliKitRoot = Join-Path $RepoRoot 'vendor/alicorn-kit'
$AlicornTools = Join-Path $AlicornRoot 'tools'
# Also loads common.ps1.
. (Join-Path $AlicornTools 'app_tools.ps1')

Initialize-AlicornMsvcEnvironment
$Odin = Resolve-AlicornOdin -Requested $Odin
$AccessKit = Get-AlicornAccessKit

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

    $OdinRoot = Split-Path -Parent $Odin
    $SDLRuntime = Join-Path $OdinRoot 'vendor/sdl3/SDL3.dll'
    if (-not (Test-Path -LiteralPath $SDLRuntime -PathType Leaf)) {
        throw "SDL3.dll was not found at '$SDLRuntime'. Use a complete Odin distribution with vendor/sdl3."
    }
    if ((Get-Item -LiteralPath $SDLRuntime).Length -lt 100000) {
        throw "SDL3.dll at '$SDLRuntime' appears to be a Git LFS pointer, not a runtime."
    }

    if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
        $OutputDirectory = Join-Path $RepoRoot "target/windows-x86_64/$Profile"
    } elseif (-not [IO.Path]::IsPathRooted($OutputDirectory)) {
        $OutputDirectory = Join-Path $RepoRoot $OutputDirectory
    }
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    $Executable = Join-Path $OutputDirectory 'punks.exe'
    $PreviousLib = $env:LIB
    if ([string]::IsNullOrWhiteSpace($PreviousLib)) {
        $env:LIB = $CargoOutput
    } else {
        $env:LIB = "$CargoOutput;$PreviousLib"
    }
    $BuildArgs = @(
        'build',
        'punks-standalone/odin',
        "-collection:alicorn=$AlicornRoot",
        "-collection:alikit=$AliKitRoot"
    )
    # The static wgpu-native and AccessKit libraries define the same Rust
    # symbols, so WebGPU uses Odin's shared runtime.
    $BuildArgs += @($AccessKit.CompilerArguments) + '-define:WGPU_SHARED=true'
    if ($Capture) { $BuildArgs += '-define:ALICORN_CAPTURE=true' }
    $BuildArgs += "-out:$Executable"
    if ($Release) {
        $BuildArgs += '-o:speed'
    } else {
        $BuildArgs += @('-debug', "-pdb-name:$(Join-Path $OutputDirectory 'punks.pdb')")
    }
    try {
        & $Odin @BuildArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Odin failed to build the Punks native frontend (exit $LASTEXITCODE)."
        }
        if ($TestUi) {
            Copy-Item -LiteralPath $SDLRuntime -Destination (Join-Path $OutputDirectory 'SDL3.dll') -Force
            Copy-Item -LiteralPath $CaliberRuntime -Destination (Join-Path $OutputDirectory 'punks_caliber.dll') -Force
            Stage-AlicornWgpuRuntime -Odin $Odin -Executable $Executable
            & $Odin test punks-standalone/odin "-collection:alicorn=$AlicornRoot" "-collection:alikit=$AliKitRoot" @($AccessKit.CompilerArguments) '-define:WGPU_SHARED=true' "-out:$(Join-Path $OutputDirectory 'punks-ui-tests.exe')"
            if ($LASTEXITCODE -ne 0) { throw "Punks UI regression tests failed (exit $LASTEXITCODE)." }
        }
    } finally {
        if ([string]::IsNullOrWhiteSpace($PreviousLib)) {
            Remove-Item Env:LIB -ErrorAction SilentlyContinue
        } else {
            $env:LIB = $PreviousLib
        }
    }

    Copy-Item -LiteralPath $SDLRuntime -Destination (Join-Path $OutputDirectory 'SDL3.dll') -Force
    Copy-Item -LiteralPath $CaliberRuntime -Destination (Join-Path $OutputDirectory 'punks_caliber.dll') -Force
    Stage-AlicornWgpuRuntime -Odin $Odin -Executable $Executable

    Write-Host "Built runnable Windows x64 folder: $OutputDirectory"
    Write-Host "Executable: $Executable"
    Write-Host 'Runtime files: SDL3.dll, wgpu_native.dll, punks_caliber.dll'
} finally {
    Pop-Location
}
