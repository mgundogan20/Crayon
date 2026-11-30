# Crayon

Crayon is a ray tracer with two implementations of the same algorithm:

- **FakePGA**, a software path tracer in Unity.
- A **pipelined ray-tracing accelerator** in Verilog for the Artix-7 on a Nexys 4 DDR / Nexys A7-100T.

Both build a bounding volume hierarchy (BVH), trace triangle meshes with the Möller–Trumbore test, and support emissive materials, diffuse lighting, shadow rays to emissive triangles, and smoothness-controlled glossy and mirror reflections, with Monte Carlo sampling.

FakePGA is the reference: its per-ray code has no Unity dependency and is shared, unchanged, by Unity, by the interactive demo, and by the tools that check the hardware. The FPGA loads a scene over UART, renders a full frame in hardware, and sends it back. Under Verilator its frames match FakePGA's with a normalized MSE of about 5×10⁻⁴. On a Nexys A7-100T it runs at 75 MHz and reproduces the RTL simulation bit for bit.

**Contents:**

- [How to use](#how-to-use): the demo, FakePGA in your own scene, simulating the FPGA, building, running on the board, comparing images.
- [What the FPGA loads](#what-the-fpga-loads): scene data, render settings and their defaults, fixed hardware parameters, limits.
- [Ray-tracing algorithm](#ray-tracing-algorithm).
- [FPGA accelerator](#fpga-accelerator): [architecture](#architecture): how pixels share the two pipelines, clock-by-clock details, module map; measured results, UART protocol.
- [Verification](#verification).
- [Files and how they relate](#files-and-how-they-relate).

## How to use

### Requirements

| For | You need |
| --- | --- |
| The Unity demo and FakePGA | Unity **6000.3.25f1** |
| Simulating the FPGA and comparing with FakePGA | .NET SDK (10 or later) and Verilator with its C++ toolchain, on `PATH` or the MSYS2 UCRT64 package at `D:\msys64` (which also needs Python 3 inside MSYS2) |
| Building the bitstream | Xilinx Vivado (tested with 2024.2) with Artix-7 support |
| Running on the board | A Nexys 4 DDR / Nexys A7-100T over USB, Python 3 with `pyserial` |

Commands below run from the repository root, in PowerShell unless noted.

### 1. Run the demo in Unity

1. Open the project in Unity and choose **RTCore → Prepare Traversal Demo**. This builds and opens `Assets/Scenes/TI_Shading_Demo.unity`:
   - A rough floor and back wall.
   - A mirror sphere, a near-mirror box, and a glossy cylinder.
   - An emissive ceiling panel and a dim background.
   - A camera tagged `RTcam`.
2. Press **Play**. The demo renders with FakePGA's exact code. The image starts at one sample per pixel and refines as samples accumulate, so you can watch the Monte Carlo noise fade.
3. Change settings live on the `TI_Shading_Demo` object (**Settings** in the Inspector): resolution, bounces, shadow rays, seed, samples, view mode.
4. Fly the camera in the Game view: hold the **right mouse button** and move the mouse to look, **W A S D** to move, **Q / E** down and up, **Shift** to go faster, and the **mouse wheel** to change speed. The render restarts as you move, so the image is noisy while moving and sharpens when you stop. In the FPGA modes, press **R** to render the new view.
5. Keys in the Game view (click it first):

   | Key | Action |
   | --- | --- |
   | 1–5 | Path traced, material color, shading normal, depth, traversal cost |
   | 7 | Noise experiment: renders a converged target, then plots error vs samples |
   | C | Capture the current image as the target |
   | U | Capture Unity's own render of the view (built-in shaders) as the target, for before/after comparison |
   | 6 | Show the target image (press again to return) |
   | H | Error heatmap |
   | X | Clear the target |
   | Tab | Material colors side by side |
   | R | Rebuild the scene and restart |

The panel in the top-left shows the time per sample and the error against the target (RMS %, MSE, PSNR). Details and measured numbers: [RTTraversalDemo.md](RTTraversalDemo.md).

**Other scenes and the FPGA renderer, from the demo.** Under **Settings → Scene and renderer** on `TI_Shading_Demo`, which you can change in Play mode:

- **Scene**:
  - `Scene Objects`: the objects in the Unity scene.
  - `Cornell Box`: red and green walls, a ceiling light, a mirror sphere, and a tall box.
  - `Smoothness Spheres`: four spheres from rough to mirror.
  - `Simple`: a floor, a light, and one box; the fastest.
- **Renderer**:
  - `FakePGA`: software, the default.
  - `Fpga Simulation`: renders the scene on the Verilator model of the RTL. It needs the simulation requirements above. The first run compiles the model (1–3 minutes); later runs reuse it and take seconds.
  - `Fpga Board`: renders on a programmed board over UART. Set **Serial Port** and **Python**, which needs `pyserial`.

In both FPGA modes the demo exports the scene and camera at **Fpga Height** rows (72 by default) with **Fpga Samples** samples per pixel (8 by default, up to 256). The FPGA renders and averages all the samples itself, and the demo reads back only the averaged frame. The demo also renders FakePGA's image of the same view over the same seeds as the target, and shows the FPGA's frame with its MSE against that target. It also shows the render time in clocks (simulation only). **Tab** shows the two images side by side. Failures show in the panel with a hint, such as a missing `pyserial`, a wrong port, or a board that was not programmed. Measured in the simulation, with 3 bounces and shadow rays:

| Scene | Samples | Clocks | MSE vs FakePGA |
| --- | --- | --- | --- |
| Simple | 1 | 246,506 | 1.3e-4 |
| Cornell Box | 1 | 702,329 | 2.5e-4 |
| Simple | 8 | 1,963,057 (19.6 ms) | 5.2e-5 |
| Cornell Box | 8 | 5,631,247 (56.3 ms) | 5.5e-5 |

### 2. Use FakePGA in your own scene

A scene for FakePGA needs:

- An `RTObject` on every mesh to trace.
- A `MaterialBox` listing the Unity materials. Index 0 is the background: its emission is what rays that miss pick up. Each `RTObject` uses the index of its renderer's material.
- At least one **emissive** material. FakePGA is lit only by emissive triangles and the background, not by Unity lights.
- A `BVH` component, and a `FakePGA` component on an object tagged `FPGA`.
- A camera tagged `RTcam`.

Press **Play**; FakePGA renders `X_res`×`Y_res` every frame and shows the average of `accumFrames` frames. It has the same metrics panel and keys (**C**, **6**, **H**, **X**) as the demo. Material smoothness (Unity's Smoothness, 0 to 1) sets how glossy a surface is: 1 is a mirror, 0 is rough.

### 3. Simulate the FPGA and compare with FakePGA (no hardware)

Built-in test scenes:

```powershell
.\FPGA\testcases\run_raytrace.ps1                                    # cornell, 64x64, 3 bounces, seed 1
.\FPGA\testcases\run_raytrace.ps1 -Scene simple -Width 32 -Height 32 -Bounces 2 -Seed 5
.\FPGA\testcases\run_raytrace.ps1 -Samples 16                         # 16 samples per pixel, averaged on the chip
```

Your own Unity scene:

1. In Play mode, open the `FakePGA` component's context menu (⋮ in the Inspector) and choose **Export FPGA scene**. This writes `FpgaExport/` in the project root:
   - `scene.bin`: the UART load and render commands.
   - `reference_rgb.hex` and `reference.png`: FakePGA's render of the same view, averaged over the same seeds.
   - `params.txt`: what the compare tool needs.

   The export uses `X_res`, `Y_res`, `num_bounces`, `shadowRaysOn`, the current `frameSeed`, `accumFrames` (as the sample count), and the `RTcam` camera. It refuses scenes that exceed the [FPGA's limits](#limits).
2. Simulate it on the RTL and compare:

   ```powershell
   .\FPGA\testcases\run_raytrace.ps1 -ExportDir FpgaExport
   ```

Each run builds the RTL with Verilator, loads the scene through the UART protocol, renders, reads the frame back, and compares it with FakePGA. It prints the render time in cycles and milliseconds, the rays traced, MSE, and the share of differing pixels. It also writes `comparison.ppm` (FakePGA | FPGA | error × 4) in its `FPGA/testcases/build/...` folder.

To run every test (unit tests, UART test, two renders): `.\FPGA\testcases\run_all.ps1`.

### 4. Build the bitstream (optional: a prebuilt one is committed)

A bitstream that meets timing is committed in **`FPGA/bitstream/top.bit`**. `FPGA/bitstream/BUILD_INFO.txt` records when and how it was built, its timing and utilization, and a hash of every RTL and constraints file it came from. Check that it still matches the current sources:

```text
python FPGA/bitstream_info.py check
```

To build your own after changing the RTL:

```text
vivado -mode batch -source FPGA/vivadoSynth.tcl
```

This synthesizes, places, routes, and writes `FPGA/output/top.bit`, timing, power, and utilization reports, and a routed checkpoint. `FPGA/output/` is git-ignored scratch, overwritten by every build; add `-tclargs --output_dir <path>` to choose another folder, and `--clk_hz <Hz> --baud <rate>` to override `top.v`'s clock and UART baud (the clock must be a whole multiple of the baud). It takes about 15 minutes; check `post_impl_timing.rpt` for "All user specified timing constraints are met". To update the committed bitstream with your build, run `python FPGA/bitstream_info.py publish`. It refuses builds that miss timing, and rewrites `BUILD_INFO.txt`; commit both files afterwards. `--from <build folder> --name <name>` publishes another build as `FPGA/bitstream/<name>.bit` with its own `<name>.BUILD_INFO.txt`.

A second, faster bitstream is committed as **`FPGA/bitstream/top_96MHz.bit`**: 96 MHz core clock and a 12 Mbaud UART (the board's USB-UART maximum; 96 MHz is the fastest MMCM clock that divides 12 Mbaud exactly), built with `--clk_hz 96000000 --baud 12000000`. It meets timing with almost no margin (WNS +0.005 ns) and **has not been tested on a board yet**; `top.bit` (75 MHz, 3 Mbaud) is the tested build. Program it with `vivado -mode batch -source FPGA/vivadoBitstream.tcl -tclargs --bitstream FPGA/bitstream/top_96MHz.bit`. The Unity demo finds either build on its own (it tries 12 Mbaud, then 3 Mbaud); for `fpga_render.py` pass `--baud 12000000 --clock-mhz 96`.

Synthesis keeps the module hierarchy (`-flatten_hierarchy none`, set in `FPGA/synth_options.tcl`). With Vivado's default, its optimizations across module boundaries miscompiled the traversal engine: RTL simulation passed, but on the board about 30% of primary hits were lost. After changing the traversal engine or the synthesis options, run the netlist check (`run_netlist_replay.ps1`, see [Verification](#verification)) before trusting a build.

### 5. Render on the board and compare

1. Program the board:

   ```text
   vivado -mode batch -source FPGA/vivadoBitstream.tcl -tclargs --bitstream FPGA/output/top.bit
   ```

   The script programs `FPGA/output/top.bit` if you built one, and otherwise the prebuilt `FPGA/bitstream/top.bit`. `--bitstream <file>` picks a specific file. Press BTNC (reset) once afterwards.

   This loads the design over JTAG, so it is lost at power-off. To keep it, add `--flash` (e.g. `-tclargs --flash`, combinable with `--bitstream`): the script writes the bitstream to the board's QSPI flash, and the FPGA loads it at every power-up. Set jumper JP1 (MODE) to **QSPI** for this. Flashing takes a minute or two; if your board revision has a different flash chip, pass `--flash_part <name>` (e.g. `mt25ql128-spi-x1_x2_x4`).
2. Export a scene from Unity (step 3), or use `scene.bin` from a built-in scene: `dotnet run --project FPGA/testcases/RtReference -- scene <dir>`.
3. Render it:

   ```text
   python FPGA/host/fpga_render.py FpgaExport/scene.bin --port COM5
   ```

   The script:
   - Loads the scene, waits for the light list, and starts the render.
   - Prints the hardware render time (cycles, and time at the 75 MHz core clock; `--clock-mhz` for another build).
   - Reads the averaged frame back and writes `fpga.ppm` and `fpga_rgb.hex` next to `scene.bin`.

   LED LD1 is lit while the board builds the light list or renders. LD0 carries the one-clock `load_done` pulse, which is too short to see. If Windows assigns another COM port, pass `--port`.
4. Compare with FakePGA:

   ```text
   dotnet run --project FPGA/testcases/RtReference -- compare FpgaExport
   ```

   This prints MSE, maximum error, and the share of pixels off by more than 0.1, and writes `comparison.ppm` (FakePGA | FPGA | error × 4) into the folder.

### Reading a comparison

- **MSE** is `sum((reference - FPGA)^2) / (3 * width * height)` with channels in `[0, 1]`. The tests pass below 0.002 with at most 1% of pixels off by more than 0.1; typical results are about 5×10⁻⁴ and 0.2–0.3%.
- **Noise is not the cause of differences.** Both sides use the same seeded random numbers, so they produce the *same* noise.
- **What does differ:** Q16.16 fixed point against float. Most pixels agree within a few 8-bit levels. Isolated pixels can differ completely where a path's outcome is decided at a geometric edge, for example a ray landing exactly on the seam between two triangles.
- **In the demo,** the comparison is against a captured target instead: error there measures how far a render is from that target. Use key 7 to measure noise against a converged image.

## What the FPGA loads

After reset the FPGA holds no scene and renders nothing. A host first sends a **load** command and then a **render** command (both built by `FpgaProtocol.cs`), and can then read the frame back.

### Scene data (load command)

| Data | Contents | Where it comes from |
| --- | --- | --- |
| BVH nodes | `left`, `right`, `id`, Morton code, box min and max; root last; leaves have `left = right = -1` and `id` = triangle index | `BvhCore.Build`, the builder FakePGA's `BVH` component uses |
| Triangles | material index; `V0`, edges `E1`, `E2`; vertex normals `N0`, `N1`, `N2` (world space) | `RTObject` meshes via `FakePGA.GatherScene`, or the built-in scenes |
| Materials | smoothness (0–255), emission RGB, diffuse RGB; index 0 is the background | `MaterialBox`, or the built-in scenes |

All geometry and colors are signed Q16.16 fixed point. After a load, the FPGA builds its **light list** itself: every triangle with a non-background, emissive material, in triangle order, with its centroid precomputed. That is the same list FakePGA builds.

### Render settings (render command)

| Setting | Meaning | Unity export (`FakePGA`) | Built-in scenes (`RtReference scene`) |
| --- | --- | --- | --- |
| Camera origin and basis | position, forward, right, up | `RTcam` transform | origin (0, 0, −6), looking along +z |
| Field of view | vertical; sent as radians per pixel (fov / height) | `RTcam` Camera field of view | 40° (`--fov`) |
| Resolution | width × height | `X_res` × `Y_res` | 64 × 64 (`--width`, `--height`) |
| Bounces | path length | `num_bounces` (default 3) | 3 (`--bounces`) |
| Shadow rays | direct light toward a random emissive triangle at each hit | `shadowRaysOn` (default on) | on (`--no-shadows` turns them off) |
| Seed | selects the random numbers; the same seed gives the same image | current `frameSeed` (default 1, advances every frame unless `advanceSeedEachFrame` is off) | 1 (`--seed`) |
| Samples | samples per pixel, 1–256 | `accumFrames` (default 2); the demo's **Fpga Samples** | 1 (`--samples`, `run_raytrace.ps1 -Samples`) |

**Samples are rendered and averaged on the FPGA.** For N samples, `rt_core` renders the frame N times with seeds seed, seed+1, …, seed+N−1, the same seeds FakePGA uses for its frames. Each pass's 8-bit pixel is added to 16-bit per-channel sums in the frame buffer (`rt_frame_accum`). READ_FRAME returns `(sum + N/2) / N` per channel, so the host reads one averaged frame, whatever N is. The division is a multiply by `ceil(2^24 / N)`, computed once per render; it is exact for every possible sum. The cycle count in the status covers all passes.

The reference image (`FpgaExport.ReferenceImage`) averages FakePGA's samples the same way: each sample is rounded to 8 bits, then averaged. FakePGA's own on-screen image averages unrounded colors. The two differ only where single samples are brighter than 1, for example a bright reflection of the light in one sample out of N.

Built-in scenes:

- `cornell`: a closed room with red and green side walls, a ceiling light, a glossy smooth-shaded sphere, and a rotated box. 376 triangles, 751 nodes.
- `simple`: a floor, a light, and a box. 16 triangles.

### Fixed in the hardware

| Parameter | Value |
| --- | --- |
| Clock, UART | 75 MHz core clock (an MMCM from the board's 100 MHz oscillator; `CLK_HZ` in `top.v`); USB-UART 3,000,000 baud, 8N1. `top_96MHz.bit`: 96 MHz, 12,000,000 baud |
| Number format | signed Q16.16 (Q10.22 inside the triangle test); colors written as 8-bit RGB, clamped to [0, 1] |
| Parallelism | 32 rays in flight; each clock: 2 box tests, 1 triangle test, 1 stack pop, 1 shading job |
| Traversal stack | 32 entries per ray (status bit 3 reports an overflow) |
| Sampling constants (same as FakePGA) | primary-ray jitter 0.001 rad; bounce cone (π/256)·(255 − smoothness); 1,024 azimuth steps; surface offset 1e-4; shadow length × 1.001 |

### Limits

The FPGA holds at most:

- 4,095 BVH nodes, 2,047 triangles, and 16 materials.
- 16,384 pixels (for example 128 × 128, or about 170 × 96 at 16:9), with each side at most 256.
- 7 bounces.
- 256 samples per pixel.

Keep geometry within about ±16 units; the BVH's Morton codes assume a scene box of ±5. The host must wait for "scene ready" (status bit 0) before rendering, and must not load while a render is running. `FpgaProtocol.CheckLimits` checks a scene and its settings against all of this, and FakePGA's exporter calls it.

### Changing settings: at run time or by rebuilding

Most settings travel in the **render command**, so changing them needs no new bitstream:

| To change | Where | Range |
| --- | --- | --- |
| Bounces, shadow rays, seed, samples | Demo **Settings** (Bounces, Shadow Rays, Seed, Fpga Samples); FakePGA's `num_bounces`, `shadowRaysOn`, `frameSeed`, `accumFrames` before exporting; `run_raytrace.ps1 -Bounces -NoShadows -Seed -Samples` | 0–7 bounces, 1–256 samples |
| Resolution | Demo **Fpga Height** (width follows the Game view); FakePGA's `X_res`, `Y_res`; `run_raytrace.ps1 -Width -Height` | up to 16,384 pixels, 256 per side |
| Camera, field of view | the `RTcam` camera | |
| Scene | Demo **Scene**, or any Unity scene within the [limits](#limits) (sent by the load command) | |

The limits themselves are **build-time parameters**. To change one, edit the RTL parameter, keep the host side in step, re-run the tests, and rebuild the bitstream ([step 4](#4-build-the-bitstream-optional-a-prebuilt-one-is-committed)):

| Limit | RTL parameter | Also update | Cost |
| --- | --- | --- | --- |
| Pixels in the frame buffer | `fb_address_bits` in `top.v` (14 = 16,384; 15 = 32,768) | `FpgaProtocol.MaxPixels`; the `frame_pixels` width in `rt_core.v` if above 16 bits | about 11 more block RAMs per doubling (48 bits per pixel) |
| Samples per pixel | the 16-bit sums in `rt_frame_accum.v` and the 1–256 check in `rt_core.v` | `FpgaProtocol.MaxSamples`; the reciprocal (exact for sums below 2^16 with a 2^24 scale) | one more bit per channel per doubling (512 samples of 255 need 17-bit sums), so about 1 more block RAM per bit |
| Bounces | the 3-bit `bounces` register and the `<= 7` check in `rt_core.v` | `FpgaProtocol.MaxBounces` | no extra hardware; longer renders |
| Triangles, nodes, materials | `max_tri_count`, `max_tree_depth`, `max_mat_count` in `top.v` | `FpgaProtocol.MaxTriangles`, `MaxNodes`, `MaxMaterials`; `rtl_files.txt` is unchanged | block RAM: the scene memories and the frame buffer are most of the 120.5 used |
| Rays in flight | `ray_slots`, `ray_slot_bits` in `top.v` | none | more slots hide more latency; each slot has its own stack and state |
| Clock, baud rate | `CLK_HZ`, `BAUD` in `top.v`; the clock constraint in `constraints_nexys.xdc` | `fpga_render.py --baud` | timing must still close |

The board has 135 block RAMs and 240 DSPs; the build uses 120.5 and 237 (see [Measured results](#measured-results)), so the frame buffer and scene memories have the most room to grow, and DSP-heavy changes do not.

## Ray-tracing algorithm

The per-ray algorithm lives in `FakePGACore` (no UnityEngine dependency). It transforms mesh geometry into world space, constructs a per-triangle BVH by Morton-code sorting and recursive splitting (`BvhCore.Build`), then traces each camera ray through that tree. The closest-hit traversal (`BvhCore.ClosestHit`) tests nearer boxes first and prunes boxes farther away than the best hit so far.

```mermaid
flowchart TD
    S([Start frame]) --> A[Prepare scene and build BVH]
    A --> B[Generate primary ray]
    B --> C[Trace through BVH and find closest triangle]
    C --> D{Surface hit?}
    D -- No --> E[Apply background material]
    D -- Yes --> F[Shade hit: emission, diffuse light and shadows; update reflected ray]
    E --> G{More bounces?}
    F --> G
    G -- Yes --> C
    G -- No --> H[Write pixel color]
    H --> I{More primary rays?}
    I -- Yes --> B
    I -- No --> J([Display frame])
```

Each bounce accumulates emission and multiplies the ray's throughput by the material's diffuse color. On a hit it may add direct light: a shadow ray goes to the centroid of a randomly chosen emissive triangle, and the light counts if the first thing it reaches is emissive. The ray then reflects about the interpolated shading normal, jittered inside a cone set by the material's smoothness. This is a simplified Monte Carlo path tracer, not a physically exact one: there is no distance falloff and no BRDF weighting.

Sampling is deterministic (`RtSampling`): every random number is a hash of pixel, frame seed, bounce, and stream. Rays therefore don't depend on thread scheduling, a seed reproduces a frame exactly, and the FPGA computes the same hash bit for bit.

## FPGA accelerator

The synthesizable top is `top` in [FPGA/FPGA.srcs/sources_1/new/top.v](FPGA/FPGA.srcs/sources_1/new/top.v), targeting the Artix-7 `xc7a100tcsg324-1`. An MMCM makes the 75 MHz core clock from the board's 100 MHz oscillator; 75 MHz divides the 3 Mbaud UART exactly (25 clocks per bit). BTNC and the MMCM's lock are synchronized into one reset.

### Architecture

![Two shared assembly lines, 32 pixels in progress](FPGA/docs/overview.svg)

The accelerator has **one shading line** (`rt_shade`) and **one hit-finding line** (`rt_traversal`). All pixels share them; there is no per-pixel hardware.

- **Back and forth between the lines.** A pixel's work alternates between two kinds of job, so it goes back and forth:
  - The shading line makes rays and colors hits.
  - The hit-finding line finds what a ray hits.

  The scheduler (`rt_scheduler`) moves each pixel to its next stop.
- **32 pixels in progress.** The scheduler holds 32 pixels at a time, each in its own *spot* (called a *slot* in the code). A spot stores that pixel's current ray and the color collected so far.
- **Assembly lines.** A pixel steps on, moves one station per clock, and comes off at the end. A new pixel can step on every clock, so many pixels are inside each line at once, at different stations.
- **Why 32 pixels.** On its own, a pixel would ride a line and then wait tens of clocks for the result. With 32 in progress, someone is almost always ready to ride, so both lines stay busy.
- **Taking turns.** When several waiting pixels want the same line on the same clock, one boards and the others follow, in rotating order. The code calls this round-robin arbitration; it guarantees nobody is skipped forever.

#### Details: what happens on each clock

![Pipeline stages, clock by clock](FPGA/docs/pipelines.svg)

This chart zooms in on the two lines; the horizontal axis is clocks.

- **A. Inside the hit-finding line.** It has three small lines:
  - *box*: test the two child boxes of a tree node; back after 16 clocks;
  - *triangle*: test one triangle; 41 clocks;
  - *pop*: take the next saved node; 4 clocks.

  Finding one ray's nearest hit takes many such rides, typically tens.
- **B. Why the 32 pixels overlap.** Eight pixels each start a box ride one clock apart. At clock 10 they are at eight different stations of the same line.
- **C. Inside the shading line.** Its 94 stations, with the work that happens side by side, for example both normals at once, or the shadow ray alongside the next bounce's direction.

The chart is generated from the RTL's stage timings by `FPGA/docs/gen_pipelines.py`.

#### Details: which module contains which

![FPGA module hierarchy](FPGA/docs/hierarchy.svg)

This is a map of the Verilog modules: boxes inside boxes show which module contains which, with each module's file and job.

The same hierarchy as a module-instance tree (`x2` = two instances):

```text
top                                   top.v
├── uart_rx, uart_tx                  system/          serial pins <-> bytes
└── rt_system                         system/          byte interface: everything except the UART pins
    ├── uart_parser                   system/          protocol commands
    ├── bvh_mem, tri_mem, mat_mem     memory/          scene memories (node/triangle: dual-port)
    └── rt_core                       core/            render parameters, status, the units below
        ├── rt_scheduler              core/            32 ray slots; 4 x rt_rr_arb
        ├── rt_traversal              traversal/       BVH closest-hit engine; 4 x rt_rr_arb; per-slot stacks
        │   ├── rt_ray_inv            traversal/       3 x rt_recip: 1/direction once per ray
        │   ├── aabb_intersect_q16 x2 traversal/       slab tests for both children of a node
        │   ├── moller_trumbore_q16   traversal/       triangle test; 1 x rt_recip
        │   └── closest_hit_q16       traversal/       nearest-hit update
        ├── rt_shade                  shading/         ray generation + shading, 1 ray/clock
        │   ├── rt_hash x3            shading/         random numbers (light pick, cone, azimuth)
        │   ├── rt_blocknorm3 x2      shading/         edge scaling for the face normal
        │   ├── rt_normalize3 x3      shading/         shading normal, face normal, light direction; 1 x rt_rsqrt each
        │   ├── rt_perturb            shading/         cone jitter; 1 x rt_recip, 1 x rt_rsqrt, azimuth table
        │   └── rt_cone_lut           arith/rt_luts.v  cone size per smoothness
        ├── rt_light_builder          core/            light list after each load
        ├── rt_mat_cache              core/            decoded materials, 4 read ports
        ├── rt_dpram                  memory/          light list
        └── rt_frame_accum            memory/          frame buffer: sums samples, reads back the average
```

Every pipelined unit is built from the `arith/` blocks: `rt_mul` (DSP multiplier), delay lines, `rt_recip`, `rt_rsqrt`, and the generated tables in `rt_luts.v`.

How the design reuses data instead of recomputing or refetching it:

- **Per-ray constants:** each ray's inverse direction is computed once at ray start and reused by every box test.
- **Node fetches:** both child boxes come from one dual-port memory access.
- **Stack entries:** each entry holds the child pointers already decoded from the node record, so a pop never re-reads node memory.
- **Shadow rays:** the material id is captured together with the closest hit, so a shadow ray needs no extra triangle fetch to decide visibility.
- **Light list:** centroids are computed once per scene load, not per shadow ray.
- **Shortcuts:** a missed ray is unchanged, so later bounces are shaded as misses without re-tracing. Paths whose throughput reaches zero are retired early.

### Measured results

Simulated with Verilator against the RTL:

| Scene | Render time at 75 MHz | Rays traced | Match with FakePGA |
| --- | --- | --- | --- |
| `cornell`: 376 triangles, 64×64, 3 bounces, 1 sample | 260,748 cycles = 3.48 ms (6.3 Mrays/s) | 21,947 (10,156 of them shadow rays) | MSE 5.0×10⁻⁴, 0.27% of pixels off > 0.1 |
| Unity demo scene (exported): 896 triangles, 64×48, 3 bounces | 194,997 cycles = 2.60 ms (4.3 Mrays/s) | 11,280 (4,352 of them shadow rays) | MSE 4.8×10⁻⁴, 0.16% of pixels off > 0.1 |
| `simple`: 40×24, 3 bounces, 7 samples averaged on the chip | 139,182 cycles = 1.86 ms (19,883 per sample) | 14,082 (3,804 of them shadow rays) | MSE 8.9×10⁻⁵, 0.31% of pixels off > 0.1 |

The traversal engine sustains about 1.05 steps per clock (box steps plus triangle tests) on these scenes.

Implementation (Vivado 2024.1, `xc7a100tcsg324-1`, after place and route; the committed bitstream):

| | |
| --- | --- |
| Timing at 75 MHz | met: worst setup slack +0.721 ns, worst hold slack +0.018 ns, 0 failing endpoints |
| LUTs | 40,996 of 63,400 (65%) |
| Registers | 29,287 of 126,800 (23%) |
| Block RAM tiles | 121.5 of 135 (90%); the 16-bit-per-channel frame buffer is 24 of them |
| DSP48E1 | 237 of 240 (98.75%); 3 are the frame buffer's averaging multipliers |
| On-chip power | 1.46 W (Vivado estimate) |

On the board (Nexys A7-100T), renders are deterministic and match the RTL simulation bit for bit, cycle count included. The worst setup path is now the reset fan-out from the reset synchronizer, not logic. The design also met timing at 100 MHz (+0.005 ns, with `phys_opt_design` after placement and routing), but with no margin; 75 MHz keeps the UART exact and leaves room. Slot arbitration, closest-hit updates, and bounce completion are each split over registered stages for timing; this costs about 5% in cycles.

### UART protocol

Every command starts with `A5`. Multi-byte fields are little-endian; geometry and colors are signed Q16.16. [FpgaProtocol.cs](Assets/Scripts/Fpga/FpgaProtocol.cs) is the host-side encoder.

| Command | Payload | Response |
| --- | --- | --- |
| `A5 5A` load | node count (u16), triangle count (u16), material count (u8), then the records | none (`load_done` pulse; the light list is then built) |
| `A5 5B` / `5C` / `5D` fetch | node / triangle / material address | that record |
| `A5 5E` render | origin, forward, right, up (3×Q16.16 each), delta (radians per pixel, Q0.32), xRes, yRes (u16), bounces (u8), flags (u8, bit 0 = shadow rays), seed (u32), samples (u16, 1–256): 64 bytes | none |
| `A5 5F` read frame | none | xRes·yRes × {R, G, B}, pixel index `y·xRes + x` (y = 0 at the bottom) |
| `A5 60` status | none | status (u8), cycles of the last render (u32) |

Record sizes: node 40 bytes, triangle 76 bytes, material 25 bytes.

Status bits:

| Bit | Meaning |
| --- | --- |
| 0 | scene ready |
| 1 | busy |
| 2 | frame valid |
| 3 | traversal stack overflow |
| 4 | render rejected |

## Verification

All tests compare the RTL with the C# code FakePGA runs. `.\FPGA\testcases\run_all.ps1` runs them all:

- **End-to-end renders** (`run_raytrace.ps1`): built-in or Unity-exported scenes go through the UART protocol into the RTL. The frame is read back and compared with FakePGA's image as described above. `-Renders N` renders N times without a reset, as the board does between BTNC presses, and compares every frame.
- **Unit differential tests:** Möller–Trumbore, the AABB slab test, the closest-hit update, and ray perturbation, each against its C# counterpart, with the pipelines fed one case per clock.
- **UART load/readback** of the full `top`, including the UART PHY.

RTL simulation cannot see a synthesis miscompile. `.\FPGA\testcases\run_netlist_replay.ps1` (not in `run_all.ps1`: it needs Vivado and takes 15–20 minutes) checks the traversal engine as Vivado builds it. It records every input and output of `rt_traversal` during a Verilator render, synthesizes `rt_traversal` with the build's options, replays the recorded inputs into the netlist in Vivado's simulator, and compares the outputs on every clock. It prints `MATCH` or the first clocks that differ. Run it after changing the traversal engine or `FPGA/synth_options.tcl`.

In Unity, the demo's **RTCore → Run Traversal Validation** checks BVH traversal against brute force. The demo's image has also been checked against the `FakePGA` component: 0 of 43,200 pixels differ. Details: [FPGA/testcases/README.md](FPGA/testcases/README.md).

## Files and how they relate

```mermaid
flowchart TB
    subgraph Unity["Unity (Assets/)"]
        C["Components/<br/>FakePGA, RTTraversalDemo, BVH,<br/>RTObject, MaterialBox"]
        D["Diagnostics/<br/>RenderComparison"]
        E["Editor/RTDemoSetup<br/>(builds demo scene)"]
    end
    subgraph Shared["Shared C#, no UnityEngine (Assets/Scripts/Core, Fpga)"]
        K["Core/<br/>FakePGACore, BvhCore, RtSampling,<br/>Data/, Math/"]
        P["Fpga/FpgaProtocol"]
    end
    subgraph Tools["FPGA/testcases"]
        R["RtReference + *Reference projects<br/>(scenes, reference images, vectors, compare, LUTs)"]
        T["Verilator testbenches + run_*.ps1"]
    end
    subgraph HW["FPGA/FPGA.srcs (RTL)"]
        RTL["top → rt_system → rt_core → ..."]
    end
    HOST["FPGA/host/fpga_render.py"]
    C --> K
    C --> P
    C --> D
    E --> C
    R --> K
    R --> P
    R -->|rt_luts.v, test inputs| T
    T --> RTL
    P -->|scene.bin| HOST
    HOST -->|UART| RTL
```

Unity components and the test tools compile the *same* Core files. Unity uses them to render; the tools use them to produce the reference images and test vectors the RTL is checked against. The protocol encoder is shared the same way, so a scene exported from Unity and a scene built by the test tool reach the FPGA in the same format.

### Unity scripts (`Assets/Scripts/`)

```text
Assets/Scripts/
├── Components/          Unity MonoBehaviours: what you add to GameObjects
│   ├── FakePGA.cs           software reference renderer (top level); scene gathering; FPGA exporter
│   ├── RTTraversalDemo.cs   interactive viewer of FakePGA's renderer (progressive, metrics, noise experiment,
│   │                        scene presets, FPGA simulation/board renderer)
│   ├── DemoScenes.cs        the demo's scene presets (Cornell box, smoothness spheres, simple), built at runtime
│   ├── BVH.cs               builds the scene BVH (BvhCore.Build) for FakePGA
│   ├── RTObject.cs          marks a mesh for ray tracing; world-space triangles (Triangle, Mat types)
│   ├── MaterialBox.cs       material table from Unity materials (index 0 = background)
│   └── CamControl.cs        fly camera (right mouse + WASD/QE); the demo adds it to RTcam
├── Core/                FakePGA's algorithm, no UnityEngine; also compiled by FPGA/testcases
│   ├── FakePGACore.cs       per-ray algorithm: primary rays, bounce, shading, shadow rays (TracePixel)
│   ├── BvhCore.cs           BVH construction and closest-hit traversal
│   ├── RtSampling.cs        deterministic sampling: hash, light pick, cone jitter (mirrored in the RTL)
│   ├── Data/
│   │   ├── RtTypes.cs           scene, triangle, material, node, camera, ray, and hit structures
│   │   └── RayVector3.cs        plain 3-component vector
│   └── Math/                intersection math, each mirrored by an RTL unit and tested against it
│       ├── MollerTrumboreMath.cs   ray/triangle  -> moller_trumbore_q16.v
│       ├── AabbRayMath.cs          ray/box       -> aabb_intersect_q16.v
│       └── ClosestHitMath.cs       nearest hit   -> closest_hit_q16.v
├── Fpga/
│   ├── FpgaProtocol.cs      UART protocol encoder and FPGA limits (CheckLimits)
│   ├── FpgaExport.cs        writes scene.bin, params.txt, and the reference image (FakePGA exporter, demo)
│   └── FpgaJob.cs           runs run_raytrace.ps1 or host/fpga_render.py in the background for the demo
└── Diagnostics/
    └── RenderComparison.cs  MSE, PSNR, error heatmap, and target image for the on-screen panel
```

Other Unity files: [Assets/Editor/RTDemoSetup.cs](Assets/Editor/RTDemoSetup.cs) (the **RTCore** menu: builds the demo scene and runs its validation), `Assets/Scenes/` (scenes), and `Assets/Materials/` (materials; `demo_light.mat` is created for the demo's light panel).

### RTL (`FPGA/FPGA.srcs/sources_1/new/`)

```text
FPGA/FPGA.srcs/sources_1/new/
├── top.v                    board top level: UART PHY, LEDs, rt_system
├── system/                  system wrapper and host I/O
│   ├── rt_system.v              parser, scene memories, and core on a byte interface
│   ├── uart_parser.v            protocol commands: load, fetch, render, read frame, status
│   └── uart_rx.v, uart_tx.v     8N1 UART receiver and transmitter
├── memory/                  storage
│   ├── bvh_mem.v, tri_mem.v     node and triangle memories (dual-port: loader/traversal + second reader)
│   ├── mat_mem.v                material records (for readback)
│   ├── rt_dpram.v               generic dual-port RAM: light list
│   └── rt_frame_accum.v         frame buffer: sums the samples on the chip, reads back their average
├── core/                    accelerator control (counterpart of FakePGA.cs / FakePGACore.TracePixel)
│   ├── rt_core.v                render parameters, status; instantiates the units
│   ├── rt_scheduler.v           32 ray slots: pixel dispatch, bounce sequencing, frame-buffer writes
│   ├── rt_light_builder.v       light list with precomputed centroids, after each load
│   └── rt_mat_cache.v           decoded materials with four read ports
├── traversal/               BVH traversal (counterpart of BvhCore.ClosestHit and Core/Math/)
│   ├── rt_traversal.v           multithreaded closest-hit engine with per-slot stacks
│   ├── aabb_intersect_q16.v     pipelined slab test (x2), and rt_ray_inv (per-ray inverse direction)
│   ├── moller_trumbore_q16.v    pipelined ray/triangle test
│   └── closest_hit_q16.v        closest-candidate update
├── shading/                 ray generation and shading (counterpart of FakePGACore.Bounce, RtSampling)
│   ├── rt_shade.v               primary rays and per-hit shading, one ray per clock
│   ├── rt_perturb.v             cone jitter of primary and reflected rays
│   ├── rt_normalize3.v          vector normalization (and rt_blocknorm3)
│   └── rt_hash.v                sampling hash (same as RtSampling.Hash)
└── arith/                   shared arithmetic
    ├── rt_prims.v               pipelined multiplier, delay lines, round-robin arbiter
    ├── rt_recip.v, rt_rsqrt.v   reciprocal and reciprocal square root (table seed + Newton-Raphson)
    └── rt_luts.v                GENERATED lookup tables (do not edit; see below)
```

The folders follow the module hierarchy; see [Architecture](#architecture) for the diagram and the instance tree.

**File list:** `FPGA/rtl_files.txt` lists every RTL file once. `vivadoSynth.tcl` and the Verilator runners read it. After adding, removing, or moving an RTL file, update the list and run `python FPGA/update_xpr.py`, so `FPGA/FPGA.xpr` (the Vivado GUI project) builds the same design.

Constraints: `FPGA/FPGA.srcs/constrs_1/new/constraints_nexys.xdc` (clock, reset, UART, LEDs). Build files:

- `FPGA/vivadoSynth.tcl`: synthesis, implementation, reports, bitstream, written to `FPGA/output/` (git-ignored).
- `FPGA/synth_options.tcl`: the `synth_design` options, shared by the build and the netlist check (`-flatten_hierarchy none`, and why).
- `FPGA/vivadoBitstream.tcl`: program the board (your build, or the prebuilt bitstream).
- `FPGA/bitstream/top.bit` and `BUILD_INFO.txt`: the committed prebuilt bitstream and what it was built from.
- `FPGA/bitstream_info.py`: `check` whether the prebuilt bitstream matches the current sources (moved files with unchanged contents still match); `publish` a new build into `FPGA/bitstream/`.
- `FPGA/rtl_files.txt` and `FPGA/update_xpr.py`: the shared RTL file list, and the script that syncs `FPGA.xpr` with it.
- `FPGA/docs/`: the architecture diagrams. `overview.svg` and `hierarchy.svg` are hand-written SVG, so update them when modules change. `pipelines.svg` is generated by `gen_pipelines.py`.

`rt_luts.v` is generated from `RtSampling`. Regenerate it if the sampling constants change:

```text
dotnet run --project FPGA/testcases/RtReference -- luts FPGA/FPGA.srcs/sources_1/new/arith/rt_luts.v
```

### Tests and tools (`FPGA/testcases/`, `FPGA/host/`)

| File | Role |
| --- | --- |
| `run_all.ps1` | Runs every test below |
| `run_raytrace.ps1` + `raytrace_tb.sv` | End-to-end render on `rt_system`, compared with FakePGA (built-in scenes or `-ExportDir`; `-Renders N` repeats without reset, `-ResultDir` copies the frame out, `-ReuseBuild` skips recompiling) |
| `run_netlist_replay.ps1` + `synth_traversal_netlist.tcl` + `trav_replay_tb.sv` | Netlist check: the synthesized `rt_traversal` against a recording of the RTL, clock by clock (needs Vivado; not in `run_all.ps1`) |
| `run_moller_trumbore.ps1`, `run_aabb.ps1`, `run_closest_hit.ps1`, `run_perturb.ps1` + matching `*_tb.sv` | Unit differential tests of the RTL math against the C# |
| `run_verilator.ps1` + `FPGA/FPGA.srcs/sim_1/new/sceneloading_tb.v` | UART load/readback of the full `top` |
| `verilator_common.ps1` | Shared Verilator/MSYS2 build-and-run helpers for the runners |
| `RtReference/` | The main C# tool: `scene` (scene + reference image + UART stream), `compare`, `split-bin` (Unity exports), `luts`, `perturb-vectors` |
| `MollerTrumboreReference/`, `AabbReference/`, `ClosestHitReference/` | Test-vector generators for the unit tests |
| `FPGA/host/fpga_render.py` | Render a scene on the board and save the frame |
| `sceneloader_test.py` (repository root) | Board smoke test: load records and read them back |

More detail on each test: [FPGA/testcases/README.md](FPGA/testcases/README.md). The demo is documented in [RTTraversalDemo.md](RTTraversalDemo.md).
