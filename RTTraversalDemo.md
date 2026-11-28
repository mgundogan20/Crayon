# FakePGA demo

An interactive viewer for FakePGA's path tracer. It has no ray-tracing code of its own:

- **Scene:** `FakePGA.GatherScene` (same triangles in the same order, the `MaterialBox` table, the same lights).
- **Tree:** `BvhCore.Build` (what the `BVH` component builds).
- **Camera:** `FakePGA.CameraFrom`.
- **Pixels:** every pixel is `FakePGACore.TracePixel`.
- **Averaging:** samples are averaged the way FakePGA averages frames: sample k uses seed + k.

With the same scene, camera, resolution, bounces, shadow setting, and seed, the image is the same as FakePGA's, pixel for pixel. This was checked in Unity 6000.3.25f1 by running the `FakePGA` component and the demo side by side: 240×180, 3 bounces, shadow rays, 4 samples, 0 of 43,200 pixels different.

## Run it

1. In Unity, choose **RTCore → Prepare Traversal Demo**. This builds `Assets/Scenes/TI_Shading_Demo.unity` from scratch and opens it. Re-running it overwrites the scene. It contains:
   - A rough gray floor and back wall.
   - A near-mirror red box, a mirror cyan sphere, and a glossy yellow cylinder.
   - An emissive ceiling panel (`Assets/Materials/demo_light.mat`, created on first use).
   - A `MaterialBox` whose index 0 (`sky`) is the background.
   - A camera tagged `RTcam`.
   - The `TI_Shading_Demo` object.

   FakePGA is lit only by emissive triangles and the background material, not by Unity lights. The directional light in the scene affects Unity's own view only.
2. Press **Play**. The image starts from one sample per pixel and refines as samples accumulate, so the Monte Carlo noise visibly fades.

**RTCore → Run Traversal Validation** builds the scene, renders, and checks BVH traversal against brute force on 100 primary rays. In batch mode it exits with code 0 when they agree:

```text
Unity.exe -batchmode -projectPath <project> -executeMethod RTDemoSetup.Test -logFile <log>
```

## Settings

Select `TI_Shading_Demo` and edit **Settings** in the Inspector. In Play mode a change restarts the render, as does moving `RTCam`. From code, change `demo.settings` and call `demo.Restart()`.

| Setting | Effect |
| --- | --- |
| Scene | `SceneObjects` (the Unity scene's RTObjects), `CornellBox`, `SmoothnessSpheres`, or `Simple`. Presets are built at runtime with their own materials and camera; switching back restores the scene's objects, materials, and camera. |
| Renderer | `FakePGA` (software), `FpgaSimulation` (Verilator model of the RTL), or `FpgaBoard` (programmed board over UART). See [FPGA renderer](#fpga-renderer). |
| Fpga Height, Fpga Samples, Serial Port, Python | FPGA image rows (8–256, default 72; lowered to fit 16,384 pixels, about 96 rows at 16:9), samples per pixel rendered and averaged on the FPGA (1–256, default 8), the board's COM port, and the Python with `pyserial` used for the board. |
| Height | Image rows; width follows the Game view's aspect. |
| Bounces | Bounces per path (`FakePGA.num_bounces`). 0 shows only emitters and background; more bounces add indirect light and reflections of reflections. |
| Shadow Rays | Direct light toward a random emissive triangle at every hit (`FakePGA.shadowRaysOn`). Without them, light is found only when a bounce happens to hit the panel, which is much noisier. |
| Seed | Seed of the first sample (`FakePGA.frameSeed`); the same seed reproduces the same image. |
| Samples | How many samples to average (FakePGA's `accumFrames`). |
| Target Samples, Experiment Samples | Size of the converged target and of the measured run for the noise experiment (key 7). |
| Progressive | Add one sample per frame and show the image as it converges; off renders all samples before showing. |
| View Mode | `PathTraced` or diagnostic views of FakePGA's primary rays (each traced once through the same `BvhCore` traversal): `MaterialColor`, `ShadingNormal`, `Depth`, and `TraversalCost`. `TraversalCost` shows slab and triangle tests per pixel relative to testing every triangle. |
| Fly Camera | Add the fly camera (`CamControl`) to `RTcam` in Play mode. |
| Auto Render, Save Image, Log Stats, Show Metrics, Show Error Heatmap | Live restarts, `RTDemoComparison.png` when the target is reached, Console statistics, the on-screen panel, and the error heatmap. |

Material smoothness comes from each Unity material's Smoothness: 1 is a mirror and 0 is rough. Edit the materials and press **R** to rebuild the scene.

**Camera:** hold the **right mouse button** and move the mouse to look; **W A S D** move, **Q / E** down and up, **Shift** faster, the **mouse wheel** changes speed (`CamControl`, which the demo adds to `RTcam`; turn it off with **Fly Camera**). Moving restarts the FakePGA render; in the FPGA modes press **R**.

Keys in the Game view (click it first): **1–5** view mode, **6** show the target image (the captured reference; press again to return), **7** run the noise experiment, **Tab** side by side with material colors, **R** rebuild and restart, **C** capture the current image as the target/MSE reference, **X** clear it, **H** error heatmap.

## FPGA renderer

Set **Renderer** to `FpgaSimulation` or `FpgaBoard` and press Play, or change it during Play. The demo:

1. Exports the scene and camera with `FpgaExport.Write` to `<project>/FpgaExport/`: `scene.bin`, `params.txt`, and FakePGA's image as `reference_rgb.hex`. It uses the current bounces, shadow setting, and seed, at **Fpga Height** rows, with **Fpga Samples** in the render command. The FPGA renders the N samples itself (seeds Seed..Seed+N−1), sums them in its frame buffer, and returns the average, so only one frame crosses the UART. The target is FakePGA's image averaged over the same seeds, with each sample rounded to 8 bits first, as on the FPGA. Every preset fits the FPGA's limits (`FpgaProtocol.CheckLimits`); a scene that does not shows the reason in the panel.
2. Runs the render in the background, so the editor stays responsive:
   - Simulation runs `FPGA/testcases/run_raytrace.ps1 -ExportDir FpgaExport -ResultDir FpgaExport -ReuseBuild`. The first run compiles the Verilator model (1–3 minutes), and later runs take seconds.
   - Board runs `python FPGA/host/fpga_render.py FpgaExport/scene.bin --port <Serial Port>`.
3. Shows the FPGA's frame, with FakePGA's image as the target, so the panel gives the MSE between the two, plus the render time in clocks (simulation). **Tab** shows FakePGA | FPGA side by side; **6** shows the target.

The camera does not restart an FPGA render while you move it; press **R** to render again. The noise experiment (key 7) is FakePGA-only. If a render fails, the panel shows the reason with a hint. Examples: `Python has no pyserial. Install it with: python -m pip install pyserial`, a port that cannot be opened, a board that times out (not programmed, or press BTNC to reset), or a missing Verilator or .NET.

Measured in Unity batch mode, 3 bounces, shadow rays, seed 1, Fpga Height 72 (96×72):

| Scene | Renderer | Samples | Clocks | MSE vs FakePGA | Wall time |
| --- | --- | --- | --- | --- | --- |
| Simple | FpgaSimulation | 1 | 246,506 | 1.3e-4 | 25 s (includes compiling the model) |
| CornellBox | FpgaSimulation | 1 | 702,329 | 2.5e-4 | 6 s (model already built) |
| Simple | FpgaSimulation | 8 | 1,963,057 | 5.2e-5 | 31 s (includes recompiling the model after the RTL change) |
| CornellBox | FpgaSimulation | 8 | 5,631,247 | 5.5e-5 | 21 s |

The small MSE comes from fixed point: the RTL uses Q16.16 numbers, and FakePGA uses floats.

## Noise, timing, and MSE

The top-left panel shows the configuration, the current sample count, the time per sample and in total, and, once a target image exists, how far the current render is from it:

- **RMS error** in percent of full brightness (the most readable number).
- **MSE**, `sum((target - image)^2) / (3 * width * height)` with channels in `[0, 1]`, the same definition the FPGA tests use.
- **PSNR**, the largest per-channel error, and the share of pixels off by more than 0.1. That last threshold is large: past a few dozen samples it is close to 0% even while the noise keeps falling.

### Noise experiment (key 7)

Press **7** to measure how noise falls with samples. No setup is needed:

1. A converged target is rendered (**Target Samples**, default 256). It uses an independent seed, so its noise is unrelated to the run being measured.
2. The target is captured, and the render restarts from one sample.
3. After every sample the error against the target is recorded, up to **Experiment Samples** (default 64).

The bottom-right plot shows MSE against samples on log-log axes. White dots are measured; the gray line is the 1/N slope Monte Carlo noise should follow. Press **6** at any time to flip between the target and the current render. Measured in the demo scene (240×180, 3 bounces, shadow rays):

| Samples | 1 | 2 | 4 | 8 | 16 | 32 | 64 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| RMS error | 14.2% | 10.2% | 7.4% | 5.3% | 3.8% | 2.8% | 2.1% |
| MSE | 0.0202 | 0.0103 | 0.0054 | 0.0028 | 0.0015 | 0.0008 | 0.0005 |

Each doubling of samples halves the MSE (noise falls as 1/√samples). The curve flattens slightly toward 64 because the 256-sample target still has a little noise of its own. A sample takes about 27 ms at this size.

### Comparing settings by hand

Press **C** to capture the current image as the target, change a setting (bounces, shadow rays, seed, samples), and read the error. Capture only after the render has reached its sample count; otherwise the target itself is noisy. If nothing changed, the panel says you are comparing the image with itself. **X** clears the target and **H** shows the per-pixel error as a heatmap.

`FakePGA` itself has the same panel and keys (**C**, **6**, **X**, **H**) over its own image.
