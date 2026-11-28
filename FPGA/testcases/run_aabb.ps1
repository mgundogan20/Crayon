# Differential test: rt_ray_inv + pipelined aabb_intersect_q16 vs AabbRayMath (BVH slab test).
. (Join-Path $PSScriptRoot "verilator_common.ps1")
$build = New-BuildDir "aabb"
$vectors = Join-Path $build "bvh_vectors.txt"
Invoke-DotnetTool "AabbReference\AabbReference.csproj" @($vectors)
Invoke-VerilatorTest "aabb_tb" @(
    (Join-Path $PSScriptRoot "aabb_tb.sv"),
    (Get-RtlPath "aabb_intersect_q16.v"), (Get-RtlPath "rt_recip.v"), (Get-RtlPath "rt_prims.v"), (Get-RtlPath "rt_luts.v")
) $build @("+vectors=" + (Format-SimPath $vectors))
