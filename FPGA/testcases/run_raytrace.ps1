# End-to-end accelerator test: renders a scene on the RTL and compares the frame with FakePGA.
#
#   .\FPGA\testcases\run_raytrace.ps1 [-Scene cornell|simple] [-Width 64] [-Height 64]
#                                     [-Bounces 3] [-Seed 1] [-Samples 1] [-NoShadows] [-MaxMse 0.002]
#   .\FPGA\testcases\run_raytrace.ps1 -ExportDir FpgaExport
#
# Built-in scenes: RtReference builds the scene with the same BVH builder FakePGA uses, encodes
# the UART load and render commands, and renders the reference image with FakePGACore.
# -ExportDir: uses a folder written by FakePGA's "Export FPGA scene" in Unity (scene.bin,
# reference_rgb.hex, params.txt), i.e. your own Unity scene, camera, and settings.
# raytrace_tb drives the bytes into rt_system, reads the frame back with READ_FRAME, and
# RtReference compares the images (MSE and per-pixel error) and writes comparison.ppm
# (reference | FPGA | error x4) in the build folder.
param(
    [string] $Scene = "cornell",
    [int] $Width = 64,
    [int] $Height = 64,
    [int] $Bounces = 3,
    [uint32] $Seed = 1,
    [int] $Samples = 0,
    [switch] $NoShadows,
    [string] $ExportDir = "",
    [string] $ResultDir = "",
    [switch] $ReuseBuild,
    [double] $MaxMse = 0.002,
    [double] $MaxBadFraction = 0.01,
    [int] $Renders = 1
)
# -Renders N        send the render command N times without a reset (as the board does between
#                   BTNC presses) and compare every frame with the reference
# -ResultDir <dir>  also copy fpga_rgb.hex and comparison.ppm there (the Unity demo uses this)
# -Samples N        built-in scenes: render N times (seeds Seed..Seed+N-1) and average (default 1);
#                   the reference is averaged the same way. With -ExportDir the export's params.txt sets it
# -ReuseBuild       keep the Verilator build in build/unity and rebuild only when the RTL changed
. (Join-Path $PSScriptRoot "verilator_common.ps1")

if ($ExportDir -ne "") {
    $source = Resolve-Path -LiteralPath $ExportDir
    if ($ReuseBuild) {
        $build = Join-Path $PSScriptRoot "build\unity"
        if (Test-Path -LiteralPath (Join-Path $build "scene")) { Remove-Item -Recurse -Force (Join-Path $build "scene") }
        New-Item -ItemType Directory -Force -Path $build | Out-Null
    } else {
        $build = New-BuildDir "raytrace-export"
    }
    $sceneDir = Join-Path $build "scene"
    New-Item -ItemType Directory -Force -Path $sceneDir | Out-Null
    foreach ($name in @("scene.bin", "reference_rgb.hex", "params.txt")) {
        $file = Join-Path $source $name
        if (-not (Test-Path -LiteralPath $file)) { throw "$file not found: export the scene from FakePGA first" }
        Copy-Item -LiteralPath $file -Destination $sceneDir
    }
    Invoke-DotnetTool "RtReference\RtReference.csproj" @("split-bin", $sceneDir)
} else {
    $build = New-BuildDir "raytrace-$Scene"
    $sceneDir = Join-Path $build "scene"
    $sceneArgs = @("scene", $sceneDir, "--scene", $Scene, "--width", "$Width", "--height", "$Height",
                   "--bounces", "$Bounces", "--seed", "$Seed", "--samples", "$([Math]::Max(1, $Samples))")
    if ($NoShadows) { $sceneArgs += "--no-shadows" }
    Invoke-DotnetTool "RtReference\RtReference.csproj" $sceneArgs
}

if ($ExportDir -ne "" -and $Samples -gt 0) {
    throw "-Samples applies to built-in scenes; an export's samples are set when exporting (params.txt)"
}
$simArgs = @(("+dir=" + (Format-SimPath $sceneDir)), "+renders=$Renders")
$sources = @((Join-Path $PSScriptRoot "raytrace_tb.sv")) + (Get-AcceleratorSources)
Invoke-VerilatorTest "raytrace_tb" $sources $build $simArgs -Reuse:$ReuseBuild

if ($ResultDir -ne "") {
    Copy-Item -LiteralPath (Join-Path $sceneDir "fpga_rgb.hex") -Destination $ResultDir -Force
}
try {
    # Renders after the first: compare each in its own folder (RtReference compare reads fpga_rgb.hex)
    $failed = @()
    for ($k = 1; $k -lt $Renders; $k++) {
        $kDir = Join-Path $build "scene_render$k"
        New-Item -ItemType Directory -Force -Path $kDir | Out-Null
        foreach ($name in @("reference_rgb.hex", "params.txt")) { Copy-Item -LiteralPath (Join-Path $sceneDir $name) -Destination $kDir -Force }
        Copy-Item -LiteralPath (Join-Path $sceneDir "fpga_rgb_$k.hex") -Destination (Join-Path $kDir "fpga_rgb.hex") -Force
        Write-Host "--- render $k (no reset since render 0)"
        try {
            Invoke-DotnetTool "RtReference\RtReference.csproj" @("compare", $kDir, "--max-mse", "$MaxMse",
                "--max-bad-fraction", "$MaxBadFraction")
        } catch { $failed += $k }
    }
    Write-Host "--- render 0 (first after reset)"
    Invoke-DotnetTool "RtReference\RtReference.csproj" @("compare", $sceneDir, "--max-mse", "$MaxMse",
        "--max-bad-fraction", "$MaxBadFraction")
    if ($failed.Count -gt 0) { throw "Renders $($failed -join ', ') (without reset) do not match the reference" }
} finally {
    if ($ResultDir -ne "" -and (Test-Path -LiteralPath (Join-Path $sceneDir "comparison.ppm"))) {
        Copy-Item -LiteralPath (Join-Path $sceneDir "comparison.ppm") -Destination $ResultDir -Force
    }
}
Write-Host "Images: $sceneDir\comparison.ppm (reference | FPGA | error x4)"
