# Differential test: rt_perturb (cone jitter of primary and reflected rays) vs
# RtSampling.PerturbDirection.
. (Join-Path $PSScriptRoot "verilator_common.ps1")
$build = New-BuildDir "perturb"
$vectors = Join-Path $build "perturb_vectors.txt"
Invoke-DotnetTool "RtReference\RtReference.csproj" @("perturb-vectors", $vectors)
Invoke-VerilatorTest "perturb_tb" @(
    (Join-Path $PSScriptRoot "perturb_tb.sv"),
    (Get-RtlPath "rt_perturb.v"), (Get-RtlPath "rt_recip.v"), (Get-RtlPath "rt_rsqrt.v"),
    (Get-RtlPath "rt_prims.v"), (Get-RtlPath "rt_luts.v")
) $build @("+vectors=" + (Format-SimPath $vectors))
