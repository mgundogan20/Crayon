# Runs every FPGA test: unit differential tests, the UART load/readback test, and end-to-end
# renders compared against FakePGA. Stops at the first failure.
$ErrorActionPreference = "Stop"
$tests = @(
    @{ Name = "Closest-hit update";      Script = "run_closest_hit.ps1";      Args = @{} },
    @{ Name = "AABB slab test";          Script = "run_aabb.ps1";             Args = @{} },
    @{ Name = "Moller-Trumbore";         Script = "run_moller_trumbore.ps1";  Args = @{} },
    @{ Name = "Ray perturbation";        Script = "run_perturb.ps1";          Args = @{} },
    @{ Name = "UART load/readback";      Script = "run_verilator.ps1";        Args = @{} },
    @{ Name = "Render: simple 32x32";    Script = "run_raytrace.ps1";         Args = @{ Scene = "simple"; Width = 32; Height = 32 } },
    @{ Name = "Render: cornell 64x64";   Script = "run_raytrace.ps1";         Args = @{ Scene = "cornell" } }
    @{ Name = "Render: simple 40x24, 7 samples on chip"; Script = "run_raytrace.ps1"; Args = @{ Scene = "simple"; Width = 40; Height = 24; Samples = 7; Seed = 3 } }
)
foreach ($test in $tests) {
    Write-Host "==== $($test.Name)" -ForegroundColor Cyan
    $a = $test.Args
    & (Join-Path $PSScriptRoot $test.Script) @a
    if (-not $?) { throw "$($test.Name) failed" }
}
Write-Host "All FPGA tests passed" -ForegroundColor Green
