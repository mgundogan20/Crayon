"""Reference interpreter for the stage-engine microcode (roadmap step 3).

Runs an assembled program (microcode_assembler.Program, or its words and
constants) on one context, one instruction at a time. It has no timing: it
defines what the engine must compute, bit for bit. Float arithmetic is IEEE
single precision with round-to-nearest-even, and denormal inputs and outputs
flush to zero (keeping the sign), like the Floating-Point IP. Compares, MIN and
MAX follow float_functions.vh: sign-magnitude, +0 == -0, no NaN handling.

Registers are not cleared when a context starts, and the record buffer keeps
whatever an earlier LOAD left past the current record, so reading a register
lane or flag that has not been written since the start, or a record word past
the loaded record, raises InterpreterError: a program that passes here cannot
depend on leftovers. Only the lanes a swizzle actually selects count as read.
The interpreter also notes whether any float result was a NaN (the IP's NaN
bit patterns are not modelled), so test generators can reject such programs.

The environment models what lies outside the context: the scene memories
(records as lists of 32-bit words), the ray slot's fields, its traversal stack,
the global random stream and the queue the program exits to.
"""
import struct

import numpy

import microcode_isa as isa

MASK32 = 0xFFFFFFFF
SIGN = 0x80000000


def word_to_float(word):
    return numpy.frombuffer(struct.pack("<I", word & MASK32), dtype=numpy.float32)[0]


def float_to_word(value):
    return struct.unpack("<I", numpy.float32(value).tobytes())[0]


def flush_denormal(word):
    """Denormal -> zero with the same sign (the IP's input and output handling)."""
    if (word & 0x7F800000) == 0 and (word & 0x007FFFFF) != 0:
        return word & SIGN
    return word


def float_operation(function, *words):
    with numpy.errstate(all="ignore"):
        result = function(*[word_to_float(flush_denormal(word)) for word in words])
    result_word = flush_denormal(float_to_word(numpy.float32(result)))
    if is_nan(result_word):
        nan_seen[0] = True
    return result_word


def float_is_zero(word):
    return (word & 0x7FFFFFFF) == 0


def float_less_than(first, second):
    """float_functions.vh float_less_than."""
    if float_is_zero(first) and float_is_zero(second):
        return False
    first_sign, second_sign = first >> 31, second >> 31
    if first_sign != second_sign:
        return bool(first_sign)
    if not first_sign:
        return (first & 0x7FFFFFFF) < (second & 0x7FFFFFFF)
    return (first & 0x7FFFFFFF) > (second & 0x7FFFFFFF)


class InterpreterError(Exception):
    pass


def is_nan(word):
    return (word & 0x7F800000) == 0x7F800000 and (word & 0x007FFFFF) != 0


nan_seen = [False]   # set by float_operation when a result is a NaN


def field(word, offset, bits):
    return (word >> offset) & ((1 << bits) - 1)


def sign_extend(value, bits):
    return value - (1 << bits) if value >> (bits - 1) else value


class Environment(object):
    """What a context sees outside itself. Records are lists of 32-bit words."""

    def __init__(self, memories=None, slot=None, random_values=None, uniforms=None):
        self.memories = memories or {}                  # kind name -> list of records
        self.uniforms = list(uniforms or [])            # uniform words (isa.UNIFORM_FIELDS)
        self.slot = slot or {}                          # slot field number -> [x, y, z] words
        self.stack = []                                 # (node word, distance word)
        self.random_values = list(random_values or [])
        self.exit_queue = None

    def next_random(self):
        if not self.random_values:
            raise RuntimeError("the random stream ran out")
        return self.random_values.pop(0) & MASK32


class Context(object):
    def __init__(self):
        self.registers = [[0, 0, 0] for _ in range(isa.REGISTER_COUNT)]
        self.register_written = [[False] * 3 for _ in range(isa.REGISTER_COUNT)]
        self.flags = [False] * isa.FLAG_COUNT
        self.flag_written = [False] * isa.FLAG_COUNT
        self.record = [0] * isa.RECORD_BUFFER_WORDS
        self.record_length = 0   # words of the last LOAD
        self.program_counter = 0

    def set_register(self, index, lanes):
        self.registers[index] = [lane & MASK32 for lane in lanes]
        self.register_written[index] = [True] * 3


def run(words, constants, environment, context=None, step_limit=100000, entry=0):
    """Runs from `entry` until EXIT; returns (context, number of instructions executed)."""
    context = context or Context()
    context.program_counter = entry
    kind_names = {number: name for name, number in isa.RECORD_KINDS.items()}

    used_lanes = [0, 1, 2]   # result lanes the current instruction computes; only their source lanes are read

    def read_flag(flag):
        if not context.flag_written[flag]:
            raise InterpreterError("pc %d: reads f%d before writing it" % (context.program_counter - 1, flag))
        return context.flags[flag]

    def read_source(source_bits):
        index = field(source_bits, isa.SOURCE_INDEX_OFFSET, isa.SOURCE_INDEX_BITS)
        kind = field(source_bits, isa.SOURCE_KIND_OFFSET, isa.SOURCE_KIND_BITS)
        swizzle = field(source_bits, isa.SWIZZLE_OFFSET, isa.SWIZZLE_BITS)
        negate = field(source_bits, isa.NEGATE_OFFSET, isa.NEGATE_BITS)
        lane_selection = [(swizzle >> (2 * lane)) & 3 for lane in range(3)]
        if kind == isa.SOURCE_KINDS["register"]:
            lanes = context.registers[index]
            for selected_lane in set(lane_selection[lane] for lane in used_lanes):
                if not context.register_written[index][selected_lane]:
                    raise InterpreterError("pc %d: reads r%d.%s before writing it"
                                           % (context.program_counter - 1, index, "xyz"[selected_lane]))
        elif kind == isa.SOURCE_KINDS["constant"]:
            lanes = constants[index] if index < len(constants) else (0, 0, 0)
        elif kind == isa.SOURCE_KINDS["record"]:
            for selected_lane in set(lane_selection[lane] for lane in used_lanes):
                if index + selected_lane >= context.record_length:
                    raise InterpreterError("pc %d: reads record word %d past the loaded record (%d words)"
                                           % (context.program_counter - 1, index + selected_lane,
                                              context.record_length))
            lanes = [context.record[index + lane] if index + lane < isa.RECORD_BUFFER_WORDS else 0
                     for lane in range(3)]
        else:   # uniform
            lanes = [environment.uniforms[index + lane] & MASK32 if index + lane < len(environment.uniforms) else 0
                     for lane in range(3)]
        selected = [lanes[lane_selection[lane]] for lane in range(3)]
        if negate:
            selected = [lane ^ SIGN for lane in selected]
        return selected

    def write(destination, mask, lanes):
        for lane in range(3):
            if mask >> lane & 1:
                context.registers[destination][lane] = lanes[lane] & MASK32
                context.register_written[destination][lane] = True

    def set_flag(flag, mode, condition):
        if mode == isa.FLAG_MODES["and"]:
            condition = read_flag(flag) and condition
        elif mode == isa.FLAG_MODES["or"]:
            condition = read_flag(flag) or condition
        context.flags[flag] = bool(condition)
        context.flag_written[flag] = True

    for step in range(1, step_limit + 1):
        if context.program_counter >= len(words):
            raise RuntimeError("program counter %d ran off the program" % context.program_counter)
        word = words[context.program_counter]
        context.program_counter += 1
        opcode = isa.OPCODE_NAMES[field(word, isa.OPCODE_OFFSET, isa.OPCODE_BITS)]
        destination = field(word, isa.DESTINATION_OFFSET, isa.REGISTER_BITS)
        mask = field(word, isa.MASK_OFFSET, isa.MASK_BITS)
        flag = field(word, isa.FLAG_OFFSET, isa.FLAG_BITS)
        mode = field(word, isa.FLAG_MODE_OFFSET, isa.FLAG_MODE_BITS)
        source_a_bits = field(word, isa.SOURCE_A_OFFSET, isa.SOURCE_BITS)
        source_b_bits = field(word, isa.SOURCE_B_OFFSET, isa.SOURCE_BITS)
        immediate = source_b_bits
        # Lane-wise ops compute the lanes in their mask; scalar ops and compares use lane x
        if opcode in ("ADD", "SUB", "MUL", "MOV", "MIN", "MAX", "SEL", "IADD", "IAND", "IOR"):
            used_lanes = [lane for lane in range(3) if mask >> lane & 1]
        elif opcode in ("DIV", "SQRT", "ITOF", "IMULHI", "FLT", "FLE", "IEQ", "LOAD"):
            used_lanes = [0]
        elif opcode == "PUSH":
            used_lanes = [0, 1]
        else:
            used_lanes = [0, 1, 2]

        if opcode == "NOP":
            pass
        elif opcode in ("ADD", "SUB", "MUL"):
            function = {"ADD": numpy.add, "SUB": numpy.subtract, "MUL": numpy.multiply}[opcode]
            first, second = read_source(source_a_bits), read_source(source_b_bits)
            write(destination, mask, [float_operation(function, first[lane], second[lane]) for lane in range(3)])
        elif opcode == "DIV":
            quotient = float_operation(numpy.divide, read_source(source_a_bits)[0], read_source(source_b_bits)[0])
            write(destination, mask, [quotient] * 3)
        elif opcode == "SQRT":
            root = float_operation(numpy.sqrt, read_source(source_a_bits)[0])
            write(destination, mask, [root] * 3)
        elif opcode == "ITOF":
            value = sign_extend(read_source(source_a_bits)[0], 32)
            converted = flush_denormal(float_to_word(numpy.float32(numpy.float64(value))))
            write(destination, mask, [converted] * 3)
        elif opcode == "MOV":
            write(destination, mask, read_source(source_a_bits))
        elif opcode in ("MIN", "MAX"):
            first, second = read_source(source_a_bits), read_source(source_b_bits)
            if opcode == "MIN":
                lanes = [second[lane] if float_less_than(second[lane], first[lane]) else first[lane] for lane in range(3)]
            else:
                lanes = [second[lane] if float_less_than(first[lane], second[lane]) else first[lane] for lane in range(3)]
            write(destination, mask, lanes)
        elif opcode == "SEL":
            write(destination, mask, read_source(source_a_bits) if read_flag(flag) else read_source(source_b_bits))
        elif opcode == "IADD":
            addend = sign_extend(immediate, isa.IMMEDIATE_BITS)
            write(destination, mask, [(lane + addend) & MASK32 for lane in read_source(source_a_bits)])
        elif opcode in ("IAND", "IOR"):
            first, second = read_source(source_a_bits), read_source(source_b_bits)
            if opcode == "IAND":
                write(destination, mask, [first[lane] & second[lane] for lane in range(3)])
            else:
                write(destination, mask, [first[lane] | second[lane] for lane in range(3)])
        elif opcode == "IMULHI":
            product = ((read_source(source_a_bits)[0] & 0xFFFF) * (read_source(source_b_bits)[0] & 0xFFFF)) >> 16
            write(destination, mask, [product] * 3)
        elif opcode in ("FLT", "FLE"):
            first, second = read_source(source_a_bits)[0], read_source(source_b_bits)[0]
            if opcode == "FLT":
                condition = float_less_than(first, second)
            else:
                condition = not float_less_than(second, first)
            set_flag(flag, mode, condition)
        elif opcode == "IEQ":
            set_flag(flag, mode, read_source(source_a_bits)[0] == read_source(source_b_bits)[0])
        elif opcode == "VZERO":
            set_flag(flag, mode, all(float_is_zero(lane) for lane in read_source(source_a_bits)))
        elif opcode == "BR":
            if read_flag(flag):
                context.program_counter = immediate
        elif opcode == "BRN":
            if not read_flag(flag):
                context.program_counter = immediate
        elif opcode == "JMP":
            context.program_counter = immediate
        elif opcode == "LOAD":
            kind = kind_names[immediate]
            record = environment.memories[kind][read_source(source_a_bits)[0]]
            context.record[:len(record)] = [word & MASK32 for word in record]   # later words keep leftovers
            context.record_length = len(record)
        elif opcode == "SLOAD":
            write(destination, mask, list(environment.slot.get(immediate, [0, 0, 0])))
        elif opcode == "SSTORE":
            environment.slot[immediate] = read_source(source_a_bits)
        elif opcode == "PUSH":
            lanes = read_source(source_a_bits)
            if immediate & 1:   # PUSH.reset
                environment.stack.clear()
            environment.stack.append((lanes[0], lanes[1]))
        elif opcode == "POP":
            empty = not environment.stack
            if not empty:
                node, distance = environment.stack.pop()
                write(destination, mask & 0b011, [node, distance, 0])
            set_flag(flag, mode, empty)
        elif opcode == "RAND":
            write(destination, mask, [environment.next_random()] * 3)
        elif opcode == "EXIT":
            environment.exit_queue = immediate
            return context, step
        else:
            raise RuntimeError("unimplemented opcode %s" % opcode)
    raise RuntimeError("no EXIT within %d instructions" % step_limit)
