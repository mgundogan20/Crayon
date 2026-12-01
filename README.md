# Crayon

Crayon is a path tracer that runs on an FPGA. It is written in Verilog for a Digilent Nexys board at 100 MHz. A C# reference tracer in Unity sits next to it, and the two have a shared job:

- **Unity builds and sends the scene.** It turns meshes and materials into flat records and builds the bounding volume hierarchy (BVH). It then sends everything to the board over UART.
- **The board traces the rays.** It sends the finished pixels back to Unity and can also show them on a VGA monitor.
- **The C# tracer is the reference.** It implements the same algorithm, so every image the board produces can be checked against a known-good CPU render of the same view.

The renderer is a simple path tracer:

- **Primary rays:** one ray per pixel, jittered inside the pixel.
- **Bounces:** up to a fixed number per ray. At each hit the ray takes on the hit material's emission and diffuse color, then reflects about the surface normal inside a cone. The material's smoothness sets the cone's width.
- **Direct light:** a shadow ray goes to a randomly chosen emissive triangle at each bounce (next-event estimation).

## Samples

These scenes are in `Assets/Scenes`, rendered at 500×250 and shown at 2×.

| ![light_in_a_cup](docs/img/render_light_in_a_cup.png)<br>`light_in_a_cup` | ![bust](docs/img/render_bust.png)<br>`bust` |
|---|---|
| ![glowing_orb](docs/img/render_glowing_orb.png)<br>`glowing_orb` | ![SampleScene](docs/img/render_sample_scene.png)<br>`SampleScene` |

## System

![system](docs/img/system.png)

**PC side (Unity, C#):**

1. `MaterialBox` converts Unity materials into compact `Mat` records: diffuse color, emission and a one-byte smoothness.
2. Each `RTObject` bakes its mesh into world-space triangles.
3. `BVH` builds a linear BVH over all triangles: Morton-sorted leaves, one triangle per leaf.
4. `FakePGA` holds the reference tracer and the UART packet code.

**Board side (Verilog):**

1. `uart_parser` receives the scene and camera packets and writes them into `scene_memory`. The link runs at 3 Mbaud and packets start with `A5`.
2. `ray_pipeline` renders the frame.
3. Each finished pixel goes back to the PC through `frame_sender` as a `u32` pixel index followed by a `float3` color.
4. `vga_display` keeps a copy of the frame for a monitor.

## Module hierarchy

![module hierarchy](docs/img/module_hierarchy.png)

`top.v` contains the UART, the scene memories, a camera register, a shared random-number server and the tracer. `scene_memory` holds four block RAMs, one per record type (BVH nodes, triangles, materials, lights). It has two ports so that two engines can read at once.

There are two tracer implementations, and `use_ray_pipeline` picks one of them:

- **`ray_pipeline` (default):** the fast path, described in the next sections.
- **`render_controller` (debug path):** the original design. It traces one pixel at a time with finite-state machines (`ray_generator`, `bvh_traversal`, `triangle_intersector`, `bounce_ray`). It is slow but simple, so it is kept as a fallback for debugging.

## Ray pipeline

![ray pipeline](docs/img/ray_pipeline.png)

The pipeline keeps up to 64 rays in flight. Each ray owns a **slot** in `ray_slot_memory`, where its whole state lives: origin, direction, color, accumulated light, bounce count and traversal stack. Rays move between five specialised **engines** through queues, and each queue entry is just `{slot, entry point}`. When an engine finishes its part of a ray, it exits through a named queue to the next engine.

- **Closest hit (camera and bounce rays):** Generate or Shade → Box ⇄ Triangle → Shade.
- **Any hit (shadow rays):** Shadow → Box ⇄ Triangle → Shadow.
- **End of a sample:** when all bounces of a sample are done, the ray goes back to Generate. After the last sample, Generate passes the pixel to the output, and its slot returns to the free list.

The routing table lives in `ray_pipeline_routes.vh`. BVH traversal is about 90 % of the work, so there are two Box engines.

The animation below shows the 64 slots, each colored by the engine its ray is in. A solid color means the ray is running in one of that engine's contexts. A pale color means it is waiting in that engine's queue. The outlined slot is followed hop by hop: Box ⇄ Triangle while it searches the BVH, Shade at each bounce, and Shadow for its shadow rays, until its pixel is sent.

It is a schematic model (`docs/make_ray_slots_gif.py`), not a recording of the hardware. The routes, slot count and context counts follow the RTL. The pass times and hit rates are made up.

![ray slots](docs/img/ray_slots.gif)

## Stage engine

![stage engine](docs/img/stage_engine.png)

All six engines are instances of a single module, `stage_engine`: a small multithreaded core that runs a microcode program. Each engine has 4 or 8 **contexts**, and each context works on one ray.

- **Issue:** each clock, the engine picks a ready context round-robin and issues one instruction from it. A context issues at most every third clock, and the other contexts fill the gaps, so floating-point latency is hidden across rays.
- **Instructions:** they operate on `float3` registers with swizzles and lane masks.
- **Interface:** instructions reach the rest of the pipeline through ports:
  - `LOAD` reads a scene record.
  - `SLOAD` and `SSTORE` access the ray's slot.
  - `PUSH` and `POP` use the traversal stack.
  - `RAND` draws random bits.
  - `EXIT` sends the ray to a queue.
- **Write-back:** a reservation table makes sure only one result is written per clock.
- **Optional units:** divide, square root and integer-to-float are only built into the engines that need them.

The microcode is in [FPGA/microcode](FPGA/microcode) (`*.asm`). It is assembled into `.mem` ROM images by `FPGA/tools/microcode_assembler.py`.

## Engines

Each engine is one microcode program. Every diagram below shows the program's entry points, its steps and the queues it exits to.

**Generate** starts a pixel. It builds the camera ray for the pixel, jitters it inside the pixel and sends it to be traced. It then adds up the samples as they come back, and after the last one it writes the averaged color to the output.

![generate](docs/img/engine_generate.png)

**Box** walks the BVH with an explicit stack. It slab-tests the children of each node against the ray and pushes the far child before the near one, so the near child is visited first. In closest-hit mode it skips any box that starts beyond the closest hit found so far. At a leaf it hands the ray to Triangle, and it picks the ray up again where it left off.

![box](docs/img/engine_box.png)

**Triangle** runs the Möller–Trumbore test on the leaf's triangle:

- **Closest-hit rays:** it records the new nearest hit (t, u, v) and returns the ray to Box.
- **Shadow rays:** any hit means the light is blocked, so the ray goes straight to Shadow.

![triangle](docs/img/engine_triangle.png)

**Shade** handles one bounce:

1. It adds the hit material's emission to the ray's accumulated light and multiplies the ray color by the diffuse color.
2. It interpolates the shading normal.
3. It reflects the ray and perturbs the direction inside a cone set by the smoothness.
4. If the scene has lights, it first sends the ray to Shadow for direct lighting. Otherwise it traces the bounce.

A miss returns the sky material (material 0).

![shade](docs/img/engine_shade.png)

**Shadow** does next-event estimation:

1. It picks a random light triangle and traces an any-hit ray toward it, stopping just short of the light.
2. If nothing is in the way, it adds the light's emission, weighted by the cosine between the shading normal and the light direction.
3. It then continues with the next bounce.

![shadow](docs/img/engine_shadow.png)

## Records

![data formats](docs/img/data_formats.png)

Scene data is sent and stored as fixed-size, little-endian records with IEEE-754 single-precision floats. The layouts were chosen to suit the hardware:

- **Triangle:** stores its first vertex plus the two edges, which is what Möller–Trumbore needs. It also stores the three vertex normals for smooth shading.
- **BVH node:** stores a min/max box. A node with `right = −1` is a leaf, and its `left` field is the triangle index. The root is the last node.
- **Light:** a light is an emissive triangle, stored as its material and first vertex.
- **Camera:** a single packet carries the resolution, a random seed, the camera basis and the angle per pixel.

## C# reference

![cpu reference](docs/img/cpu_reference.png)

`FakePGA` is the same tracer on the CPU, and the microcode mirrors it:

1. `GeneratePrimaries` creates one ray per pixel.
2. `BounceBVH` runs once per bounce. It traverses the BVH with `BVH.ClosestHit` and builds the hit with `MakeHit`, then applies the same emission, diffuse and reflection rules as Shade.
3. `RenderFrame` averages the frames into a texture shown over the Game view.

The C# code is deliberately written in a hardware style, with flat structs, precomputed triangle edges, Morton codes, an explicit traversal stack and byte-sized material fields, so that it maps directly onto the RTL. Its traversal is checked against brute force by the validation command below.

`RTTraversalDemo` is an interactive viewer for the reference tracer. It has several view modes:

- path traced
- material color
- shading normal
- depth
- BVH cost

It also includes:

- **Comparison:** MSE/PSNR against a captured target, with an error heatmap.
- **Demo scenes:** several preset scenes.
- **`FpgaBoard` renderer:** sends the scene to the real board and compares the board's image with the CPU image of the same view.

Controls and details are in [RTTraversalDemo.md](RTTraversalDemo.md).

## Verification

There are several checks, each against a reference:

- **Microcode:** `FPGA/tools/microcode_interpreter.py` is a bit-exact reference interpreter for the microcode. `microcode_pipeline.py` links the programs with the real routing table.
- **Microcode vs. C#:** `test_microcode.py` checks the Box and Triangle programs against float32 ports of the C# traversal and intersection (`traversal_reference.py`) on random scenes.
- **RTL:** the testbenches in `FPGA/FPGA.srcs/sim_1/new` check the RTL against vectors generated by the same Python models.
- **C# traversal:** the Unity validation command compares BVH traversal with brute force on sampled rays.

## Running it

| Task | How |
|---|---|
| Reference tracer | Open `Assets/Scenes/SampleScene.unity` in Unity `6000.3.25f1` and press Play |
| Interactive demo / board vs. reference | Open `Assets/Scenes/TI_Shading_Demo.unity`, press Play, and select the renderer `FpgaBoard` to use the board |
| C# traversal validation | Menu `RTCore > Run Traversal Validation`, or `Unity -batchmode -projectPath . -executeMethod RTDemoSetup.Test` (exits 0 on success) |
| Microcode tests | `python3 FPGA/tools/test_microcode.py` |
| Assemble microcode | `python3 FPGA/tools/microcode_assembler.py` |
| Lookup tables | `python3 FPGA/tools/generate_tables.py` |
| FPGA build | Open `FPGA/FPGA.xpr` in Vivado. Pin constraints are in `constraints_nexys.xdc` |
| Diagrams | `python docs/make_diagrams.py` (regenerates `docs/img/*.png`) and `python docs/make_ray_slots_gif.py` (regenerates `docs/img/ray_slots.gif`) |

## Repository layout

| Path | Contents |
|---|---|
| `Assets/Scripts` | C# reference tracer, BVH builder, scene export, demo viewer |
| `Assets/Scenes` | Sample scenes |
| `FPGA/FPGA.srcs/sources_1/new` | Verilog RTL, generated ROM and table images |
| `FPGA/FPGA.srcs/sim_1/new` | Testbenches |
| `FPGA/microcode` | Stage-engine microcode programs |
| `FPGA/tools` | Assembler, interpreter, reference models, vector generators |
| `docs` | Diagram generator and images |
## Glossary

| Term | Meaning |
|---|---|
| **AABB** | Axis-aligned bounding box: a box stored as its min and max corners. Every BVH node has one. |
| **Any hit** | A traversal mode that stops at the first intersection it finds. Used for shadow rays, where the only question is whether something is in the way. |
| **Bounce** | One step of a path: the ray hits a surface, picks up its color and light, and leaves in a new direction. |
| **BVH** | Bounding volume hierarchy: a tree of boxes over the scene's triangles. A ray only tests the triangles whose boxes it passes through. |
| **Busy bit** | One bit per register and flag of a context, set while an operation that writes it is still in flight. An instruction that reads or writes a busy register waits. |
| **Closest hit** | A traversal mode that finds the nearest intersection along the ray. Used for camera and bounce rays. |
| **Constants** | Fixed `float3` values stored next to a microcode program in its ROM (`*_constants.mem`). |
| **Context** | A hardware thread inside a stage engine. Each one has its own PC, registers, flags and busy bits, and works on one ray slot at a time. |
| **Emission** | The light a material gives off. A material with nonzero emission is a light source. |
| **Entry / entry PC** | A named starting point in a microcode program (`.entry` in the `.asm`), such as `new` or `continue` in `box.asm`. A queue entry carries the PC where the ray resumes. |
| **EXIT** | The microcode instruction that ends a pass: it frees the context and puts the ray's slot on the named exit queue. |
| **Flag** | One of eight one-bit registers (`f0`–`f7`) per context, set by compares and used by branches. |
| **IP** | Intellectual-property core: a prebuilt Xilinx block, here the Floating-Point IPs (add, multiply, divide, square root, integer-to-float). |
| **Lane / lane mask** | A `float3` register has three lanes (x, y, z). A lane mask on the destination (`.x`, `.xy`, …) selects which lanes an instruction writes. |
| **LBVH** | Linear BVH: a BVH built by sorting triangles by Morton code and splitting the sorted list (Karras, "Thinking Parallel"). |
| **Leaf** | A BVH node that holds one triangle instead of two children. |
| **Microcode** | The small programs (`FPGA/microcode/*.asm`) the stage engines run, assembled into ROM images. |
| **Möller–Trumbore** | The ray/triangle intersection test used everywhere. It works from one vertex and two edges and returns the distance `t` and the barycentric coordinates `u, v`. |
| **Morton code** | A number that interleaves the bits of a point's x, y and z. Sorting by it puts triangles that are close in space next to each other. |
| **Next-event estimation** | Sending a shadow ray straight at a light at each bounce, instead of waiting for a bounce to hit a light by chance. Cuts noise a lot. |
| **PC** | Program counter: the address in the program ROM of the next instruction a context will run. |
| **Perturb** | Turning a reflected direction by a random angle inside a cone (`perturb.inc`, `PerturbDirection`). The cone gets wider as smoothness drops. |
| **Queue** | A `slot_queue` FIFO between engines that holds `{ray slot, entry PC}` pairs. |
| **RAND** | The microcode instruction that reads a random number from `random_server` (an xorshift generator). |
| **Record** | A fixed-size block of scene data: triangle, BVH node, material, light or camera (see [Records](#records)). `LOAD` copies one into an engine's record buffer. |
| **Reservation table** | The stage engine's schedule of future write-back clocks. An instruction only issues if its result's write-back clock is free, so there is at most one register write per clock. |
| **Round-robin** | The issue policy: the engine cycles through its contexts and picks the next one that is ready. |
| **Sample** | One full path traced for a pixel. A pixel's color is the average of its samples. |
| **Shading normal** | The surface normal interpolated from the triangle's three vertex normals, which gives smooth shading. The face normal is the flat one from the triangle's edges. |
| **Slab test** | The ray/box test: intersect the ray with the pair of planes on each axis and check that the three intervals overlap. |
| **Slot** | One ray's entry in `ray_slot_memory`, holding its whole state. A slot belongs to a pixel from admission until it is released. |
| **Smoothness** | A material byte from 0 to 255. 255 is a perfect mirror, and lower values give blurrier reflections. |
| **Stack** | The per-slot list of BVH nodes still to visit (`stack_memory`, 64 entries), used by `PUSH` and `POP`. |
| **Stage engine** | The multithreaded microcoded core (`stage_engine.v`) that all five pipeline engines are built from. |
| **Swizzle** | Reordering a source operand's lanes as it is read, for example `.yzx`. |
| **Tag** | The `{lane mask, register, context}` value carried with an operation through a floating-point IP, so the result can find where to write back. |
| **Uniform** | A per-frame value fed to the engines, such as the root node index, light count, bounce count or camera vectors (`$name` in microcode, for example `$root_node`). |
| **UART** | The serial link between PC and board, at 3 Mbaud. |
