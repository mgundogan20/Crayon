"""Draws the README diagrams into docs/img/*.png (matplotlib only).

    python docs/make_diagrams.py

The content mirrors the RTL (FPGA/FPGA.srcs/sources_1/new), the microcode
(FPGA/microcode/*.asm) and the C# reference (Assets/Scripts). Update it here
when those change, then rerun.
"""
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.patches import FancyBboxPatch

OUTPUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "img")

INK = "#1f2430"
MUTED = "#6b7280"
LINE = "#9aa3b2"
PANEL = "#f4f6f9"

# (fill, edge): one color per engine, reused in every figure
GENERATE = ("#dbeafe", "#2563eb")
BOX = ("#ffedd5", "#ea580c")
TRIANGLE = ("#dcfce7", "#16a34a")
SHADE = ("#f3e8ff", "#9333ea")
SHADOW = ("#ccfbf1", "#0d9488")
CONTROL = ("#e5e7eb", "#4b5563")
MEMORY = ("#fef9c3", "#ca8a04")
IO = ("#fce7f3", "#db2777")
CPU = ("#e0f2fe", "#0369a1")
GHOST = ("#f9fafb", "#c0c6cf")


def canvas(width, height, title=None):
    figure = plt.figure(figsize=(width, height), dpi=160)
    axes = figure.add_axes([0, 0, 1, 1])
    axes.set_xlim(0, width)
    axes.set_ylim(0, height)
    axes.axis("off")
    if title:
        axes.text(0.3, height - 0.35, title, fontsize=15, fontweight="bold", color=INK, va="center")
    return figure, axes


def box(axes, x, y, width, height, text, colors=CONTROL, size=9.5, bold=False, align="center",
        text_color=INK, radius=0.08, line_width=1.4, dashed=False):
    """Rounded box with its lower-left corner at (x, y)."""
    fill, edge = colors
    axes.add_patch(FancyBboxPatch((x, y), width, height, boxstyle="round,pad=0,rounding_size=%g" % radius,
                                  facecolor=fill, edgecolor=edge, linewidth=line_width,
                                  linestyle="--" if dashed else "-"))
    if text:
        if align == "center":
            axes.text(x + width / 2, y + height / 2, text, ha="center", va="center", fontsize=size,
                      color=text_color, fontweight="bold" if bold else "normal", linespacing=1.35)
        else:
            axes.text(x + 0.15, y + height - 0.15, text, ha="left", va="top", fontsize=size,
                      color=text_color, fontweight="bold" if bold else "normal", linespacing=1.45)
    return (x, y, width, height)


def anchor(rectangle, side):
    x, y, width, height = rectangle
    return {
        "left": (x, y + height / 2), "right": (x + width, y + height / 2),
        "top": (x + width / 2, y + height), "bottom": (x + width / 2, y),
    }[side]


def arrow(axes, start, end, label=None, color=LINE, curve=0.0, size=8.5, label_at=0.5, label_offset=(0, 0),
          width=1.5, both=False):
    axes.annotate("", xy=end, xytext=start,
                  arrowprops=dict(arrowstyle="<|-|>" if both else "-|>", color=color, lw=width,
                                  shrinkA=2, shrinkB=2, mutation_scale=13,
                                  connectionstyle="arc3,rad=%g" % curve))
    if label:
        # point on the quadratic curve arc3 draws
        mid_x, mid_y = (start[0] + end[0]) / 2, (start[1] + end[1]) / 2
        dx, dy = end[0] - start[0], end[1] - start[1]
        control = (mid_x + curve * dy, mid_y - curve * dx)
        t = label_at
        px = (1 - t) ** 2 * start[0] + 2 * (1 - t) * t * control[0] + t ** 2 * end[0]
        py = (1 - t) ** 2 * start[1] + 2 * (1 - t) * t * control[1] + t ** 2 * end[1]
        axes.text(px + label_offset[0], py + label_offset[1], label, fontsize=size, ha="center", va="center",
                  color=INK, bbox=dict(boxstyle="round,pad=0.18", facecolor="white", edgecolor=color, lw=0.8))


def save(figure, name):
    os.makedirs(OUTPUT, exist_ok=True)
    figure.savefig(os.path.join(OUTPUT, name), facecolor="white")
    plt.close(figure)
    print("wrote", os.path.join("docs", "img", name))


# ---------------------------------------------------------------------------------------------
def system():
    figure, axes = canvas(15, 5.6, "System: Unity on the PC, the tracer on the FPGA")

    box(axes, 0.3, 0.4, 5.6, 4.3, "PC  ·  Unity (C#)", GHOST, size=11, bold=True, align="left")
    material = box(axes, 0.6, 2.75, 2.4, 1.0, "MaterialBox\nUnity materials → Mat", CPU)
    mesh = box(axes, 3.25, 2.75, 2.4, 1.0, "RTObject\nmeshes → world triangles", CPU)
    bvh = box(axes, 0.6, 0.8, 2.4, 1.2, "BVH\nLBVH, Morton-sorted\nflat Node[ ]", CPU)
    fake = box(axes, 3.25, 0.8, 2.4, 1.2, "FakePGA\nreference tracer\n+ UART packets", CPU, bold=False)
    arrow(axes, anchor(material, "bottom"), anchor(bvh, "top"))
    arrow(axes, anchor(mesh, "bottom"), anchor(fake, "top"))
    arrow(axes, anchor(bvh, "right"), anchor(fake, "left"))

    box(axes, 7.9, 0.4, 6.8, 4.3, "FPGA  ·  Nexys, 100 MHz (Verilog)", GHOST, size=11, bold=True, align="left")
    parser = box(axes, 8.2, 2.75, 2.0, 1.0, "uart_parser\nscene · camera", IO)
    scene = box(axes, 10.45, 2.75, 1.9, 1.0, "scene_memory\nnodes · tris\nmats · lights", MEMORY, size=8.5)
    pipeline = box(axes, 12.6, 2.75, 1.85, 1.0, "ray_pipeline\n5 engines", BOX, bold=True)
    sender = box(axes, 8.2, 0.8, 2.0, 1.2, "frame_sender\npixel → UART", IO)
    vga = box(axes, 12.6, 0.8, 1.85, 1.2, "vga_display\n640×480", IO)
    arrow(axes, anchor(parser, "right"), anchor(scene, "left"))
    arrow(axes, anchor(scene, "right"), anchor(pipeline, "left"))
    arrow(axes, anchor(pipeline, "bottom"), anchor(vga, "top"), "pixels", size=8)
    arrow(axes, (12.6, 3.0), (10.2, 1.6), "pixels", size=8)

    arrow(axes, (5.9, 3.5), (8.2, 3.5), "scene + camera  (A5 …)", color=IO[1], size=9)
    arrow(axes, (8.2, 1.4), (5.9, 1.4), "u32 index + float3 color", color=IO[1], size=9)
    axes.text(7.05, 2.45, "UART\n3 Mbaud", ha="center", va="center", fontsize=10, color=IO[1], fontweight="bold")
    axes.text(14.95, 1.4, "monitor", rotation=90, ha="center", va="center", fontsize=9, color=MUTED)
    save(figure, "system.png")


# ---------------------------------------------------------------------------------------------
def tree(axes, x0, y0, rows, step=0.36, indent=0.42, width=3.3):
    """rows: (level, text, colors, note). Draws an indented tree with elbow connectors."""
    parents = {}
    for index, (level, text, colors, note) in enumerate(rows):
        y = y0 - index * step
        x = x0 + level * indent
        if level > 0:
            parent_x, parent_y = parents[level - 1]
            axes.plot([parent_x + 0.12, parent_x + 0.12, x], [parent_y - 0.13, y, y], color=LINE, lw=1.0, zorder=0)
        box(axes, x, y - 0.13, width - level * indent, 0.26, None, colors, line_width=1.1, radius=0.05)
        axes.text(x + 0.1, y, text, fontsize=8.8, va="center", ha="left", color=INK,
                  fontweight="bold" if level <= 1 else "normal", family="monospace")
        if note:
            axes.text(x0 + width + 0.12, y, note, fontsize=8, va="center", ha="left",
                      color=MUTED)
        parents[level] = (x, y)


def module_hierarchy():
    figure, axes = canvas(16, 10.6, "Module hierarchy  (top.v)")
    main = [
        (0, "top", CONTROL, "board pins: UART, VGA, status"),
        (1, "uart_rx / uart_tx", IO, "3 Mbaud"),
        (1, "uart_parser", IO, "packets → memory writes, camera"),
        (1, "memory_arbiter", MEMORY, "loader vs. tracer address mux"),
        (1, "scene_memory", MEMORY, "block RAM, port A + read-only port B"),
        (2, "bvh_mem", MEMORY, "Node, 32 B"),
        (2, "tri_mem", MEMORY, "Triangle, 76 B"),
        (2, "mat_mem", MEMORY, "Mat, 25 B (16)"),
        (2, "light_mem", MEMORY, "Light, 16 B (64)"),
        (1, "camera_register", CONTROL, "latches a frame's camera"),
        (1, "random_server", CONTROL, "xorshift stream for 3 RAND ports"),
        (1, "ray_pipeline", BOX, "use_ray_pipeline = 1 (default)"),
        (2, "ray_pipeline_controller", CONTROL, "admit pixels, retire them"),
        (2, "ray_slot_memory", MEMORY, "64 slots × 16 float3"),
        (2, "slot_queue ×6 + free list", CONTROL, "Generate Box Triangle Shade Shadow Output"),
        (2, "stack_memory", MEMORY, "64 entries per slot (Box)"),
        (2, "stage_engine  generation_engine", GENERATE, "generate.asm"),
        (2, "stage_engine  box_engine", BOX, "box.asm"),
        (2, "stage_engine  box_engine_second", BOX, "box.asm"),
        (2, "stage_engine  triangle_engine", TRIANGLE, "triangle.asm"),
        (2, "stage_engine  shade_engine", SHADE, "shade.asm"),
        (2, "stage_engine  shadow_engine", SHADOW, "shadow.asm"),
        (1, "vga_display", IO, "250×250 frame buffer, 12 bpp"),
        (1, "frame_sender", IO, "pixels → UART"),
    ]
    tree(axes, 0.4, 9.7, main, width=4.6)
    axes.text(9.6, 4.6, "Inside every stage_engine", fontsize=11, fontweight="bold", color=INK, va="center")
    inner = [
        (0, "stage_engine", CONTROL, "one microcode program"),
        (1, "engine_register_file", CONTROL, "16 float3 regs / context"),
        (1, "engine_record_buffer", CONTROL, "the LOADed record"),
        (1, "float_*_tagged IPs", CONTROL, "add, mul, div, sqrt, i2f"),
    ]
    tree(axes, 9.6, 4.1, inner, width=3.3)

    axes.text(9.6, 9.7, "Debug path  ·  use_ray_pipeline = 0", fontsize=11, fontweight="bold", color=MUTED,
              va="center")
    axes.text(9.6, 9.35, "one pixel at a time, finite-state machines", fontsize=9, color=MUTED, va="center")
    debug = [
        (0, "render_controller", GHOST, "instead of ray_pipeline"),
        (1, "random_generator", GHOST, None),
        (1, "ray_generator", GHOST, "primary ray"),
        (2, "vector_unit", GHOST, None),
        (2, "direction_perturber", GHOST, None),
        (1, "path_tracer", GHOST, "bounces + shadow rays"),
        (2, "bvh_traversal", GHOST, None),
        (3, "triangle_intersector", GHOST, None),
        (2, "bounce_ray", GHOST, None),
        (3, "direction_perturber", GHOST, None),
        (2, "vector_unit", GHOST, "float_add / mul IPs"),
    ]
    tree(axes, 9.6, 8.8, debug, width=3.3)
    save(figure, "module_hierarchy.png")


# ---------------------------------------------------------------------------------------------
def ray_pipeline():
    figure, axes = canvas(16, 10.4, "Ray pipeline  ·  how a pixel travels between the engines")
    w, h = 2.7, 1.25
    controller = box(axes, 1.0, 7.4, w, h, "controller\nfree slot ← pixel", CONTROL, bold=True)
    generate = box(axes, 1.0, 4.4, w, h, "Generate\nprimary ray · samples", GENERATE, bold=True)
    output = box(axes, 1.0, 1.4, w, h, "frame_sender\nslot → free list", IO, bold=True)
    box(axes, 6.6, 4.4, w, h, "Box  ×2\nBVH traversal", BOX, bold=True)
    box(axes, 6.6, 7.2, w, h, "Triangle\nleaf test", TRIANGLE, bold=True)
    box(axes, 12.6, 6.4, w, h, "Shade\nhit → bounce", SHADE, bold=True)
    box(axes, 12.6, 2.4, w, h, "Shadow\nray to a light", SHADOW, bold=True)

    arrow(axes, anchor(controller, "bottom"), anchor(generate, "top"), "start", color=CONTROL[1])
    arrow(axes, anchor(generate, "bottom"), anchor(output, "top"), "done", color=GENERATE[1])
    arrow(axes, (3.7, 5.0), (6.6, 5.0), "trace → new", color=GENERATE[1])
    arrow(axes, (7.4, 5.65), (7.4, 7.2), "triangle → start", color=BOX[1])
    arrow(axes, (8.6, 7.2), (8.6, 5.65), "continue", color=TRIANGLE[1])
    arrow(axes, (9.3, 5.45), (12.6, 6.85), "closest_done → hit", color=BOX[1], curve=-0.12, label_at=0.45)
    arrow(axes, (12.6, 6.55), (9.3, 5.1), "trace → new", color=SHADE[1], curve=-0.12, label_at=0.25)
    arrow(axes, (9.3, 4.75), (12.6, 3.3), "any_clear → visible", color=BOX[1], curve=0.12, label_at=0.3)
    arrow(axes, (12.6, 2.9), (9.3, 4.5), "trace → new", color=SHADOW[1], curve=0.12, label_at=0.25)
    arrow(axes, (9.3, 7.8), (13.3, 3.65), "occluded → blocked", color=TRIANGLE[1], curve=-0.35, label_at=0.78)
    arrow(axes, (14.5, 6.4), (14.5, 3.65), "shadow → setup", color=SHADE[1])
    arrow(axes, (13.9, 7.65), (2.1, 5.65), "done → sample", color=SHADE[1], curve=0.42, label_at=0.5)
    arrow(axes, (13.9, 2.4), (2.1, 4.4), "done → sample", color=SHADOW[1], curve=-0.36, label_at=0.5)
    arrow(axes, (1.0, 2.0), (1.0, 8.0), None, color=CONTROL[1], curve=-0.25)
    axes.text(0.35, 4.95, "release slot", rotation=90, fontsize=8.5, color=MUTED, ha="center", va="center")

    axes.text(1.0, 0.75, "Every arrow is a slot_queue of {ray slot, entry PC}.  Label = exit → entry "
              "(ray_pipeline_routes.vh).  64 rays in flight; their state stays in ray_slot_memory.",
              fontsize=9.5, color=INK)
    axes.text(1.0, 0.35, "Closest hit: Generate/Shade/Shadow → Box ⇄ Triangle → Shade.      "
              "Any hit (shadow ray): Shadow → Box ⇄ Triangle → Shadow.", fontsize=9.5, color=MUTED)
    save(figure, "ray_pipeline.png")


# ---------------------------------------------------------------------------------------------
def stage_engine():
    figure, axes = canvas(16, 8.2, "stage_engine  ·  one multithreaded microcoded core, six instances")
    start = box(axes, 0.4, 5.2, 2.2, 1.1, "start\n{slot, entry PC}\nfrom its queue", CONTROL)
    contexts = box(axes, 3.1, 4.4, 2.5, 2.7, "contexts\n(4 or 8)\n\neach: one ray slot\nPC · busy bits\nflags f0–f7",
                   CONTROL)
    rom = box(axes, 3.1, 2.4, 2.5, 1.3, "program ROM\n*_program.mem\n+ constants", MEMORY)
    select = box(axes, 6.2, 5.6, 2.2, 1.0, "select  (S)\nround-robin ready", BOX)
    read = box(axes, 6.2, 4.2, 2.2, 1.0, "read  (S+1)\noperands, swizzle", BOX)
    issue = box(axes, 6.2, 2.8, 2.2, 1.0, "issue  (S+2)", BOX)
    regs = box(axes, 9.0, 4.2, 2.2, 2.4, "sources\n\nregister file\nrecord buffer\nconstants\nuniforms", MEMORY)
    units = box(axes, 9.0, 0.5, 2.3, 2.9, "units\n\nALU · compare  1 clk\nfloat add / mul\nfloat div *\nfloat sqrt *\n"
                "float from int *", TRIANGLE)
    ports = box(axes, 12.3, 2.3, 3.3, 4.6, "interface ports\n\nLOAD   record (node, tri, …)\nSLOAD / SSTORE  slot memory\n"
                "PUSH / POP   stack (Box)\nRAND   random_server\nEXIT   slot → queue[code]", IO, align="left")
    writeback = box(axes, 12.3, 0.5, 3.3, 1.3, "write-back\nreservation table:\none register write / clock", CONTROL)

    arrow(axes, anchor(start, "right"), (3.1, 5.75))
    arrow(axes, anchor(rom, "top"), anchor(contexts, "bottom"), "fetch", size=8)
    arrow(axes, (5.6, 6.1), anchor(select, "left"))
    arrow(axes, anchor(select, "bottom"), anchor(read, "top"))
    arrow(axes, anchor(read, "bottom"), anchor(issue, "top"))
    arrow(axes, anchor(regs, "left"), anchor(read, "right"))
    arrow(axes, (8.4, 3.1), (9.0, 2.6))
    arrow(axes, (8.4, 3.5), (12.3, 4.0))
    arrow(axes, (11.3, 1.2), anchor(writeback, "left"))
    arrow(axes, (13.9, 2.3), (13.9, 1.8))
    arrow(axes, (12.3, 1.8), (11.2, 4.2), "results\nby tag", size=8, label_at=0.55)

    axes.text(0.4, 1.6, "One instruction issues per clock.\nA context issues at most every 3rd clock;\n"
              "the other contexts fill the gaps, so\nFP latency is hidden across rays.", fontsize=9.5,
              color=INK, va="top", linespacing=1.5)
    axes.text(9.0, 0.15, "* only if the engine's has_divider / has_square_root / has_from_integer is set",
              fontsize=8, color=MUTED)
    save(figure, "stage_engine.png")


# ---------------------------------------------------------------------------------------------
def engine(file_name, title, colors, entries, steps, exits, specs):
    figure, axes = canvas(15, 6.6)
    fill, edge = colors
    box(axes, 0.3, 5.75, 14.4, 0.65, title, colors, size=14, bold=True, line_width=2)

    axes.text(0.3, 5.35, "entries", fontsize=10, color=MUTED, fontweight="bold")
    for index, (name, source) in enumerate(entries):
        y = 4.45 - index * 1.15
        rectangle = box(axes, 0.3, y, 3.0, 0.75, "%s\n← %s" % (name, source), (fill, edge), size=9)
        arrow(axes, anchor(rectangle, "right"), (3.9, y + 0.375), color=edge)

    axes.text(3.95, 5.35, "steps", fontsize=10, color=MUTED, fontweight="bold")
    box(axes, 3.95, 1.4, 7.1, 3.8, "\n".join("%d.  %s" % (index + 1, step) for index, step in enumerate(steps)),
        ("white", edge), size=11.5, align="left")

    axes.text(11.6, 5.35, "exits", fontsize=10, color=MUTED, fontweight="bold")
    for index, (name, target) in enumerate(exits):
        y = 4.45 - index * 1.15
        rectangle = box(axes, 11.7, y, 3.0, 0.75, "%s\n→ %s" % (name, target), (fill, edge), size=9)
        arrow(axes, (11.05, y + 0.375), anchor(rectangle, "left"), color=edge)

    x = 0.3
    for label, value in specs:
        width = 0.22 + 0.075 * max(len(label), len(value))
        box(axes, x, 0.3, width, 0.8, None, (PANEL, LINE), line_width=1)
        axes.text(x + width / 2, 0.87, label, ha="center", va="center", fontsize=7.8, color=MUTED)
        axes.text(x + width / 2, 0.55, value, ha="center", va="center", fontsize=9, color=INK, fontweight="bold")
        x += width + 0.15
    save(figure, file_name)


def engines():
    engine("engine_generate.png", "Generate engine  ·  generate.asm", GENERATE,
           [("start", "controller (new pixel)"), ("sample", "Shade / Shadow done")],
           ["start: sample_sum = 0, bounce = 0",
            "δ = (x − W/2, y − H/2) · angle_step",
            "dir = normalize(forward + δx·right + δy·up)",
            "jitter dir inside angle_step/2  (perturb.inc)",
            "origin = camera, ray_color = 1, accumulated = 0",
            "EXIT trace: closest hit up to 1e10",
            "sample: sample_sum += accumulated; next sample",
            "after N samples: accumulated = sum / N → done"],
           [("trace", "Box.new"), ("done", "output queue")],
           [("program ROM", "128"), ("contexts", "4"), ("FP units", "add mul div sqrt i2f"),
            ("loads", "angle table"), ("RAND", "yes"), ("stack", "—")])

    engine("engine_box.png", "Box engine  ·  box.asm  ·  two identical instances", BOX,
           [("new", "Generate / Shade / Shadow"), ("continue", "Triangle (after a leaf)")],
           ["new: inverse = 1 / dir, closest = max_distance, hit = −1",
            "closest hit: slab-test root, PUSH.reset",
            "  inner node: test both children vs. closest t",
            "  push far child, then near (near pops first)",
            "  popped box beyond closest t → skip",
            "any hit: push root; test each box when popped",
            "leaf → EXIT triangle (candidate = triangle index)",
            "stack empty → closest_done / any_clear"],
           [("triangle", "Triangle.start"), ("closest_done", "Shade.hit"), ("any_clear", "Shadow.visible")],
           [("program ROM", "256"), ("contexts", "8 × 2 engines"), ("FP units", "add mul div"),
            ("loads", "node (port A / B)"), ("stack", "push / pop"), ("work share", "~90 %")])

    engine("engine_triangle.png", "Triangle engine  ·  triangle.asm  (Möller–Trumbore)", TRIANGLE,
           [("start", "Box.triangle (leaf)")],
           ["LOAD triangle {V0, E1, E2}",
            "P = d × E2,  det = E1 · P   (|det| < 1e-7 → miss)",
            "T = o − V0,  u = T · P / det   (u ∉ [0, 1] → miss)",
            "Q = T × E1,  v = d · Q / det   (v < 0 or u + v > 1 → miss)",
            "t = E2 · Q / det;  hit if 1e-7 < t < limit",
            "closest: store (t, u, v), hit_triangle → continue",
            "any hit: hit → occluded, else continue"],
           [("continue", "Box.continue"), ("occluded", "Shadow.blocked")],
           [("program ROM", "64"), ("contexts", "8"), ("FP units", "add mul div"),
            ("loads", "triangle (port A)"), ("RAND", "—"), ("stack", "—")])

    engine("engine_shade.png", "Shade engine  ·  shade.asm  ·  one bounce", SHADE,
           [("hit", "Box.closest_done")],
           ["miss (hit = −1): sky material 0 for remaining bounces → done",
            "accumulated += ray_color · emission;  ray_color *= diffuse",
            "position = o + t·d,  face n = normalize(E1 × E2)",
            "shading n = normalize((1−u−v)·N1 + u·N2 + v·N3)",
            "origin' = position + n · 1e-4",
            "dir' = perturb(reflect(d, n), cone from smoothness)",
            "lights and ray_color ≠ 0 → EXIT shadow",
            "else bounce + 1: last or ray_color = 0 → done, else trace"],
           [("trace", "Box.new"), ("shadow", "Shadow.setup"), ("done", "Generate.sample")],
           [("program ROM", "128"), ("contexts", "8"), ("FP units", "add mul div sqrt"),
            ("loads", "tri (B) · material (A) · tables"), ("RAND", "yes"), ("stack", "—")])

    engine("engine_shadow.png", "Shadow engine  ·  shadow.asm  ·  next-event estimation", SHADOW,
           [("setup", "Shade.shadow"), ("visible", "Box.any_clear"), ("blocked", "Triangle.occluded")],
           ["setup: light = (rand16 · light_count) >> 16",
            "to_light = V0 − origin,  dir = to_light / |to_light|",
            "cos = shading_n · dir;  cos ≤ 0 → next bounce",
            "contribution = ray_color · emission · cos",
            "EXIT trace: any hit up to 0.999 · distance",
            "visible: accumulated += contribution",
            "blocked: nothing",
            "next bounce: last or ray_color = 0 → done, else trace"],
           [("trace", "Box.new"), ("done", "Generate.sample")],
           [("program ROM", "64"), ("contexts", "4"), ("FP units", "add mul div sqrt"),
            ("loads", "light (A) · material (B)"), ("RAND", "yes"), ("stack", "—")])


# ---------------------------------------------------------------------------------------------
def data_formats():
    figure, axes = canvas(15, 7.4, "Record formats  ·  little-endian, float = IEEE-754 single")
    records = [
        ("Triangle", 76, TRIANGLE, [("mat", 4), ("V0", 12), ("E1 = V1−V0", 12), ("E2 = V2−V0", 12),
                                    ("N1", 12), ("N2", 12), ("N3", 12)]),
        ("Node", 32, BOX, [("left", 4), ("right", 4), ("box min", 12), ("box max", 12)]),
        ("Material", 25, SHADE, [("diffuse", 12), ("emission", 12), ("s", 1)]),
        ("Light", 16, SHADOW, [("mat", 4), ("V0", 12)]),
        ("Camera", 60, GENERATE, [("x", 2), ("y", 2), ("seed", 4), ("origin", 12), ("forward", 12),
                                  ("right", 12), ("up", 12), ("step", 4)]),
        ("Pixel (out)", 16, IO, [("index", 4), ("color", 12)]),
    ]
    scale = 11.6 / 76
    for row, (name, size, colors, fields) in enumerate(records):
        y = 6.0 - row * 0.98
        axes.text(0.3, y + 0.3, name, fontsize=11, fontweight="bold", color=INK, va="center")
        axes.text(0.3, y + 0.0, "%d B" % size, fontsize=9, color=MUTED, va="center")
        x = 2.1
        for field, field_size in fields:
            width = field_size * scale
            box(axes, x, y - 0.1, width, 0.62, None, colors, radius=0.03, line_width=1.1)
            text = field if width > 0.07 * len(field) + 0.05 else ""
            axes.text(x + width / 2, y + 0.21, text, ha="center", va="center", fontsize=8.5, color=INK)
            x += width
    axes.text(2.1, 0.3, "mat = material_id · x, y = resolution · s = smoothness byte.   Node: right = −1 marks a leaf, left = its "
              "triangle index; root = last node.   Light = an emissive triangle.", fontsize=9, color=MUTED)
    save(figure, "data_formats.png")


# ---------------------------------------------------------------------------------------------
def cpu_reference():
    figure, axes = canvas(15, 5.2, "C# reference tracer  ·  FakePGA.Frame  (the model the microcode mirrors)")
    w, h = 2.45, 1.2
    a = box(axes, 0.3, 2.6, w, h, "Awake\nMaterialBox, RTObject\nbake scene", CPU)
    b = box(axes, 3.15, 2.6, w, h, "Start\nall_tri[ ], BVH\ncreateTree", CPU)
    c = box(axes, 6.0, 2.6, w, h, "GeneratePrimaries\none ray per pixel", GENERATE)
    d = box(axes, 9.1, 2.6, 2.8, h, "BounceBVH  × num_bounces\nParallel.For pixels", BOX, bold=True)
    e = box(axes, 12.3, 2.6, w, h, "RenderFrame\naverage accumFrames\n→ Texture2D", IO)
    for left, right in ((a, b), (b, c), (c, d), (d, e)):
        arrow(axes, anchor(left, "right"), anchor(right, "left"))
    steps = box(axes, 6.0, 0.35, 8.75, 1.65, "per ray:  BVH.ClosestHit  →  IntersectTriangle (t, u, v)  →  MakeHit\n"
                "accum += ray_color · emission;   ray_color *= diffuse\n"
                "reflect about the shading normal;   PerturbDirection(cone ∝ 255 − smoothness)",
                ("white", BOX[1]), size=9.5)
    arrow(axes, anchor(d, "bottom"), (10.5, 2.0), color=BOX[1])
    axes.text(0.3, 1.5, "FpgaBoard renderer (RTTraversalDemo)\nsends the same scene over UART and\n"
              "compares the board's image with this one.", fontsize=9.5, color=MUTED, va="center", linespacing=1.5)
    save(figure, "cpu_reference.png")


if __name__ == "__main__":
    system()
    module_hierarchy()
    ray_pipeline()
    stage_engine()
    engines()
    data_formats()
    cpu_reference()
