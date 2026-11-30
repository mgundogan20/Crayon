"""Assembler for the stage-engine microcode (roadmap step 3).

    python3 FPGA/tools/microcode_assembler.py [--list]

assembles every FPGA/microcode/*.asm into FPGA/FPGA.srcs/sources_1/new/
<program>_program.mem (one instruction per line, hex), <program>_constants.mem
(one float3 per line, hex, z|y|x) and <program>_entries.vh (a localparam per
.entry), and writes microcode_isa.vh next to them.
--list prints a listing of every program.

Syntax (one instruction per line, ';' starts a comment):
    .program triangle        name of the program (the output file prefix)
    .record triangle         record kind whose field names @name refers to
    .alias P r3              register name
    .queue hit 0             EXIT target name
    .include "file.inc"      the text of FPGA/microcode/file.inc (line numbers count the expanded text)
    .record kind             may be repeated: @field names follow the latest one
    .entry setup             entry point at the next instruction (the engine's start port
                             takes its address; the first instruction is always an entry)
    label:
    MNEMONIC[.and|.or] operands, separated by commas (PUSH.reset: empty the stack, then push)

Operands:
    r0..r15 or an alias      register; as a source with .x/.y/.z (broadcast) or
                             a three-letter swizzle (.yzx); as a destination with
                             a lane mask (.x, .xy, ...; default all lanes)
    #1e-7  #(0, 0, 1)        float constant (a scalar is broadcast), pooled per program
    #int(-1)                 raw 32-bit integer constant, broadcast
    @V0  @E1.x  @word3       record field: the 96 bits from that record word on
    $root_node  $word2.x     uniform (scene-wide value on the engine's uniforms input)
    -operand                 negated source (sign bit of every lane flipped)
    f0..f7                   flag
Macros (expanded into primitives; t is a scratch register):
    DOT d, a, b              d = (a.x*b.x + a.y*b.y) + a.z*b.z in every lane (Unity's order)
    CROSS d, a, b, t         d = a x b (Unity's formula); t must differ from a, b, d
    NORMALIZE d, a, t        d = a * (1 / sqrt(a.a)); t must differ from a
    FMA d, a, b, c           d = a * b + c; d must differ from c
"""
import os
import re
import struct
import sys

import numpy

import microcode_isa as isa

tools_directory = os.path.dirname(os.path.abspath(__file__))
microcode_directory = os.path.join(tools_directory, "..", "microcode")
output_directory = os.path.join(tools_directory, "..", "FPGA.srcs", "sources_1", "new")

LANE_LETTERS = "xyz"


class AssemblyError(Exception):
    pass


def float_word(value):
    return struct.unpack("<I", struct.pack("<f", float(numpy.float32(value))))[0]


class Source(object):
    """A source operand: register / constant / record word, with swizzle and negate."""

    def __init__(self, kind, index, swizzle=(0, 1, 2), negate=False):
        self.kind = kind
        self.index = index
        self.swizzle = tuple(swizzle)
        self.negate = negate

    def with_swizzle(self, outer):
        # Lane i of the result reads lane outer[i] of this operand, which itself reads self.swizzle[...]
        return Source(self.kind, self.index, tuple(self.swizzle[lane] for lane in outer), self.negate)

    def negated(self):
        return Source(self.kind, self.index, self.swizzle, not self.negate)

    def same_storage(self, other):
        return isinstance(other, Source) and self.kind == other.kind and self.index == other.index

    def encode(self):
        swizzle_bits = 0
        for lane, selected in enumerate(self.swizzle):
            swizzle_bits |= selected << (2 * lane)
        return ((self.index << isa.SOURCE_INDEX_OFFSET)
                | (isa.SOURCE_KINDS[self.kind] << isa.SOURCE_KIND_OFFSET)
                | (swizzle_bits << isa.SWIZZLE_OFFSET)
                | ((1 if self.negate else 0) << isa.NEGATE_OFFSET))


class Destination(object):
    def __init__(self, index, mask=0b111):
        self.index = index
        self.mask = mask

    def as_source(self, swizzle=(0, 1, 2)):
        return Source("register", self.index, swizzle)


class Instruction(object):
    def __init__(self, opcode, line, destination=None, flag=0, flag_mode="set",
                 source_a=None, source_b=None, immediate=None):
        self.opcode = opcode
        self.line = line
        self.destination = destination
        self.flag = flag
        self.flag_mode = flag_mode
        self.source_a = source_a
        self.source_b = source_b
        self.immediate = immediate   # int, or a label name until resolved

    def encode(self):
        word = isa.OPCODES[self.opcode][0] << isa.OPCODE_OFFSET
        if self.destination is not None:
            word |= self.destination.index << isa.DESTINATION_OFFSET
            word |= self.destination.mask << isa.MASK_OFFSET
        word |= self.flag << isa.FLAG_OFFSET
        word |= isa.FLAG_MODES[self.flag_mode] << isa.FLAG_MODE_OFFSET
        if self.source_a is not None:
            word |= self.source_a.encode() << isa.SOURCE_A_OFFSET
        if self.source_b is not None:
            word |= self.source_b.encode() << isa.SOURCE_B_OFFSET
        elif self.immediate is not None:
            word |= (self.immediate & ((1 << isa.IMMEDIATE_BITS) - 1)) << isa.SOURCE_B_OFFSET
        return word


class Program(object):
    def __init__(self, name):
        self.name = name
        self.record_kind = None
        self.aliases = {}
        self.queues = {}
        self.labels = {}
        self.entries = {}
        self.instructions = []
        self.constants = []          # list of (x, y, z) words
        self.words = []

    def constant_index(self, lanes, line):
        lanes = tuple(lanes)
        if lanes not in self.constants:
            if len(self.constants) == isa.CONSTANT_COUNT:
                raise AssemblyError("line %d: more than %d constants" % (line, isa.CONSTANT_COUNT))
            self.constants.append(lanes)
        return self.constants.index(lanes)


def split_operands(text):
    """Split on commas that are not inside parentheses."""
    operands, depth, current = [], 0, ""
    for character in text:
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
        if character == "," and depth == 0:
            operands.append(current.strip())
            current = ""
        else:
            current += character
    if current.strip():
        operands.append(current.strip())
    return operands


def parse_swizzle(suffix, line):
    if suffix is None:
        return (0, 1, 2)
    if any(letter not in LANE_LETTERS for letter in suffix) or len(suffix) not in (1, 3):
        raise AssemblyError("line %d: bad swizzle .%s" % (line, suffix))
    if len(suffix) == 1:
        return (LANE_LETTERS.index(suffix),) * 3
    return tuple(LANE_LETTERS.index(letter) for letter in suffix)


def parse_register_name(program, name, line):
    name = program.aliases.get(name, name)
    match = re.match(r"^r(\d+)$", name)
    if not match or int(match.group(1)) >= isa.REGISTER_COUNT:
        raise AssemblyError("line %d: not a register: %s" % (line, name))
    return int(match.group(1))


def parse_source(program, text, line):
    negate = text.startswith("-")
    if negate:
        text = text[1:].strip()
    if text.startswith("#"):
        body = text[1:]
        swizzle_suffix = None
        match = re.match(r"^(.*\))\.([xyz]+)$", body)
        if match:
            body, swizzle_suffix = match.group(1), match.group(2)
        integer_match = re.match(r"^int\((.+)\)$", body)
        if integer_match:
            lanes = (int(integer_match.group(1), 0) & 0xFFFFFFFF,) * 3
        elif body.startswith("("):
            values = [value.strip() for value in body.strip("()").split(",")]
            if len(values) != 3:
                raise AssemblyError("line %d: a vector constant needs 3 values" % line)
            lanes = tuple(float_word(float(value)) for value in values)
        else:
            lanes = (float_word(float(body)),) * 3
        source = Source("constant", program.constant_index(lanes, line))
        source = source.with_swizzle(parse_swizzle(swizzle_suffix, line))
    elif text.startswith("@"):
        name, _, suffix = text[1:].partition(".")
        word_match = re.match(r"^word(\d+)$", name)
        if word_match:
            word = int(word_match.group(1))
        else:
            if program.record_kind is None:
                raise AssemblyError("line %d: @%s needs a .record directive" % (line, name))
            fields = isa.RECORD_FIELDS[program.record_kind]
            if name not in fields:
                raise AssemblyError("line %d: %s has no field %s" % (line, program.record_kind, name))
            word = fields[name]
        if word >= isa.RECORD_BUFFER_WORDS:
            raise AssemblyError("line %d: record word %d out of range" % (line, word))
        source = Source("record", word, parse_swizzle(suffix or None, line))
    elif text.startswith("$"):
        name, _, suffix = text[1:].partition(".")
        word_match = re.match(r"^word(\d+)$", name)
        if word_match:
            word = int(word_match.group(1))
        elif name in isa.UNIFORM_FIELDS:
            word = isa.UNIFORM_FIELDS[name]
        else:
            raise AssemblyError("line %d: unknown uniform $%s" % (line, name))
        if word >= isa.UNIFORM_COUNT:
            raise AssemblyError("line %d: uniform word %d out of range" % (line, word))
        source = Source("uniform", word, parse_swizzle(suffix or None, line))
    else:
        name, _, suffix = text.partition(".")
        source = Source("register", parse_register_name(program, name, line), parse_swizzle(suffix or None, line))
    return source.negated() if negate else source


def parse_destination(program, text, line):
    name, _, suffix = text.partition(".")
    mask = 0b111
    if suffix:
        if any(letter not in LANE_LETTERS for letter in suffix) or list(suffix) != sorted(set(suffix), key=LANE_LETTERS.index):
            raise AssemblyError("line %d: bad lane mask .%s" % (line, suffix))
        mask = sum(1 << LANE_LETTERS.index(letter) for letter in suffix)
    return Destination(parse_register_name(program, name, line), mask)


def parse_slot_field(text, line):
    """A slot field name, or field<N> for tests."""
    match = re.match(r"^field(\d+)$", text)
    if match:
        return int(match.group(1))
    if text not in isa.SLOT_FIELDS:
        raise AssemblyError("line %d: unknown slot field %s" % (line, text))
    return isa.SLOT_FIELDS[text]


def parse_flag(text, line):
    match = re.match(r"^f(\d+)$", text)
    if not match or int(match.group(1)) >= isa.FLAG_COUNT:
        raise AssemblyError("line %d: not a flag: %s" % (line, text))
    return int(match.group(1))


def expect_count(mnemonic, operands, count, line):
    if len(operands) != count:
        raise AssemblyError("line %d: %s takes %d operands, got %d" % (line, mnemonic, count, len(operands)))


def expand_macro(program, mnemonic, operands, line):
    """Primitive instructions for a macro, or None if mnemonic is not a macro."""
    if mnemonic == "DOT":
        expect_count(mnemonic, operands, 3, line)
        destination = parse_destination(program, operands[0], line)
        first, second = parse_source(program, operands[1], line), parse_source(program, operands[2], line)
        product = Destination(destination.index)
        return [
            Instruction("MUL", line, product, source_a=first, source_b=second),
            Instruction("ADD", line, Destination(destination.index, 0b001),
                        source_a=product.as_source((0, 0, 0)), source_b=product.as_source((1, 1, 1))),
            Instruction("ADD", line, Destination(destination.index, destination.mask),
                        source_a=product.as_source((0, 0, 0)), source_b=product.as_source((2, 2, 2))),
        ]
    if mnemonic == "CROSS":
        expect_count(mnemonic, operands, 4, line)
        destination = parse_destination(program, operands[0], line)
        first, second = parse_source(program, operands[1], line), parse_source(program, operands[2], line)
        scratch = parse_destination(program, operands[3], line)
        scratch_source = scratch.as_source()
        if scratch_source.same_storage(first) or scratch_source.same_storage(second) or scratch.index == destination.index:
            raise AssemblyError("line %d: CROSS scratch register must differ from its operands" % line)
        # (a.y b.z - a.z b.y, a.z b.x - a.x b.z, a.x b.y - a.y b.x), as Vector3.Cross
        return [
            Instruction("MUL", line, Destination(scratch.index), source_a=first.with_swizzle((1, 2, 0)),
                        source_b=second.with_swizzle((2, 0, 1))),
            Instruction("MUL", line, Destination(destination.index), source_a=first.with_swizzle((2, 0, 1)),
                        source_b=second.with_swizzle((1, 2, 0))),
            Instruction("SUB", line, destination, source_a=scratch_source,
                        source_b=destination.as_source()),
        ]
    if mnemonic == "NORMALIZE":
        expect_count(mnemonic, operands, 3, line)
        destination = parse_destination(program, operands[0], line)
        value = parse_source(program, operands[1], line)
        scratch = parse_destination(program, operands[2], line)
        if scratch.as_source().same_storage(value):
            raise AssemblyError("line %d: NORMALIZE scratch register must differ from its operand" % line)
        one = Source("constant", program.constant_index((float_word(1.0),) * 3, line))
        instructions = expand_macro(program, "DOT", [operands[2], operands[1], operands[1]], line)
        return instructions + [
            Instruction("SQRT", line, Destination(scratch.index), source_a=scratch.as_source()),
            Instruction("DIV", line, Destination(scratch.index), source_a=one, source_b=scratch.as_source()),
            Instruction("MUL", line, destination, source_a=value, source_b=scratch.as_source((0, 0, 0))),
        ]
    if mnemonic == "FMA":
        expect_count(mnemonic, operands, 4, line)
        destination = parse_destination(program, operands[0], line)
        first, second = parse_source(program, operands[1], line), parse_source(program, operands[2], line)
        addend = parse_source(program, operands[3], line)
        if addend.same_storage(destination.as_source()):
            raise AssemblyError("line %d: FMA destination must differ from the addend" % line)
        return [
            Instruction("MUL", line, Destination(destination.index), source_a=first, source_b=second),
            Instruction("ADD", line, destination, source_a=destination.as_source(), source_b=addend),
        ]
    return None


def parse_instruction(program, mnemonic, flag_mode, operands, line):
    if mnemonic in ("ADD", "SUB", "MUL", "DIV", "MIN", "MAX", "IMULHI", "IAND", "IOR"):
        expect_count(mnemonic, operands, 3, line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line),
                           source_a=parse_source(program, operands[1], line),
                           source_b=parse_source(program, operands[2], line))
    if mnemonic in ("SQRT", "ITOF", "MOV"):
        expect_count(mnemonic, operands, 2, line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line),
                           source_a=parse_source(program, operands[1], line))
    if mnemonic == "SEL":
        expect_count(mnemonic, operands, 4, line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line),
                           flag=parse_flag(operands[1], line),
                           source_a=parse_source(program, operands[2], line),
                           source_b=parse_source(program, operands[3], line))
    if mnemonic == "IADD":
        expect_count(mnemonic, operands, 3, line)
        immediate = int(operands[2].lstrip("#"), 0)
        if not -(1 << (isa.IMMEDIATE_BITS - 1)) <= immediate < (1 << (isa.IMMEDIATE_BITS - 1)):
            raise AssemblyError("line %d: IADD immediate out of range" % line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line),
                           source_a=parse_source(program, operands[1], line), immediate=immediate)
    if mnemonic in ("FLT", "FLE", "IEQ"):
        expect_count(mnemonic, operands, 3, line)
        return Instruction(mnemonic, line, flag=parse_flag(operands[0], line), flag_mode=flag_mode,
                           source_a=parse_source(program, operands[1], line),
                           source_b=parse_source(program, operands[2], line))
    if mnemonic == "VZERO":
        expect_count(mnemonic, operands, 2, line)
        return Instruction(mnemonic, line, flag=parse_flag(operands[0], line), flag_mode=flag_mode,
                           source_a=parse_source(program, operands[1], line))
    if mnemonic in ("BR", "BRN"):
        expect_count(mnemonic, operands, 2, line)
        return Instruction(mnemonic, line, flag=parse_flag(operands[0], line), immediate=operands[1])
    if mnemonic == "JMP":
        expect_count(mnemonic, operands, 1, line)
        return Instruction(mnemonic, line, immediate=operands[0])
    if mnemonic == "LOAD":
        expect_count(mnemonic, operands, 2, line)
        if operands[0] not in isa.RECORD_KINDS:
            raise AssemblyError("line %d: unknown record kind %s" % (line, operands[0]))
        return Instruction(mnemonic, line, source_a=parse_source(program, operands[1], line),
                           immediate=isa.RECORD_KINDS[operands[0]])
    if mnemonic == "SLOAD":
        expect_count(mnemonic, operands, 2, line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line),
                           immediate=parse_slot_field(operands[1], line))
    if mnemonic == "SSTORE":
        expect_count(mnemonic, operands, 2, line)
        return Instruction(mnemonic, line, source_a=parse_source(program, operands[1], line),
                           immediate=parse_slot_field(operands[0], line))
    if mnemonic == "PUSH":
        expect_count(mnemonic, operands, 1, line)
        return Instruction(mnemonic, line, source_a=parse_source(program, operands[0], line),
                           immediate=1 if flag_mode == "reset" else 0)
    if mnemonic == "POP":
        expect_count(mnemonic, operands, 2, line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line),
                           flag=parse_flag(operands[1], line), flag_mode=flag_mode)
    if mnemonic == "RAND":
        expect_count(mnemonic, operands, 1, line)
        return Instruction(mnemonic, line, parse_destination(program, operands[0], line))
    if mnemonic == "EXIT":
        expect_count(mnemonic, operands, 1, line)
        if operands[0] not in program.queues:
            raise AssemblyError("line %d: unknown queue %s (declare it with .queue)" % (line, operands[0]))
        return Instruction(mnemonic, line, immediate=program.queues[operands[0]])
    if mnemonic == "NOP":
        expect_count(mnemonic, operands, 0, line)
        return Instruction(mnemonic, line)
    raise AssemblyError("line %d: unknown instruction %s" % (line, mnemonic))


def expand_includes(text, depth=0):
    """Replaces each `.include "name.inc"` line (FPGA/microcode/) by that file's text."""
    lines = []
    for raw_line in text.splitlines():
        match = re.match(r'^\s*\.include\s+"([^"]+)"\s*(;.*)?$', raw_line)
        if not match:
            lines.append(raw_line)
            continue
        if depth > 8:
            raise AssemblyError(".include nested too deeply")
        with open(os.path.join(microcode_directory, match.group(1))) as include_file:
            lines.extend(expand_includes(include_file.read(), depth + 1).splitlines())
    return "\n".join(lines)


def assemble(text, default_name="program"):
    program = Program(default_name)
    text = expand_includes(text)
    for line_number, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.split(";", 1)[0].strip()
        if not line:
            continue
        if line.startswith("."):
            parts = line.split()
            directive = parts[0]
            if directive == ".program" and len(parts) == 2:
                program.name = parts[1]
            elif directive == ".record" and len(parts) == 2 and parts[1] in isa.RECORD_FIELDS:
                program.record_kind = parts[1]
            elif directive == ".alias" and len(parts) == 3:
                parse_register_name(program, parts[2], line_number)
                program.aliases[parts[1]] = program.aliases.get(parts[2], parts[2])
            elif directive == ".queue" and len(parts) == 3:
                program.queues[parts[1]] = int(parts[2], 0)
            elif directive == ".entry" and len(parts) == 2:
                program.entries[parts[1]] = len(program.instructions)
            else:
                raise AssemblyError("line %d: bad directive: %s" % (line_number, line))
            continue
        label_match = re.match(r"^([A-Za-z_]\w*):\s*(.*)$", line)
        if label_match:
            label = label_match.group(1)
            if label in program.labels:
                raise AssemblyError("line %d: label %s defined twice" % (line_number, label))
            program.labels[label] = len(program.instructions)
            line = label_match.group(2).strip()
            if not line:
                continue
        mnemonic_text, _, operand_text = line.partition(" ")
        mnemonic, _, flag_mode = mnemonic_text.upper().partition(".")
        flag_mode = flag_mode.lower() or "set"
        if mnemonic == "PUSH" and flag_mode == "reset":
            pass   # PUSH.reset: handled in parse_instruction
        elif flag_mode not in isa.FLAG_MODES:
            raise AssemblyError("line %d: bad flag mode .%s" % (line_number, flag_mode))
        operands = split_operands(operand_text)
        expanded = expand_macro(program, mnemonic, operands, line_number)
        if expanded is None:
            expanded = [parse_instruction(program, mnemonic, flag_mode, operands, line_number)]
        program.instructions.extend(expanded)

    for instruction in program.instructions:
        if instruction.opcode in ("BR", "BRN", "JMP"):
            if instruction.immediate not in program.labels:
                raise AssemblyError("line %d: unknown label %s" % (instruction.line, instruction.immediate))
            instruction.immediate = program.labels[instruction.immediate]
    if not program.instructions or program.instructions[-1].opcode not in ("EXIT", "JMP"):
        raise AssemblyError("%s: the last instruction must be EXIT or JMP" % program.name)
    program.words = [instruction.encode() for instruction in program.instructions]
    return program


# ---- listing ------------------------------------------------------------

def field(word, offset, bits):
    return (word >> offset) & ((1 << bits) - 1)


def describe_source(source_bits, constants):
    index = field(source_bits, isa.SOURCE_INDEX_OFFSET, isa.SOURCE_INDEX_BITS)
    kind = field(source_bits, isa.SOURCE_KIND_OFFSET, isa.SOURCE_KIND_BITS)
    swizzle_bits = field(source_bits, isa.SWIZZLE_OFFSET, isa.SWIZZLE_BITS)
    swizzle = "".join(LANE_LETTERS[(swizzle_bits >> (2 * lane)) & 3] for lane in range(3))
    negate = "-" if field(source_bits, isa.NEGATE_OFFSET, isa.NEGATE_BITS) else ""
    if kind == isa.SOURCE_KINDS["register"]:
        text = "r%d" % index
    elif kind == isa.SOURCE_KINDS["constant"]:
        lanes = constants[index] if index < len(constants) else (0, 0, 0)
        text = "#(%s)" % ", ".join("%g" % struct.unpack("<f", struct.pack("<I", lane))[0] for lane in lanes)
    elif kind == isa.SOURCE_KINDS["record"]:
        text = "@word%d" % index
    else:
        text = "$word%d" % index
    return negate + text + ("" if swizzle == "xyz" else "." + swizzle)


def listing(program):
    lines = []
    labels_at = {}
    for label, address in program.labels.items():
        labels_at.setdefault(address, []).append(label)
    for address, (word, instruction) in enumerate(zip(program.words, program.instructions)):
        for label in labels_at.get(address, []):
            lines.append("%s:" % label)
        mask = field(word, isa.MASK_OFFSET, isa.MASK_BITS)
        mask_text = "".join(LANE_LETTERS[lane] for lane in range(3) if mask >> lane & 1)
        destination = "r%d.%s" % (field(word, isa.DESTINATION_OFFSET, isa.REGISTER_BITS), mask_text)
        source_a = describe_source(field(word, isa.SOURCE_A_OFFSET, isa.SOURCE_BITS), program.constants)
        source_b = describe_source(field(word, isa.SOURCE_B_OFFSET, isa.SOURCE_BITS), program.constants)
        immediate = field(word, isa.SOURCE_B_OFFSET, isa.IMMEDIATE_BITS)
        flag = "f%d" % field(word, isa.FLAG_OFFSET, isa.FLAG_BITS)
        opcode = instruction.opcode
        if opcode in ("ADD", "SUB", "MUL", "DIV", "MIN", "MAX", "IMULHI", "IAND", "IOR"):
            operands = [destination, source_a, source_b]
        elif opcode in ("SQRT", "ITOF", "MOV"):
            operands = [destination, source_a]
        elif opcode == "SEL":
            operands = [destination, flag, source_a, source_b]
        elif opcode == "IADD":
            operands = [destination, source_a, "#%d" % instruction.immediate]
        elif opcode in ("FLT", "FLE", "IEQ"):
            operands = [flag, source_a, source_b]
        elif opcode == "VZERO":
            operands = [flag, source_a]
        elif opcode in ("BR", "BRN"):
            operands = [flag, str(immediate)]
        elif opcode in ("JMP", "EXIT"):
            operands = [str(immediate)]
        elif opcode == "LOAD":
            operands = [str(immediate), source_a]
        elif opcode == "SLOAD":
            operands = [destination, "field%d" % immediate]
        elif opcode == "SSTORE":
            operands = ["field%d" % immediate, source_a]
        elif opcode == "PUSH":
            operands = [source_a]
        elif opcode in ("POP",):
            operands = [destination, flag]
        elif opcode == "RAND":
            operands = [destination]
        else:
            operands = []
        mode = field(word, isa.FLAG_MODE_OFFSET, isa.FLAG_MODE_BITS)
        mode_text = {1: ".and", 2: ".or"}.get(mode, "") if opcode in ("FLT", "FLE", "IEQ", "VZERO", "POP") else ""
        if opcode == "PUSH" and immediate & 1:
            mode_text = ".reset"
        lines.append("  %3d  %0*X  %-10s %s    ; line %d" % (address, (isa.INSTRUCTION_BITS + 3) // 4, word,
                                                          opcode + mode_text, ", ".join(operands), instruction.line))
    return "\n".join(lines)


# ---- output -------------------------------------------------------------

def write_program(program, directory=output_directory):
    digits = (isa.INSTRUCTION_BITS + 3) // 4
    with open(os.path.join(directory, program.name + "_program.mem"), "w") as program_file:
        for word in program.words:
            program_file.write("%0*X\n" % (digits, word))
    with open(os.path.join(directory, program.name + "_constants.mem"), "w") as constant_file:
        for x, y, z in program.constants:
            constant_file.write("%08X%08X%08X\n" % (z, y, x))
    with open(os.path.join(directory, program.name + "_entries.vh"), "w") as entries_file:
        entries_file.write("// GENERATED by FPGA/tools/microcode_assembler.py from %s.asm. Do not edit.\n" % program.name)
        entries_file.write("localparam integer %s_PROGRAM_LENGTH = %d;\n" % (program.name.upper(), len(program.words)))
        for name, address in sorted(program.entries.items(), key=lambda item: item[1]):
            entries_file.write("localparam integer %s_ENTRY_%s = %d;\n" % (program.name.upper(), name.upper(), address))


def write_header(directory=output_directory):
    with open(os.path.join(directory, "microcode_isa.vh"), "w") as header_file:
        header_file.write(isa.verilog_header())


def main(arguments):
    write_header()
    for file_name in sorted(os.listdir(microcode_directory)):
        if not file_name.endswith(".asm"):
            continue
        with open(os.path.join(microcode_directory, file_name)) as source_file:
            try:
                program = assemble(source_file.read(), os.path.splitext(file_name)[0])
            except AssemblyError as error:
                sys.exit("%s: %s" % (file_name, error))
        write_program(program)
        print("%s: %d instructions, %d constants" % (program.name, len(program.words), len(program.constants)))
        if "--list" in arguments:
            print(listing(program))


if __name__ == "__main__":
    main(sys.argv[1:])
