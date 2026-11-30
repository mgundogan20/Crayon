# FPGA testcases

Every test compares the RTL against the C# code that FakePGA runs in Unity. The FakePGA per-ray algorithm, BVH builder/traversal, sampling, and FPGA protocol encoder live in Unity-independent files: `Assets/Scripts/Core/` (`FakePGACore.cs`, `BvhCore.cs`, `RtSampling.cs`, `Data/`, `Math/`) and `Assets/Scripts/Fpga/FpgaProtocol.cs`. The dotnet reference projects here compile those same files.

Run everything from the repository root in PowerShell:

```powershell
.\FPGA\testcases\run_all.ps1
```

From an MSYS2 UCRT64 Bash terminal, wrap any runner the same way:

```bash
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w FPGA/testcases/run_all.ps1)"
```

Requirements: the .NET SDK, and Verilator with its C++ toolchain on `PATH` or at `D:\msys64\ucrt64\bin\verilator` (the MSYS2 package also needs Python 3 in the MSYS2 environment). Build files go to timestamped folders under `FPGA/testcases/build/`. The runners share `verilator_common.ps1`.

## End-to-end render against FakePGA

```powershell
.\FPGA\testcases\run_raytrace.ps1 [-Scene cornell|simple] [-Width 64] [-Height 64] [-Bounces 3] [-Seed 1] [-Samples 1] [-NoShadows]
```

`-Samples N` renders N samples per pixel on the chip (seeds Seed..Seed+N−1, summed in `rt_frame_accum`, averaged on readback); the reference averages FakePGA's samples the same way. The testbench also checks every byte read back against `(sum + N/2) / N` of the on-chip sums.

To test a scene from Unity instead, export it with FakePGA's **Export FPGA scene** (it writes `FpgaExport/` with `scene.bin`, FakePGA's reference image of the same view averaged over the same seeds, and `params.txt`) and run `.\FPGA\testcases\run_raytrace.ps1 -ExportDir FpgaExport`. `RtReference split-bin` turns `scene.bin` into the testbench inputs; the rest is the same. `-Renders N` sends the render command N times without a reset, as the board does between BTNC presses, and compares every frame with the reference.

1. `RtReference scene` builds the test scene, constructs its BVH with `BvhCore.Build` (the builder the Unity `BVH` component uses), finds the lights, and encodes the UART load and render commands with `FpgaProtocol`. It renders the reference image with `FakePGACore.TracePixel`, the per-pixel code FakePGA runs, using the same seed.
2. `raytrace_tb` drives those bytes into `rt_system` (parser, scene memories, and accelerator core, without the bit-level UART), waits for the light list and the render, reads the frame back with the `READ_FRAME` command, and checks the `STATUS` response.
3. `RtReference compare` computes the normalized linear-RGB MSE over channels scaled to `[0, 1]`, the maximum per-channel error, and the fraction of pixels off by more than 0.1. It writes `fpga.ppm` and `comparison.ppm` (reference | FPGA | error × 4) next to the scene files. The test fails when MSE exceeds `-MaxMse` (default 0.002) or more than `-MaxBadFraction` (default 1%) of pixels are off.

Sampling is deterministic: every random number is a hash of pixel, seed, bounce, and stream (`RtSampling`), computed identically in C# and RTL. The two images therefore show the same noise, and the remaining differences come from Q16.16 versus float arithmetic. Most pixels agree to within a few 8-bit levels. Isolated pixels can differ completely where a path's outcome is decided at a geometric edge: a ray landing on the seam between two triangles, or a jittered direction grazing a light's edge.

The cornell scene is a closed room with a ceiling light, a glossy smooth-shaded sphere (interpolated normals), and a rotated box: 376 triangles, 751 BVH nodes, 3 bounces with shadow rays. `simple` (16 triangles) is for quick checks.

Debugging aids: `RtReference scene <dir> ... --trace-pixel N` prints the reference path of pixel N bounce by bounce in Q16.16 units, and the simulation plus-argument `+trace=N` prints the RTL's shading jobs, results, and traversal results for the same pixel.

## Unit differential tests

| Runner | RTL | C# reference | Checks |
| --- | --- | --- | --- |
| `run_moller_trumbore.ps1` | `moller_trumbore_q16` (pipelined, 1 triangle/clock) | `MollerTrumboreMath` via `MollerTrumboreReference` | Hit/miss exactly; on hits t, u, v within 8 Q16.16 LSB. Interior, edge and vertex hits, misses, parallel and degenerate triangles, reversed rays, random geometry. |
| `run_aabb.ps1` | `rt_ray_inv` + `aabb_intersect_q16` (pipelined, 1 box/clock) | `AabbRayMath` via `AabbReference` | Hit/miss exactly; entry distance within 8 LSB. Parallel rays on and off a face, inside-box origins, tangent hits, negative directions, distance clipping. |
| `run_closest_hit.ps1` | `closest_hit_q16` | `ClosestHitMath` via `ClosestHitReference` | Misses, non-positive and farther candidates leave the state unchanged; nearer positive hits replace it. |
| `run_perturb.ps1` | `rt_perturb` (cone jitter, 1 ray/clock) | `RtSampling.PerturbDirection` via `RtReference perturb-vectors` | Each output component within 40 LSB over axis-aligned, downward, and random axes and all smoothness values. |

Inputs and outputs are signed Q16.16 (range about ±32768). The pipelined units are fed one case per clock and results are matched by tag, which also checks that the pipelines accept back-to-back work.

## UART load/readback

```powershell
.\FPGA\testcases\run_verilator.ps1
```

Builds `sceneloading_tb` against the full `top` (UART PHY, parser, memories, and accelerator). It loads records over the UART into the BVH-node, triangle, and material memories, filling each to capacity, checks the `load_done` pulse, then reads back and byte-compares the first, middle, and last records of each memory. It simulates `top` with `CLK_HZ = 100_000_000`, which uses the board oscillator directly (the MMCM for other clocks is not simulated by Verilator).

## Netlist check of the traversal engine

```powershell
.\FPGA\testcases\run_netlist_replay.ps1 [-ExportDir <export>] [-Scene cornell] [-Width 64] [-Height 64] [-Bounces 1] [-NoShadows]
```

Every test above simulates the RTL, so none can see synthesis building something different. This one checks `rt_traversal` as Vivado builds it:

1. `raytrace_tb`, compiled with `RECORD_TRAV`, renders the scene once and writes `trav_io.txt`: every input and output of `rt_traversal` on every clock of the render.
2. `synth_traversal_netlist.tcl` synthesizes `rt_traversal` out of context with the build's own options (`FPGA/synth_options.tcl`) and writes a functional-simulation netlist.
3. `trav_replay_tb.sv` drives the netlist with the recorded inputs in Vivado's xsim and compares its outputs every clock: results when `done_valid` is set, memory addresses always. It prints `MATCH`, or the first clocks that differ with the values on both sides.

It needs Vivado on `PATH` as well as Verilator and .NET, and takes 15–20 minutes, so `run_all.ps1` does not include it. Run it after changing the traversal engine or the synthesis options. It found the miscompile that `-flatten_hierarchy none` fixes: with Vivado's default flattening, the netlist diverged from the RTL after about 1,100 clocks of a render, which on the board lost about 30% of primary hits.
