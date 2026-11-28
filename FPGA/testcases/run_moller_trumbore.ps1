# Differential test: pipelined moller_trumbore_q16 vs MollerTrumboreMath (FakePGA's BVH leaf test).
. (Join-Path $PSScriptRoot "verilator_common.ps1")
$build = New-BuildDir "moller"
$vectors = Join-Path $build "fakepga_vectors.txt"
Invoke-DotnetTool "MollerTrumboreReference\MollerTrumboreReference.csproj" @($vectors)
Invoke-VerilatorTest "moller_trumbore_tb" @(
    (Join-Path $PSScriptRoot "moller_trumbore_tb.sv"),
    (Get-RtlPath "moller_trumbore_q16.v"), (Get-RtlPath "rt_recip.v"), (Get-RtlPath "rt_prims.v"), (Get-RtlPath "rt_luts.v")
) $build @("+vectors=" + (Format-SimPath $vectors))
