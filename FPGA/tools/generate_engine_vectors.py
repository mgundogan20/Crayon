"""Writes the stimulus and expected results for stage_engine_tb (roadmap step 4).

    python3 FPGA/tools/generate_engine_vectors.py

Two test sets, both checked bit for bit against the microcode interpreter:
  engine_toy_*       TOY_PROGRAM_COUNT random, hazard-heavy programs in one ROM,
                     each with its own .entry and JOBS_PER_PROGRAM slots. Every
                     program initialises all registers and flags, runs random
                     operations (every opcode, swizzles, negates, lane masks,
                     forward branches and jumps, NOPs, one bounded loop, loads, slot reads,
                     stack, random, uniforms), then stores every register and flag into
                     slot fields 8..31 and exits to a random queue. Programs that
                     read anything unwritten or produce a NaN (the IP's NaN bit
                     patterns are not modelled) are regenerated.
  engine_triangle_*  triangle.asm on TRIANGLE_JOB_COUNT random rays/triangles, both
                     modes, with random limits.
Both sets share the uniform words in engine_uniforms.mem.
Files go to FPGA/FPGA.srcs/sim_1/new/ (simulate.sh copies them to the run
directory), with the counts in engine_vectors.vh.
"""
import os
import sys

import numpy

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import microcode_assembler as assembler          # noqa: E402
import microcode_interpreter as interpreter      # noqa: E402
import microcode_isa as isa                      # noqa: E402

tools_directory = os.path.dirname(os.path.abspath(__file__))
vector_directory = os.path.join(tools_directory, "..", "FPGA.srcs", "sim_1", "new")

FIELD_COUNT = 32            # slot fields: 0..7 inputs, 8..23 registers, 24..31 flags
INPUT_FIELDS = 8
TOY_PROGRAM_COUNT = 20
JOBS_PER_PROGRAM = 5
TOY_SLOT_COUNT = 128
TOY_RANDOM_PER_SLOT = 32
RECORDS_PER_KIND = 4
TRIANGLE_JOB_COUNT = 200
TRIANGLE_SLOT_COUNT = 256
WIDEST_RECORD_WORDS = isa.RECORD_WORDS["triangle"]
QUEUE_COUNT = 4

FLOAT_CONSTANTS = ["0", "1", "0.5", "-2", "3.25", "0.001", "-0.75", "7", "3",
                   "(1, 2, 3)", "(-1, 0.5, 4)", "(0.25, -0.125, 2)", "(-3, 1.5, -0.5)"]
NONZERO_CONSTANTS = ["1", "0.5", "-2", "3.25", "-0.75", "7", "(1, 2, 3)", "(0.25, -0.125, 2)"]
SWIZZLES = ["xyz", "xyz", "xyz", "x", "y", "z", "yzx", "zxy", "zyx", "xxy"]
MASKS = ["", "", "", ".x", ".y", ".z", ".xy", ".yz", ".xz"]
LANE_WISE = ["ADD", "SUB", "MUL", "MOV", "MIN", "MAX", "SEL", "IADD", "IMULHI", "DIV", "SQRT", "ITOF"]


def float_word(value):
    return interpreter.float_to_word(numpy.float32(value))


class ToyProgramWriter(object):
    def __init__(self, random, number):
        self.random = random
        self.number = number
        self.lines = []
        self.loaded_kind = None
        self.label_count = 0
        self.random_uses = 0

    def emit(self, text):
        self.lines.append("        " + text)

    def register(self, hot=True):
        if hot and self.random.rand() < 0.6:
            return self.random.randint(0, 6)
        return self.random.randint(0, isa.REGISTER_COUNT)

    def source(self, allow_record=True):
        choice = self.random.rand()
        negate = "-" if self.random.rand() < 0.2 else ""
        swizzle = SWIZZLES[self.random.randint(len(SWIZZLES))]
        suffix = "" if swizzle == "xyz" else "." + swizzle
        if choice < 0.15:
            return negate + "#" + FLOAT_CONSTANTS[self.random.randint(len(FLOAT_CONSTANTS))]
        if choice < 0.21:
            return negate + "$word%d%s" % (self.random.randint(0, isa.UNIFORM_COUNT), suffix)
        if choice < 0.33 and allow_record and self.loaded_kind is not None:
            length = isa.RECORD_WORDS[self.loaded_kind]
            return negate + "@word%d%s" % (self.random.randint(0, length - 2), suffix)
        return negate + "r%d%s" % (self.register(), suffix)

    def destination(self, avoid=()):
        while True:
            register = self.register()
            if register not in avoid:
                return "r%d%s" % (register, MASKS[self.random.randint(len(MASKS))])

    def flag(self, avoid=()):
        while True:
            flag = self.random.randint(0, isa.FLAG_COUNT)
            if flag not in avoid:
                return "f%d" % flag

    def operation(self, allow_interface=True, avoid_registers=(), avoid_flags=()):
        """One random instruction (or a short sequence)."""
        names = LANE_WISE + ["FLT", "FLE", "IEQ", "VZERO", "NOP"]
        if allow_interface:
            names = names + ["RAND", "PUSH", "POP", "SLOAD", "LOAD", "MOVRECORD"]
        name = names[self.random.randint(len(names))]
        destination = self.destination(avoid_registers)
        mode = ["", "", ".and", ".or"][self.random.randint(4)]
        if name in ("ADD", "SUB", "MUL", "MIN", "MAX", "IMULHI"):
            self.emit("%s %s, %s, %s" % (name, destination, self.source(), self.source()))
        elif name == "DIV":
            self.emit("DIV %s, %s, #%s" % (destination, self.source(),
                                           NONZERO_CONSTANTS[self.random.randint(len(NONZERO_CONSTANTS))]))
        elif name == "SQRT":
            base = destination.split(".")[0]
            self.emit("MUL %s, %s, %s" % (base, self.source(), self.source()))
            self.emit("MUL %s, %s.x, %s.x" % (base, base, base))   # a square: never negative
            self.emit("SQRT %s, %s.x" % (destination, base))
        elif name in ("MOV", "ITOF"):
            self.emit("%s %s, %s" % (name, destination, self.source()))
        elif name == "SEL":
            self.emit("SEL %s, %s, %s, %s" % (destination, self.flag(), self.source(), self.source()))
        elif name == "IADD":
            self.emit("IADD %s, %s, #%d" % (destination, self.source(), self.random.randint(-100, 101)))
        elif name in ("FLT", "FLE", "IEQ"):
            self.emit("%s%s %s, %s, %s" % (name, mode, self.flag(avoid_flags), self.source(), self.source()))
        elif name == "NOP":
            self.emit("NOP")
        elif name == "VZERO":
            self.emit("VZERO%s %s, %s" % (mode, self.flag(avoid_flags), self.source()))
        elif name == "RAND":
            if self.random_uses < 8:
                self.random_uses += 1
                self.emit("RAND %s" % destination)
        elif name == "PUSH":
            self.emit("PUSH%s %s" % (".reset" if self.random.randint(4) == 0 else "", self.source()))
        elif name == "POP":
            self.emit("POP%s %s, %s" % (mode, destination, self.flag(avoid_flags)))
        elif name == "SLOAD":
            self.emit("SLOAD %s, field%d" % (destination, self.random.randint(0, INPUT_FIELDS)))
        elif name == "LOAD":
            kind = ["node", "triangle", "material", "light"][self.random.randint(4)]
            index_register = self.register()
            self.emit("MOV r%d.x, #int(%d)" % (index_register, self.random.randint(0, RECORDS_PER_KIND)))
            self.emit("LOAD %s, r%d.x" % (kind, index_register))
            self.loaded_kind = kind
        elif name == "MOVRECORD" and self.loaded_kind is not None:
            length = isa.RECORD_WORDS[self.loaded_kind]
            self.emit("MOV %s, @word%d" % (destination, self.random.randint(0, length - 2)))

    def write(self, body_length):
        prefix = "toy%d" % self.number
        self.lines.append(".entry %s" % prefix)
        self.lines.append("%s:" % prefix)
        for register in range(isa.REGISTER_COUNT):
            if self.random.rand() < 0.5:
                self.emit("MOV r%d, #%s" % (register, FLOAT_CONSTANTS[self.random.randint(len(FLOAT_CONSTANTS))]))
            else:
                self.emit("SLOAD r%d, field%d" % (register, self.random.randint(0, INPUT_FIELDS)))
        for flag in range(isa.FLAG_COUNT):
            self.emit("FLT f%d, r%d.x, r%d.y" % (flag, self.register(False), self.register(False)))
        loop_at = self.random.randint(body_length)
        for position in range(body_length):
            if position == loop_at:
                # A bounded loop: r15 counts 0, 1, 2 under flag f7
                self.emit("MOV r15, #0")
                self.lines.append("%s_loop:" % prefix)
                for _ in range(self.random.randint(2, 4)):
                    self.operation(allow_interface=False, avoid_registers=(15,), avoid_flags=(7,))
                self.emit("ADD r15, r15, #1")
                self.emit("FLT f7, r15.x, #3")
                self.emit("BR f7, %s_loop" % prefix)
            elif self.random.rand() < 0.1:
                # A forward branch over a few operations (no LOAD inside, so the record stays known)
                label = "%s_skip%d" % (prefix, self.label_count)
                self.label_count += 1
                kind = ["BR", "BRN", "JMP"][self.random.randint(3)]
                if kind == "JMP":
                    self.emit("JMP %s" % label)
                else:
                    self.emit("%s %s, %s" % (kind, self.flag(), label))
                for _ in range(self.random.randint(1, 4)):
                    self.operation(allow_interface=False)
                self.lines.append("%s:" % label)
            else:
                self.operation()
        for register in range(isa.REGISTER_COUNT):
            self.emit("SSTORE field%d, r%d" % (INPUT_FIELDS + register, register))
        for flag in range(isa.FLAG_COUNT):
            self.emit("SEL r0, f%d, #1, #0" % flag)
            self.emit("SSTORE field%d, r0" % (INPUT_FIELDS + isa.REGISTER_COUNT + flag))
        self.emit("EXIT q%d" % self.random.randint(QUEUE_COUNT))
        return "\n".join(self.lines) + "\n"


QUEUE_DECLARATIONS = "".join(".queue q%d %d\n" % (queue, queue) for queue in range(QUEUE_COUNT))


def random_record(random, kind):
    words = [float_word(value) for value in random.uniform(-4, 4, isa.RECORD_WORDS[kind])]
    if kind == "node":
        words[0], words[1] = random.randint(0, 50), [0xFFFFFFFF, 3][random.randint(2)]
    return words


def random_stream(random, length):
    values = []
    for _ in range(length):
        if random.rand() < 0.5:
            values.append(int(random.randint(0, 1 << 32, dtype=numpy.uint64)))
        else:
            values.append(float_word(random.uniform(-8, 8)))
    return values


UNIFORMS = []   # set by main


def run_job(program, entry, memories, fields, stream):
    environment = interpreter.Environment(memories=memories, slot={field: list(lanes) for field, lanes in fields.items()},
                                          random_values=list(stream), uniforms=UNIFORMS)
    interpreter.nan_seen[0] = False
    interpreter.run(program.words, program.constants, environment, entry=entry)
    if interpreter.nan_seen[0]:
        raise interpreter.InterpreterError("NaN")
    return environment


def write_lines(name, lines):
    with open(os.path.join(vector_directory, name), "w") as output_file:
        output_file.write("\n".join(lines) + "\n")


def vector_hex(lanes):
    return "%08X%08X%08X" % (lanes[2], lanes[1], lanes[0])


def record_hex(words):
    words = list(words) + [0] * (WIDEST_RECORD_WORDS - len(words))
    return "".join("%08X" % word for word in reversed(words))


def write_set(prefix, jobs, slot_count, initial_fields, expected_fields, exits, streams, random_per_slot, memories,
              records_per_kind):
    write_lines(prefix + "_jobs.mem", ["%04X%04X" % (entry, slot) for entry, slot in jobs])
    write_lines(prefix + "_slots.mem", [vector_hex(initial_fields.get((slot, field), [0, 0, 0]))
                                        for slot in range(slot_count) for field in range(FIELD_COUNT)])
    write_lines(prefix + "_expected.mem", [vector_hex(expected_fields.get((slot, field), [0, 0, 0]))
                                           for slot in range(slot_count) for field in range(FIELD_COUNT)])
    write_lines(prefix + "_exits.mem", ["%02X" % exits.get(slot, 0xFF) for slot in range(slot_count)])
    write_lines(prefix + "_random.mem", ["%08X" % value for slot in range(slot_count)
                                         for value in (streams.get(slot, []) + [0] * random_per_slot)[:random_per_slot]])
    memory_lines = []
    for kind in ("node", "triangle", "material", "light"):
        records = memories.get(kind, [])
        for index in range(records_per_kind):
            memory_lines.append(record_hex(records[index] if index < len(records) else []))
    write_lines(prefix + "_memory.mem", memory_lines)


def toy_set(random):
    memories = {kind: [random_record(random, kind) for _ in range(RECORDS_PER_KIND)]
                for kind in ("node", "triangle", "material", "light")}
    texts, slot_inputs, attempts = [], [], 0
    for number in range(TOY_PROGRAM_COUNT):
        while True:
            attempts += 1
            text = ToyProgramWriter(random, number).write(random.randint(30, 46))
            inputs = []
            for _ in range(JOBS_PER_PROGRAM):
                fields = {field: [float_word(value) for value in random.uniform(-4, 4, 3)] for field in range(INPUT_FIELDS)}
                inputs.append((fields, random_stream(random, TOY_RANDOM_PER_SLOT)))
            try:
                candidate = assembler.assemble(QUEUE_DECLARATIONS + text, "candidate")
                for fields, stream in inputs:
                    run_job(candidate, 0, memories, fields, stream)
            except (interpreter.InterpreterError, RuntimeError):
                continue
            texts.append(text)
            slot_inputs.extend(inputs)
            break
    program = assembler.assemble(QUEUE_DECLARATIONS + "".join(texts), "engine_toy")
    jobs, initial_fields, expected_fields, exits, streams = [], {}, {}, {}, {}
    for number in range(TOY_PROGRAM_COUNT):
        for job in range(JOBS_PER_PROGRAM):
            slot = number * JOBS_PER_PROGRAM + job
            fields, stream = slot_inputs[slot]
            environment = run_job(program, program.entries["toy%d" % number], memories, fields, stream)
            jobs.append((program.entries["toy%d" % number], slot))
            streams[slot] = stream
            exits[slot] = environment.exit_queue
            for field in range(FIELD_COUNT):
                initial_fields[(slot, field)] = fields.get(field, [0, 0, 0])
                expected_fields[(slot, field)] = environment.slot.get(field, initial_fields[(slot, field)])
    # Interleave the programs so the engine runs different programs side by side
    jobs.sort(key=lambda job: (job[1] % JOBS_PER_PROGRAM, job[1]))
    assembler.write_program(program, vector_directory)
    write_set("engine_toy", jobs, TOY_SLOT_COUNT, initial_fields, expected_fields, exits, streams,
              TOY_RANDOM_PER_SLOT, memories, RECORDS_PER_KIND)
    print("engine_toy: %d programs (%d generated), %d instructions, %d constants, %d jobs"
          % (TOY_PROGRAM_COUNT, attempts, len(program.words), len(program.constants), len(jobs)))
    return len(program.words)


def triangle_set(random):
    with open(os.path.join(assembler.microcode_directory, "triangle.asm")) as source_file:
        program = assembler.assemble(source_file.read())
    triangles, jobs, initial_fields, expected_fields, exits = [], [], {}, {}, {}
    for slot in range(TRIANGLE_JOB_COUNT):
        V0, E1, E2 = random.uniform(-5, 5, 3), random.uniform(-3, 3, 3), random.uniform(-3, 3, 3)
        target = V0 + random.uniform(-0.3, 1.0) * E1 + random.uniform(-0.3, 1.0) * E2
        origin = random.uniform(-10, 10, 3)
        direction = E1.copy() if slot % 25 == 0 else target - origin
        mode = 1 if slot % 3 == 2 else 0
        limit = 1e10 if slot % 4 == 0 else random.uniform(0.3, 1.5)   # t = 1 at the target
        words = [0] + [float_word(component) for vector in (V0, E1, E2) for component in vector]
        words += [float_word(component) for component in (0, 0, 1) * 3]
        triangles.append(words)
        fields = {isa.SLOT_FIELDS["origin"]: [float_word(component) for component in origin],
                  isa.SLOT_FIELDS["direction"]: [float_word(component) for component in direction],
                  isa.SLOT_FIELDS["candidate"]: [slot, 0, 0],
                  isa.SLOT_FIELDS["trace"]: [mode, float_word(limit), 0],
                  isa.SLOT_FIELDS["closest"]: [float_word(limit), float_word(random.uniform(0, 1)), 0]}
        for field in range(FIELD_COUNT):
            initial_fields[(slot, field)] = fields.get(field, [0, 0, 0])
        jobs.append((0, slot))
    memories = {"triangle": triangles}
    hits = 0
    for slot in range(TRIANGLE_JOB_COUNT):
        fields = {field: initial_fields[(slot, field)] for field in range(FIELD_COUNT)}
        environment = run_job(program, 0, memories, fields, [])
        exits[slot] = environment.exit_queue
        closest = isa.SLOT_FIELDS["closest"]
        hits += (environment.exit_queue == program.queues["occluded"]
                 or environment.slot[closest] != initial_fields[(slot, closest)])
        for field in range(FIELD_COUNT):
            expected_fields[(slot, field)] = environment.slot.get(field, initial_fields[(slot, field)])
    write_set("engine_triangle", jobs, TRIANGLE_SLOT_COUNT, initial_fields, expected_fields, exits, {}, 1,
              memories, TRIANGLE_JOB_COUNT)
    print("engine_triangle: %d jobs, %d hits" % (TRIANGLE_JOB_COUNT, hits))


def main():
    random = numpy.random.RandomState(4)
    UNIFORMS[:] = random_stream(random, isa.UNIFORM_COUNT)
    write_lines("engine_uniforms.mem", ["%08X" % value for value in UNIFORMS])
    toy_length = toy_set(random)
    triangle_set(random)
    program_depth = 1
    while program_depth < toy_length:
        program_depth *= 2
    with open(os.path.join(vector_directory, "engine_vectors.vh"), "w") as header_file:
        header_file.write("// GENERATED by FPGA/tools/generate_engine_vectors.py. Do not edit.\n")
        for name, value in (("ENGINE_FIELD_COUNT", FIELD_COUNT),
                            ("TOY_JOB_COUNT", TOY_PROGRAM_COUNT * JOBS_PER_PROGRAM),
                            ("TOY_SLOT_COUNT", TOY_SLOT_COUNT),
                            ("TOY_PROGRAM_DEPTH", program_depth),
                            ("TOY_RANDOM_PER_SLOT", TOY_RANDOM_PER_SLOT),
                            ("TOY_RECORDS_PER_KIND", RECORDS_PER_KIND),
                            ("TRIANGLE_JOB_COUNT", TRIANGLE_JOB_COUNT),
                            ("TRIANGLE_SLOT_COUNT", TRIANGLE_SLOT_COUNT),
                            ("TRIANGLE_RANDOM_PER_SLOT", 1),
                            ("TRIANGLE_RECORDS_PER_KIND", TRIANGLE_JOB_COUNT)):
            header_file.write("localparam integer %s = %d;\n" % (name, value))


if __name__ == "__main__":
    main()
