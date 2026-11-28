# UART scene load/readback test of the full top level (sceneloading_tb), including the UART PHY.
. (Join-Path $PSScriptRoot "verilator_common.ps1")
$build = New-BuildDir "run"
$sources = @(
    (Join-Path $script:FpgaDir "FPGA.srcs\sim_1\new\sceneloading_tb.v"),
    (Get-RtlPath "top.v"), (Get-RtlPath "uart_rx.v"), (Get-RtlPath "uart_tx.v")
) + (Get-AcceleratorSources)
Invoke-VerilatorTest "sceneloading_tb" $sources $build
