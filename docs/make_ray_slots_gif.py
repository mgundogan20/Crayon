"""Draws docs/img/ray_slots.gif: the 64 ray slots of ray_pipeline, colored by where each ray is.

    python3 docs/make_ray_slots_gif.py

This is a schematic model, not a cycle-accurate simulation. The routes between engines
(ray_pipeline_routes.vh), the context count of each engine and the slot count follow the RTL.
How long each pass takes, how many BVH leaves a ray visits and how often it misses or is
shadowed are made up so that the picture looks like a busy pipeline. One step is a few clocks.
"""
import os
import random

import numpy

from PIL import Image, ImageDraw, ImageFont

OUTPUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "img", "ray_slots.gif")

SLOT_COUNT = 64
BOUNCE_COUNT = 3
SAMPLE_COUNT = 1
STEP_COUNT = 260
ADMISSIONS_PER_STEP = 2
SEED = 7
FRAME_MILLISECONDS = 120
LAST_FRAME_MILLISECONDS = 2500
TRANSPARENT_INDEX = 63
MAXIMUM_TRAIL_HOPS = 32
TAIL_STEPS = 0           # the slot is reused right after, which would reset the trail

INK = (31, 36, 48)
MUTED = (107, 114, 128)
FREE_EDGE = (192, 198, 207)


def hex_color(text):
    return tuple(int(text[index:index + 2], 16) for index in (1, 3, 5))


# name: (label, contexts, pale fill, strong edge). Colors match make_diagrams.py.
ENGINES = {
    "generate": ("Generate", 4, hex_color("#dbeafe"), hex_color("#2563eb")),
    "box": ("Box ×2", 16, hex_color("#ffedd5"), hex_color("#ea580c")),
    "triangle": ("Triangle", 8, hex_color("#dcfce7"), hex_color("#16a34a")),
    "shade": ("Shade", 8, hex_color("#f3e8ff"), hex_color("#9333ea")),
    "shadow": ("Shadow", 4, hex_color("#ccfbf1"), hex_color("#0d9488")),
    "output": ("Output", 1, hex_color("#fce7f3"), hex_color("#db2777")),
}
SHORT_NAMES = {"generate": "Gen", "box": "Box", "triangle": "Tri", "shade": "Shade", "shadow": "Shadow",
               "output": "Out"}


# ---------------------------------------------------------------------------------------------
class Ray:
    def __init__(self, slot):
        self.slot = slot
        self.engine = None          # None = free slot
        self.entry = None
        self.running = False
        self.remaining = 0
        self.mode = "closest"       # closest hit or any hit (shadow ray)
        self.leaves_left = 0
        self.missed = False
        self.bounce = 0
        self.sample = 0
        self.hops = []              # (step, engine) since this pixel was admitted


def start_trace(ray, mode, generator):
    ray.mode = mode
    if mode == "closest":
        ray.missed = generator.random() < (0.1 if ray.bounce == 0 else 0.25)
        ray.leaves_left = generator.randint(0, 1) if ray.missed else generator.randint(1, 3)
    else:
        ray.leaves_left = generator.randint(1, 3)
    return "box", "new"


def next_bounce(ray, generator):
    ray.bounce += 1
    if ray.bounce >= BOUNCE_COUNT:
        return "generate", "sample"
    return start_trace(ray, "closest", generator)


def finish_pass(ray, generator):
    """The exit a ray takes at the end of a pass, as (engine, entry), or None to free the slot."""
    engine, entry = ray.engine, ray.entry
    if engine == "generate":
        if entry == "start":
            ray.bounce, ray.sample = 0, 0
            return start_trace(ray, "closest", generator)
        ray.sample += 1
        if ray.sample < SAMPLE_COUNT:
            ray.bounce = 0
            return start_trace(ray, "closest", generator)
        return "output", "pixel"
    if engine == "box":
        if ray.leaves_left > 0:
            ray.leaves_left -= 1
            return "triangle", "start"
        return ("shade", "hit") if ray.mode == "closest" else ("shadow", "visible")
    if engine == "triangle":
        if ray.mode == "any" and generator.random() < 0.35:
            return "shadow", "blocked"
        return "box", "continue"
    if engine == "shade":
        if ray.missed:
            return "generate", "sample"
        if generator.random() < 0.85:
            return "shadow", "setup"
        return next_bounce(ray, generator)
    if engine == "shadow":
        if entry == "setup" and generator.random() >= 0.2:
            return start_trace(ray, "any", generator)
        return next_bounce(ray, generator)
    return None                     # output: the pixel is sent, the slot is released


def pass_duration(engine, entry, generator):
    if engine == "generate":
        return 3 if entry == "start" else 1
    if engine == "box":
        return generator.randint(2, 4)
    if engine == "triangle":
        return 1
    if engine == "shade":
        return 4
    if engine == "shadow":
        return 2 if entry == "setup" else 1
    return 1


def simulate():
    generator = random.Random(SEED)
    rays = [Ray(slot) for slot in range(SLOT_COUNT)]
    queues = {engine: [] for engine in ENGINES}
    snapshots = []
    pixels = {slot: [] for slot in range(SLOT_COUNT)}   # (hops, finishing step) per finished pixel

    def enqueue(ray, engine, entry, step):
        ray.engine, ray.entry, ray.running = engine, entry, False
        ray.hops.append((step, engine))
        queues[engine].append(ray)

    for step in range(STEP_COUNT):
        # the controller admits new pixels into free slots
        admitted = 0
        for ray in rays:
            if ray.engine is None and admitted < ADMISSIONS_PER_STEP:
                ray.hops = []
                enqueue(ray, "generate", "start", step)
                admitted += 1
        # every engine fills its free contexts from its queue
        for engine, (_, contexts, _, _) in ENGINES.items():
            busy = sum(1 for ray in rays if ray.engine == engine and ray.running)
            while busy < contexts and queues[engine]:
                ray = queues[engine].pop(0)
                ray.running = True
                ray.remaining = pass_duration(engine, ray.entry, generator)
                busy += 1
        snapshots.append([(ray.engine, ray.running, list(ray.hops)) for ray in rays])
        # running passes advance; finished ones exit to their next queue
        for ray in rays:
            if ray.engine is not None and ray.running:
                ray.remaining -= 1
                if ray.remaining == 0:
                    target = finish_pass(ray, generator)
                    if target is None:
                        pixels[ray.slot].append((list(ray.hops), step))
                        ray.engine, ray.entry, ray.running = None, None, False
                    else:
                        enqueue(ray, target[0], target[1], step + 1)
    return snapshots, pixels


def pick_highlight(pixels):
    """The slot whose first pixel made the most hops that still fit the trail panel, so it shows
    plenty of back and forth. Returns the slot and the step its pixel was sent."""
    best_slot, best_count, best_finish = 0, -1, STEP_COUNT - 1
    for slot, finished in pixels.items():
        if not finished:
            continue
        hops = [engine for _, engine in finished[0][0]]
        back_and_forth = sum(1 for first, second in zip(hops, hops[1:]) if {first, second} == {"box", "triangle"})
        if "shadow" in hops and back_and_forth >= 6 and best_count < len(hops) <= MAXIMUM_TRAIL_HOPS:
            best_slot, best_count, best_finish = slot, len(hops), finished[0][1]
    return best_slot, best_finish


# ---------------------------------------------------------------------------------------------
def load_font(names, size):
    for name in names:
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            continue
    return ImageFont.load_default()


FONT = load_font(["segoeui.ttf", "DejaVuSans.ttf", "arial.ttf"], 15)
FONT_SMALL = load_font(["segoeui.ttf", "DejaVuSans.ttf", "arial.ttf"], 13)
FONT_BOLD = load_font(["segoeuib.ttf", "DejaVuSans-Bold.ttf", "arialbd.ttf"], 15)
FONT_TITLE = load_font(["segoeuib.ttf", "DejaVuSans-Bold.ttf", "arialbd.ttf"], 20)
FONT_SLOT = load_font(["consola.ttf", "DejaVuSansMono.ttf", "cour.ttf"], 13)

WIDTH, HEIGHT = 1120, 640
GRID_LEFT, GRID_TOP, CELL, GAP = 30, 92, 58, 6
PANEL_LEFT = 590


def centered_text(draw, center, text, font, fill):
    left, top, right, bottom = draw.textbbox((0, 0), text, font=font)
    draw.text((center[0] - (right - left) / 2 - left, center[1] - (bottom - top) / 2 - top), text, font=font,
              fill=fill)


def draw_frame(step, snapshot, highlight):
    image = Image.new("RGB", (WIDTH, HEIGHT), "white")
    draw = ImageDraw.Draw(image)
    draw.text((GRID_LEFT, 22), "ray_slot_memory  ·  64 rays in flight in ray_pipeline", font=FONT_TITLE, fill=INK)
    draw.text((GRID_LEFT, 52), "solid = running in an engine context      pale = waiting in that engine's queue      "
              "white = free slot", font=FONT_SMALL, fill=MUTED)
    step_text = "step %d" % step
    draw.text((WIDTH - 30 - draw.textlength(step_text, font=FONT_BOLD), 26), step_text, font=FONT_BOLD, fill=MUTED)

    # the slot grid
    for slot, (engine, running, _) in enumerate(snapshot):
        column, row = slot % 8, slot // 8
        x = GRID_LEFT + column * (CELL + GAP)
        y = GRID_TOP + row * (CELL + GAP)
        if engine is None:
            fill, outline, text_color = (255, 255, 255), FREE_EDGE, MUTED
        elif running:
            fill, outline, text_color = ENGINES[engine][3], ENGINES[engine][3], (255, 255, 255)
        else:
            fill, outline, text_color = ENGINES[engine][2], ENGINES[engine][3], INK
        draw.rounded_rectangle((x, y, x + CELL, y + CELL), radius=7, fill=fill, outline=outline, width=2)
        centered_text(draw, (x + CELL / 2, y + CELL / 2), str(slot), FONT_SLOT, text_color)
        if slot == highlight:
            draw.rounded_rectangle((x - 4, y - 4, x + CELL + 4, y + CELL + 4), radius=10, outline=INK, width=3)

    # engine legend with occupancy
    y = GRID_TOP
    for engine, (label, contexts, pale, strong) in ENGINES.items():
        running = sum(1 for slot_engine, slot_running, _ in snapshot if slot_engine == engine and slot_running)
        waiting = sum(1 for slot_engine, slot_running, _ in snapshot if slot_engine == engine and not slot_running)
        draw.rounded_rectangle((PANEL_LEFT, y, PANEL_LEFT + 22, y + 22), radius=5, fill=strong, outline=strong)
        draw.rounded_rectangle((PANEL_LEFT + 28, y, PANEL_LEFT + 50, y + 22), radius=5, fill=pale, outline=strong,
                               width=2)
        draw.text((PANEL_LEFT + 62, y + 1), label, font=FONT_BOLD, fill=INK)
        bar_left, bar_width = PANEL_LEFT + 160, 150
        draw.rectangle((bar_left, y + 5, bar_left + bar_width, y + 17), fill=(244, 246, 249), outline=FREE_EDGE)
        if running:
            draw.rectangle((bar_left, y + 5, bar_left + bar_width * running / contexts, y + 17), fill=strong)
        draw.text((bar_left + bar_width + 12, y + 1), "%d/%d contexts   %d waiting" % (running, contexts, waiting),
                  font=FONT_SMALL, fill=MUTED)
        y += 38
    free = sum(1 for slot_engine, _, _ in snapshot if slot_engine is None)
    draw.rounded_rectangle((PANEL_LEFT, y, PANEL_LEFT + 22, y + 22), radius=5, fill="white", outline=FREE_EDGE,
                           width=2)
    draw.text((PANEL_LEFT + 62, y + 1), "Free", font=FONT_BOLD, fill=INK)
    draw.text((PANEL_LEFT + 160, y + 1), "%d slots" % free, font=FONT_SMALL, fill=MUTED)

    # the highlighted ray's trail since its pixel was admitted
    y += 52
    draw.text((PANEL_LEFT, y), "Slot %d, hop by hop" % highlight, font=FONT_BOLD, fill=INK)
    y += 30
    engine_now, running_now, hops = snapshot[highlight]
    x = PANEL_LEFT
    right_edge = WIDTH - 30
    for index, (_, engine) in enumerate(hops):
        text = SHORT_NAMES[engine]
        chip_width = draw.textlength(text, font=FONT_SMALL) + 16
        if x + chip_width > right_edge:
            x = PANEL_LEFT
            y += 32
        current = index == len(hops) - 1 and engine_now is not None
        pale, strong = ENGINES[engine][2], ENGINES[engine][3]
        if current and running_now:
            fill, text_color = strong, (255, 255, 255)
        else:
            fill, text_color = pale, INK
        draw.rounded_rectangle((x, y, x + chip_width, y + 24), radius=6, fill=fill, outline=strong,
                               width=3 if current else 1)
        centered_text(draw, (x + chip_width / 2, y + 12), text, FONT_SMALL, text_color)
        x += chip_width + 4
        if index < len(hops) - 1:
            draw.text((x, y + 3), "→", font=FONT_SMALL, fill=MUTED)
            x += draw.textlength("→", font=FONT_SMALL) + 4
    if engine_now is None and hops:
        draw.text((PANEL_LEFT, y + 34), "pixel sent, slot released", font=FONT_SMALL, fill=MUTED)

    draw.text((GRID_LEFT, HEIGHT - 32), "Schematic model: routes, slot and context counts follow the RTL "
              "(ray_pipeline_routes.vh); pass times and hit statistics are illustrative.", font=FONT_SMALL,
              fill=MUTED)
    return image


def main():
    snapshots, pixels = simulate()
    highlight, finish = pick_highlight(pixels)
    snapshots = snapshots[:min(len(snapshots), finish + 1 + TAIL_STEPS)]   # stop soon after its pixel is sent
    frames = [draw_frame(step, snapshot, highlight) for step, snapshot in enumerate(snapshots)]
    # One shared palette of 63 colors; index 63 is transparent. Every frame after the first only
    # stores the pixels that changed and leaves the rest transparent over the previous frame.
    palette_image = frames[len(frames) // 2].quantize(colors=TRANSPARENT_INDEX, method=Image.Quantize.MEDIANCUT)
    palette = palette_image.getpalette()[:3 * TRANSPARENT_INDEX] + [255, 0, 255]
    palette_image.putpalette(palette)
    indices = [numpy.array(frame.quantize(palette=palette_image, dither=Image.Dither.NONE)) for frame in frames]
    palette_frames = []
    for index, current in enumerate(indices):
        changed = current.copy()
        if index > 0:
            changed[current == indices[index - 1]] = TRANSPARENT_INDEX
        frame = Image.fromarray(changed, mode="P")
        frame.putpalette(palette)
        palette_frames.append(frame)
    durations = [FRAME_MILLISECONDS] * (len(frames) - 1) + [LAST_FRAME_MILLISECONDS]
    os.makedirs(os.path.dirname(OUTPUT), exist_ok=True)
    palette_frames[0].save(OUTPUT, save_all=True, append_images=palette_frames[1:], duration=durations, loop=0,
                           transparency=TRANSPARENT_INDEX, disposal=1, optimize=False)
    hops = [engine for _, engine in pixels[highlight][0][0]]
    print("wrote", os.path.relpath(OUTPUT), "| highlighted slot", highlight, "|", " -> ".join(hops))


if __name__ == "__main__":
    main()
