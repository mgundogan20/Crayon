# Netlist regression check for the traversal engine: does the synthesized rt_traversal behave
# exactly like its RTL? RTL simulation cannot see a synthesis miscompile; this does, without a board.
#
#   .\FPGA\testcases\run_netlist_replay.ps1 [-ExportDir <export folder>] [-Scene cornell] [-Width 64] [-Height 64]
#                                           [-Bounces 1] [-NoShadows]
#
# 1. Renders the scene once in Verilator (raytrace_tb with RECORD_TRAV), recording every input and
#    output of rt_traversal on every clock of the render (trav_io.txt).
# 2. Synthesizes rt_traversal with the real build's options (FPGA/synth_options.tcl) and writes a
#    functional-simulation netlist (synth_traversal_netlist.tcl).
# 3. Replays the recorded inputs into the netlist in Vivado's xsim and compares its outputs with the
#    recording every clock (trav_replay_tb.sv). Prints MATCH, or the first clocks that differ.
#
# Run it after changing the traversal engine or the synthesis options. Takes about 15-20 minutes,
# mostly synthesis and the gate-level replay. Needs Vivado (xsim) as well as Verilator and .NET.
# -ExportDir uses an export's scene.bin with its own render settings; a single sample is enough.
param(
    [string] $ExportDir = "",
    [string] $Scene = "cornell",
    [int] $Width = 64,
    [int] $Height = 64,
    [int] $Bounces = 1,
    [switch] $NoShadows
)
. (Join-Path $PSScriptRoot "verilator_common.ps1")

$vivadoBin = Split-Path -Parent ((Get-Command vivado -ErrorAction SilentlyContinue).Source)
if (-not $vivadoBin) { throw "Vivado is not on PATH (needed for synthesis and xsim)" }

$build = New-BuildDir "netlist-replay"
$sceneDir = Join-Path $build "scene"
New-Item -ItemType Directory -Force -Path $sceneDir | Out-Null
if ($ExportDir -ne "") {
    $source = Resolve-Path -LiteralPath $ExportDir
    foreach ($name in @("scene.bin", "params.txt")) { Copy-Item -LiteralPath (Join-Path $source $name) -Destination $sceneDir }
    # split-bin wants a reference image too, which this check does not use
    if (-not (Test-Path (Join-Path $sceneDir "reference_rgb.hex"))) { Set-Content (Join-Path $sceneDir "reference_rgb.hex") "" }
    Invoke-DotnetTool "RtReference\RtReference.csproj" @("split-bin", $sceneDir)
} else {
    $sceneArgs = @("scene", $sceneDir, "--scene", $Scene, "--width", "$Width", "--height", "$Height",
                   "--bounces", "$Bounces", "--seed", "1", "--samples", "1")
    if ($NoShadows) { $sceneArgs += "--no-shadows" }
    Invoke-DotnetTool "RtReference\RtReference.csproj" $sceneArgs
}

# 1. Record
$sources = @((Join-Path $PSScriptRoot "raytrace_tb.sv")) + (Get-AcceleratorSources)
Invoke-VerilatorTest "raytrace_tb" $sources $build @(("+dir=" + (Format-SimPath $sceneDir)), "+renders=1") `
    -ExtraFlags @("-DRECORD_TRAV")
$io = Join-Path $sceneDir "trav_io.txt"
if (-not (Test-Path $io)) { throw "The recording $io was not written" }
Write-Host "Recorded $((Get-Content $io | Measure-Object -Line).Lines) render clocks of rt_traversal"

# 2. Synthesize. Vivado's .bat wrappers call Windows tools (find, ...); with MSYS2 (Verilator's
# toolchain) first on PATH they get the MSYS versions and xsim silently fails to start.
$savedPath = $env:PATH
$env:PATH = ($env:PATH -split ";" | Where-Object { $_ -notmatch "msys64" }) -join ";"
$work = Join-Path $build "xsim"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$netlist = Join-Path $work "rt_traversal_netlist.v"
$ErrorActionPreference = "Continue"
& vivado -mode batch -nojournal -log (Join-Path $work "synth.log") `
    -source (Join-Path $PSScriptRoot "synth_traversal_netlist.tcl") -tclargs $netlist.Replace("\", "/") | Out-Null
if (-not (Test-Path $netlist)) { throw "Synthesis failed; see $(Join-Path $work 'synth.log')" }
# The netlist has no parameters; the testbench passes rt_core's: give it unused ones of the same names
$text = [IO.File]::ReadAllText($netlist)
$text = [regex]::Replace($text, "(?m)^module rt_traversal\s*$",
    "module rt_traversal #(parameter integer NS = 0, parameter integer SW = 0, parameter integer NAW = 0, parameter integer TAW = 0)", 1)
[IO.File]::WriteAllText($netlist, $text)

# 3. Replay (xsim's .bat wrappers split unquoted arguments at '=', hence the .cmd file)
Push-Location $work
try {
    & (Join-Path $vivadoBin "xvlog.bat") --sv (Join-Path $PSScriptRoot "trav_replay_tb.sv") $netlist | Out-Null
    & (Join-Path $vivadoBin "xelab.bat") -debug off --O2 --timescale 1ns/1ps -L unisims_ver -L secureip `
        trav_replay_tb glbl -s replay | Out-Null
    "@call `"$(Join-Path $vivadoBin 'xsim.bat')`" replay -R --testplusarg `"io=$($io.Replace('\', '/'))`"" |
        Set-Content -Encoding ascii (Join-Path $work "run.cmd")
    $out = cmd /c "cd /d `"$work`" && `"$work\run.cmd`""
} finally {
    Pop-Location
    $env:PATH = $savedPath
}
$out | Select-String "^cycle |Replayed|MATCH|DIFFERS" | ForEach-Object { Write-Host $_.Line }
if (-not ($out | Select-String "^MATCH")) { throw "The synthesized rt_traversal does not behave like the RTL (details above; build in $build)" }
Write-Host "PASS: the synthesized rt_traversal matches the RTL on every clock of the render"
