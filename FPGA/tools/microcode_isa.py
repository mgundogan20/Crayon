"""Instruction set of the multithreaded stage engine (roadmap step 3).

This file is the single source of truth: the assembler, the interpreter and the
generated FPGA/FPGA.srcs/sources_1/new/microcode_isa.vh (included by the engine
RTL) all take their numbers from here.

Context state: 16 float3 registers (each lane 32 bits, a float or a raw
integer), 8 one-bit flags, a program counter and a record buffer that holds one
scene record (node, triangle, material or light) as 32-bit words.

Instruction word (INSTRUCTION_BITS = 46), from the least significant bit:
    opcode               6
    destination register 4
    destination mask     3   lane write enables, bit 0 = x
    flag                 3   compare target, SEL/BR/BRN/POP flag
    flag mode            2   compares: 0 set, 1 and, 2 or
    source A            14
    source B            14   or a 14-bit immediate (IADD, branch target, LOAD
                             record kind, SLOAD/SSTORE slot field, EXIT queue)
A source is, from its least significant bit:
    index                5   register (0-15), constant (0-31), record word (0-31)
                             or uniform word (0-UNIFORM_COUNT-1)
    kind                 2   0 register, 1 constant, 2 record word, 3 uniform word
    swizzle              6   2 bits per lane, lane x first: which source lane feeds it
    negate               1   flips the sign bit of every lane
A record-word source is the 96 bits starting at 32-bit word `index` of the
record buffer (words past the record read as zero). A uniform-word source is
the same for the engine's `uniforms` input: scene-wide values that top drives
(UNIFORM_FIELDS), the same for every context; words past the bus read as zero.
"""

OPCODE_BITS = 6
REGISTER_BITS = 4
MASK_BITS = 3
FLAG_BITS = 3
FLAG_MODE_BITS = 2
SOURCE_INDEX_BITS = 5
SOURCE_KIND_BITS = 2
SWIZZLE_BITS = 6
NEGATE_BITS = 1
SOURCE_BITS = SOURCE_INDEX_BITS + SOURCE_KIND_BITS + SWIZZLE_BITS + NEGATE_BITS   # 14
IMMEDIATE_BITS = SOURCE_BITS

REGISTER_COUNT = 1 << REGISTER_BITS      # 16
FLAG_COUNT = 1 << FLAG_BITS              # 8
CONSTANT_COUNT = 1 << SOURCE_INDEX_BITS  # 32 per program
LANE_BITS = 32
LANES = 3

# Field offsets in the instruction word
OPCODE_OFFSET = 0
DESTINATION_OFFSET = OPCODE_OFFSET + OPCODE_BITS
MASK_OFFSET = DESTINATION_OFFSET + REGISTER_BITS
FLAG_OFFSET = MASK_OFFSET + MASK_BITS
FLAG_MODE_OFFSET = FLAG_OFFSET + FLAG_BITS
SOURCE_A_OFFSET = FLAG_MODE_OFFSET + FLAG_MODE_BITS
SOURCE_B_OFFSET = SOURCE_A_OFFSET + SOURCE_BITS
INSTRUCTION_BITS = SOURCE_B_OFFSET + SOURCE_BITS   # 46

# Field offsets inside a source
SOURCE_INDEX_OFFSET = 0
SOURCE_KIND_OFFSET = SOURCE_INDEX_OFFSET + SOURCE_INDEX_BITS
SWIZZLE_OFFSET = SOURCE_KIND_OFFSET + SOURCE_KIND_BITS
NEGATE_OFFSET = SWIZZLE_OFFSET + SWIZZLE_BITS

SOURCE_KINDS = {"register": 0, "constant": 1, "record": 2, "uniform": 3}
FLAG_MODES = {"set": 0, "and": 1, "or": 2}

# Opcodes: (number, unit). The unit says where the engine sends the operation;
# "alu" finishes in one clock, the IP units take their float_latencies.vh latency.
OPCODES = {
    "NOP":    (0,  "alu"),
    "ADD":    (1,  "adder"),         # d = a + b, lane-wise
    "SUB":    (2,  "adder"),         # d = a - b, lane-wise
    "MUL":    (3,  "multiplier"),    # d = a * b, lane-wise
    "DIV":    (4,  "divider"),       # d = a.x / b.x, broadcast to the written lanes
    "SQRT":   (5,  "square_root"),   # d = sqrt(a.x), broadcast
    "ITOF":   (6,  "from_integer"),  # d = float(int32 a.x), broadcast
    "MOV":    (7,  "alu"),           # d = a (raw bits)
    "MIN":    (8,  "alu"),           # d = min(a, b), lane-wise, float_functions.vh semantics
    "MAX":    (9,  "alu"),           # d = max(a, b), lane-wise
    "SEL":    (10, "alu"),           # d = flag ? a : b
    "IADD":   (11, "alu"),           # d = a + immediate (raw 32-bit lanes, wraps), signed 14-bit immediate
    "IMULHI": (12, "alu"),           # d = (a.x[15:0] * b.x[15:0]) >> 16, broadcast (light choice)
    "FLT":    (13, "alu"),           # flag (mode) a.x < b.x, floats
    "FLE":    (14, "alu"),           # flag (mode) a.x <= b.x, floats
    "IEQ":    (15, "alu"),           # flag (mode) a.x == b.x, raw 32-bit
    "VZERO":  (16, "alu"),           # flag (mode) all three lanes of a are +-0
    "BR":     (17, "alu"),           # if flag: jump to immediate
    "BRN":    (18, "alu"),           # if !flag: jump to immediate
    "JMP":    (19, "alu"),           # jump to immediate
    "LOAD":   (20, "memory"),        # record buffer = scene memory[kind = immediate][a.x]
    "SLOAD":  (21, "slot"),          # d = slot field[immediate]
    "SSTORE": (22, "slot"),          # slot field[immediate] = a
    "PUSH":   (23, "stack"),         # push (node a.x, entry distance a.y); PUSH.reset empties the stack first (immediate bit 0)
    "POP":    (24, "stack"),         # d.x = node, d.y = entry distance; flag set (mode) when empty
    "RAND":   (25, "random"),        # d = next global random value, broadcast
    "EXIT":   (26, "alu"),           # wait for writes in flight, hand the slot to queue immediate, free the context
    "IAND":   (27, "alu"),           # d = a & b (raw 32-bit lanes), lane-wise
    "IOR":    (28, "alu"),           # d = a | b (raw 32-bit lanes), lane-wise
}
OPCODE_NAMES = {number: name for name, (number, unit) in OPCODES.items()}

# Record kinds for LOAD, and each record's fields as 32-bit word offsets.
RECORD_KINDS = {"node": 0, "triangle": 1, "material": 2, "light": 3, "angle": 4, "smoothness": 5}
RECORD_KIND_BITS = 3   # the engine's load_kind port
RECORD_FIELDS = {
    "node":     {"left": 0, "right": 1, "minimum": 2, "maximum": 5},
    "triangle": {"material_id": 0, "V0": 1, "E1": 4, "E2": 7, "N1": 10, "N2": 13, "N3": 16},
    "material": {"diffuse": 0, "emission": 3, "smoothness": 6},
    "light":    {"material_id": 0, "V0": 1},
    "angle":      {"cosine": 0, "sine": 1},   # (cos phi, sin phi), phi = 2 pi i / 1024 (generate_tables.py)
    "smoothness": {"cosine": 0},              # cos of the largest perturbation angle for smoothness i
}
RECORD_WORDS = {"node": 8, "triangle": 19, "material": 7, "light": 4, "angle": 2, "smoothness": 1}
RECORD_BUFFER_WORDS = 32   # addressable words; only the record's own words are non-zero

# Uniform words (32 bits each) on the engine's uniforms input, driven by top.
# Step 7 adds the light count, camera and resolution.
UNIFORM_COUNT = 32
UNIFORM_FIELDS = {
    "root_node": 0,           # int: node_count - 1 (the root is the last node)
    "light_count": 1,         # int: lights in the scene (0 = no shadow rays)
    "bounce_count": 2,        # int: num_bounces
    "angle_step": 3,          # float: camera angle_step
    "half_x_resolution": 4,   # int: x_resolution / 2 (C# integer division)
    "half_y_resolution": 5,   # int: y_resolution / 2
    "camera_origin": 6,       # float3, words 6-8
    "camera_forward": 9,      # float3, words 9-11
    "camera_right": 12,       # float3, words 12-14
    "camera_up": 15,          # float3, words 15-17
    "sample_count": 18,       # int >= 1: paths per pixel, averaged on chip (top's samples_per_pixel)
}

# Slot-memory fields (one float3 each; ray_slot_memory holds slot_field_count = 16).
# Steps 6 (traversal) and 7 (shading) assign them.
SLOT_FIELDS = {
    "origin": 0,
    "direction": 1,
    "trace": 2,              # .x mode (int: 0 closest hit, 1 any hit), .y max_distance; set by the producer
    "inverse_direction": 3,  # SafeInv(direction), computed by box.asm's new entry
    "candidate": 4,          # .x triangle index for the Triangle engine
    "closest": 5,            # (t, u, v) of the closest hit so far; t starts at max_distance
    "hit_triangle": 6,       # .x triangle index of the closest hit, int -1 = none
    "pixel": 7,              # .x x, .y y, .z pixel index (ints); written by the controller
    "path": 8,               # .x bounce number (int)
    "ray_color": 9,          # throughput
    "accumulated": 10,       # accumulated color (the pixel's result)
    "shading_normal": 11,    # of the last hit, for the shadow ray's cosine
    "bounce_direction": 12,  # the next bounce's direction while a shadow ray uses direction
    "contribution": 13,      # ray_color * emission * cosine, added if the light is visible
    "sample_sum": 14,        # sum of the finished samples' accumulated colors (path.y counts them)
}


def verilog_header():
    """Text of microcode_isa.vh."""
    lines = [
        "// GENERATED by FPGA/tools/microcode_assembler.py from microcode_isa.py. Do not edit.",
        "// Instruction set of the stage engine; `include'd inside a module body.",
        "",
        "localparam integer INSTRUCTION_BITS    = %d;" % INSTRUCTION_BITS,
        "localparam integer OPCODE_BITS         = %d;" % OPCODE_BITS,
        "localparam integer REGISTER_BITS       = %d;" % REGISTER_BITS,
        "localparam integer MASK_BITS           = %d;" % MASK_BITS,
        "localparam integer FLAG_BITS           = %d;" % FLAG_BITS,
        "localparam integer FLAG_MODE_BITS      = %d;" % FLAG_MODE_BITS,
        "localparam integer SOURCE_BITS         = %d;" % SOURCE_BITS,
        "localparam integer SOURCE_INDEX_BITS   = %d;" % SOURCE_INDEX_BITS,
        "localparam integer SOURCE_KIND_BITS    = %d;" % SOURCE_KIND_BITS,
        "localparam integer SWIZZLE_BITS        = %d;" % SWIZZLE_BITS,
        "localparam integer IMMEDIATE_BITS      = %d;" % IMMEDIATE_BITS,
        "localparam integer REGISTER_COUNT      = %d;" % REGISTER_COUNT,
        "localparam integer FLAG_COUNT          = %d;" % FLAG_COUNT,
        "localparam integer CONSTANT_COUNT      = %d;" % CONSTANT_COUNT,
        "localparam integer RECORD_BUFFER_WORDS = %d;" % RECORD_BUFFER_WORDS,
        "localparam integer UNIFORM_COUNT       = %d;" % UNIFORM_COUNT,
        "localparam integer RECORD_KIND_BITS    = %d;" % RECORD_KIND_BITS,
        "",
        "// Instruction fields",
        "localparam integer OPCODE_OFFSET       = %d;" % OPCODE_OFFSET,
        "localparam integer DESTINATION_OFFSET  = %d;" % DESTINATION_OFFSET,
        "localparam integer MASK_OFFSET         = %d;" % MASK_OFFSET,
        "localparam integer FLAG_OFFSET         = %d;" % FLAG_OFFSET,
        "localparam integer FLAG_MODE_OFFSET    = %d;" % FLAG_MODE_OFFSET,
        "localparam integer SOURCE_A_OFFSET     = %d;" % SOURCE_A_OFFSET,
        "localparam integer SOURCE_B_OFFSET     = %d;" % SOURCE_B_OFFSET,
        "// Source fields",
        "localparam integer SOURCE_INDEX_OFFSET = %d;" % SOURCE_INDEX_OFFSET,
        "localparam integer SOURCE_KIND_OFFSET  = %d;" % SOURCE_KIND_OFFSET,
        "localparam integer SWIZZLE_OFFSET      = %d;" % SWIZZLE_OFFSET,
        "localparam integer NEGATE_OFFSET       = %d;" % NEGATE_OFFSET,
        "",
    ]
    for name, number in sorted(SOURCE_KINDS.items(), key=lambda item: item[1]):
        lines.append("localparam [SOURCE_KIND_BITS-1:0] SOURCE_%s = %d;" % (name.upper(), number))
    for name, number in sorted(FLAG_MODES.items(), key=lambda item: item[1]):
        lines.append("localparam [FLAG_MODE_BITS-1:0] FLAG_MODE_%s = %d;" % (name.upper(), number))
    for name, number in sorted(RECORD_KINDS.items(), key=lambda item: item[1]):
        lines.append("localparam [IMMEDIATE_BITS-1:0] RECORD_%s = %d;" % (name.upper(), number))
    lines.append("")
    for name, (number, unit) in sorted(OPCODES.items(), key=lambda item: item[1][0]):
        lines.append("localparam [OPCODE_BITS-1:0] OPCODE_%-6s = %2d;   // %s" % (name, number, unit))
    lines.append("")
    return "\n".join(lines)
