# Differential test: closest_hit_q16 vs ClosestHitMath (BVH closest-hit update).
. (Join-Path $PSScriptRoot "verilator_common.ps1")
$build = New-BuildDir "closest-hit"
$vectors = Join-Path $build "candidates.txt"
Invoke-DotnetTool "ClosestHitReference\ClosestHitReference.csproj" @($vectors)
Invoke-VerilatorTest "closest_hit_tb" @(
    (Join-Path $PSScriptRoot "closest_hit_tb.sv"), (Get-RtlPath "closest_hit_q16.v")
) $build @("+vectors=" + (Format-SimPath $vectors))
