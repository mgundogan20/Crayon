"""Tests for the stage-engine assembler and interpreter (roadmap step 3).

    python3 FPGA/tools/test_microcode.py

Prints 'N/N checks passed' and 'ALL TESTS PASSED' like the RTL testbenches.
  - single instructions: operand swizzle/negate/mask, compares and flag modes,
    MIN/MAX on +-0, denormal flushing, integer ops, stack, branches
  - triangle.asm on the triangle_intersector_tb vectors
  - triangle.asm on random rays/triangles against a float32 port of
    FakePGA.IntersectTriangle plus the traversal's range check
    (1e-7 < t < limit), both modes: accept/reject and (t, u, v) bit-identical
  - box.asm + triangle.asm in microcode_pipeline on the bvh_traversal_tb tree
    (its known answers) and on random scenes, both modes, against float32
    ports of BVH.ClosestHit / BVH.Occluded (traversal_reference.py)
"""
import os
import sys

import numpy

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import microcode_assembler as assembler          # noqa: E402
import microcode_interpreter as interpreter      # noqa: E402
import microcode_isa as isa                      # noqa: E402
import microcode_pipeline as pipeline_model      # noqa: E402
import traversal_reference as reference          # noqa: E402

pass_count = 0
fail_count = 0


def check(label, condition, detail=""):
    global pass_count, fail_count
    if condition:
        pass_count += 1
    else:
        fail_count += 1
        print("%s: FAILED %s" % (label, detail))


def word(value):
    return interpreter.float_to_word(numpy.float32(value))


def vector_words(x, y, z):
    return [word(x), word(y), word(z)]


def value(word_bits):
    return float(interpreter.word_to_float(word_bits))


def run_text(text, environment=None, registers=None):
    program = assembler.assemble(".queue done 0\n" + text + "\n EXIT done\n")
    context = interpreter.Context()
    for index, lanes in (registers or {}).items():
        context.set_register(index, lanes)
    context, _ = interpreter.run(program.words, program.constants, environment or interpreter.Environment(), context)
    return context


# ---- single instructions --------------------------------------------------

def test_instructions():
    context = run_text("MOV r1, -r0.zxy\nMOV r2.y, r0.z", registers={0: vector_words(1, 2, 3)})
    check("swizzle + negate", [value(lane) for lane in context.registers[1]] == [-3, -1, -2])
    check("lane mask", context.registers[2] == [0, word(3), 0])

    context = run_text("ADD r1, r0, #(0.5, 0.25, -3)\nMUL r2, r0, #2\nSUB r3, r0, r0.x",
                       registers={0: vector_words(1, 2, 3)})
    check("add", [value(lane) for lane in context.registers[1]] == [1.5, 2.25, 0])
    check("multiply broadcast constant", [value(lane) for lane in context.registers[2]] == [2, 4, 6])
    check("subtract broadcast lane", [value(lane) for lane in context.registers[3]] == [0, 1, 2])

    context = run_text("DIV r1, #1, r0.y\nSQRT r2.x, r0.z", registers={0: vector_words(1, 4, 9)})
    check("divide broadcasts", context.registers[1] == [word(0.25)] * 3)
    check("square root lane x", context.registers[2] == [word(3), 0, 0])

    tiny = 0x00000001   # smallest denormal
    context = run_text("ADD r1, r0, #0\nMUL r2, r0.y, r0.y", registers={0: [tiny, word(1e-30), 0]})
    check("denormal input flushes", context.registers[1][0] == 0)
    check("denormal result flushes", context.registers[2][0] == 0)

    context = run_text("FLT f0, r0.x, r0.y\nFLT f1, r0.y, r0.x\nFLE f2, r0.x, r0.y\n"
                       "FLT f3, r0.z, r0.x\nFLT.or f3, #1, r0.z\nFLT.and f3, r0.x, #5",
                       registers={0: [word(0.0), word(-0.0), word(7)]})
    check("+0 < -0 is false", not context.flags[0])
    check("-0 < +0 is false", not context.flags[1])
    check("+0 <= -0", context.flags[2])
    check("flag modes or / and", context.flags[3])

    context = run_text("MIN r1, r0, r0.yzx\nMAX r2, r0, r0.yzx", registers={0: vector_words(-1, 2, 0.5)})
    check("min", [value(lane) for lane in context.registers[1]] == [-1, 0.5, -1])
    check("max", [value(lane) for lane in context.registers[2]] == [2, 2, 0.5])

    context = run_text("IADD r1, r0, #-2\nIMULHI r2, r0.y, r0.z\nITOF r3, r1.x\nIEQ f0, r1.x, #int(-1)",
                       registers={0: [1, 0x8000, 6]})
    check("integer add wraps", context.registers[1][0] == 0xFFFFFFFF)
    check("multiply high", context.registers[2] == [3] * 3)
    check("int to float", context.registers[3][0] == word(-1))
    check("integer equal", context.flags[0])

    environment = interpreter.Environment(random_values=[0x12345678])
    context = run_text("MOV r0, #(5, 1.5, 0)\nMOV r2, #0\nPUSH r0\nPOP r1, f0\nFLT f1, #1, #0\nPOP.or r2, f1\n"
                       "RAND r3.z\nVZERO f2, r2", environment)
    check("push/pop", context.registers[1][:2] == [word(5), word(1.5)] and not context.flags[0])
    check("pop empty sets flag", context.flags[1] and context.registers[2] == [0, 0, 0])
    check("random", context.registers[3] == [0, 0, 0x12345678])
    check("vector is zero", context.flags[2])

    context = run_text("MOV r0, #(7, 2, 0)\nPUSH r0\nPUSH r0\nPUSH.reset r0.yxz\nPOP r1, f0\nPOP r2, f1")
    check("push reset empties the stack", context.registers[1][:2] == [word(2), word(7)]
          and not context.flags[0] and context.flags[1])

    context = run_text("MOV r1, #0\nloop: ADD r1, r1, #1\nFLT f0, r1.x, #3\nBR f0, loop\nSEL r2, f0, #10, #20")
    check("branch loop", value(context.registers[1][0]) == 3)
    check("select", value(context.registers[2][0]) == 20)

    program = assembler.assemble(".queue done 0\nMOV r1.xz, -@word2.yzx\nEXIT done")
    check("listing", "MOV" in assembler.listing(program))

    # Reads of anything not written since the start are errors
    for label, text in (("unwritten register", "MOV r1, r0"), ("unwritten lane", "MOV r0.x, #1\nMOV r1, r0"),
                        ("unwritten flag", "BR f3, end\nend: NOP"), ("record before LOAD", "MOV r1, @word0")):
        try:
            run_text(text)
            check("%s is an error" % label, False)
        except interpreter.InterpreterError:
            check("%s is an error" % label, True)
    check("masked lanes only", run_text("MOV r0.x, #1\nMOV r1.x, r0") is not None)

    environment = interpreter.Environment(uniforms=[11, 22, 33, 44])
    context = run_text("MOV r0, $root_node\nMOV r1, -$word2.zyx\nMOV r2, $word3", environment)
    check("uniform word", context.registers[0] == [11, 22, 33])
    check("uniform swizzle + negate", context.registers[1] == [0x80000000, 44 | 0x80000000, 33 | 0x80000000])
    check("uniform past the bus reads zero", context.registers[2] == [44, 0, 0])
    program = assembler.assemble(".queue done 0\nMOV r1, $root_node.x\nEXIT done")
    check("uniform listing", "$word0" in assembler.listing(program))


# ---- triangle.asm -----------------------------------------------------------

def triangle_record(material_id, V0, E1, E2, N1=(0, 0, 1), N2=(0, 0, 1), N3=(0, 0, 1)):
    words = [material_id & 0xFFFFFFFF]
    for vector in (V0, E1, E2, N1, N2, N3):
        words += vector_words(*vector)
    return words


def run_triangle(program, record, origin, direction, mode=reference.CLOSEST, limit=1e10):
    """(accepted, closest field): accepted = the hit is in range (closest mode: stored; any: occluded)."""
    slot = {isa.SLOT_FIELDS["origin"]: vector_words(*origin),
            isa.SLOT_FIELDS["direction"]: vector_words(*direction),
            isa.SLOT_FIELDS["trace"]: [mode, word(limit), 0],
            isa.SLOT_FIELDS["closest"]: [word(limit), 0, 0],
            isa.SLOT_FIELDS["candidate"]: [0, 0, 0]}
    environment = interpreter.Environment(memories={"triangle": [record]}, slot=slot)
    interpreter.run(program.words, program.constants, environment)
    if mode == reference.ANY:
        return environment.exit_queue == program.queues["occluded"], None
    stored = isa.SLOT_FIELDS["hit_triangle"] in environment.slot
    check("triangle exits continue", environment.exit_queue == program.queues["continue"])
    return stored, environment.slot[isa.SLOT_FIELDS["closest"]] if stored else None


def intersect_reference(V0, E1, E2, origin, direction):
    """FakePGA.IntersectTriangle in float32, Unity's Cross/Dot formulas."""
    f = numpy.float32

    def cross(a, b):
        return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])

    def dot(a, b):
        return (a[0] * b[0] + a[1] * b[1]) + a[2] * b[2]

    V0, E1, E2, origin, direction = [tuple(f(component) for component in vector)
                                     for vector in (V0, E1, E2, origin, direction)]
    epsilon = f(1e-7)
    P = cross(direction, E2)
    determinant = dot(E1, P)
    if -epsilon < determinant < epsilon:
        return False, None
    inverse = f(1) / determinant
    T = tuple(origin[lane] - V0[lane] for lane in range(3))
    u = dot(T, P) * inverse
    if u < 0 or u > 1:
        return False, None
    Q = cross(T, E1)
    v = dot(direction, Q) * inverse
    if v < 0 or u + v > 1:
        return False, None
    t = dot(E2, Q) * inverse
    return True, [interpreter.float_to_word(component) for component in (t, u, v)]


def test_triangle(program):
    # The vectors of triangle_intersector_tb: V0 = 0, E1 = x, E2 = y
    record = triangle_record(7, (0, 0, 0), (1, 0, 0), (0, 1, 0))
    cases = [
        ("inside", (0.25, 0.25, 1), (0, 0, -1), (1.0, 0.25, 0.25)),
        ("farther", (0.25, 0.5, 3), (0, 0, -1), (3.0, 0.25, 0.5)),
        ("edge u = 0", (0, 0.5, 1), (0, 0, -1), (1.0, 0.0, 0.5)),
        ("behind", (0.25, 0.25, -1), (0, 0, -1), None),   # t = -1: out of range
        ("u > 1", (2, 0.25, 1), (0, 0, -1), None),
        ("u < 0", (-0.5, 0.25, 1), (0, 0, -1), None),
        ("v < 0", (0.25, -0.5, 1), (0, 0, -1), None),
        ("u + v > 1", (0.6, 0.6, 1), (0, 0, -1), None),
        ("parallel", (0.25, 0.25, 1), (1, 0, 0), None),
    ]
    for label, origin, direction, expected in cases:
        hit, result = run_triangle(program, record, origin, direction)
        if expected is None:
            check("triangle tb %s: miss" % label, not hit)
        else:
            check("triangle tb %s: hit" % label, hit)
            if hit:
                got = [value(lane) for lane in result]
                check("triangle tb %s: t, u, v" % label,
                      all(abs(got[lane] - expected[lane]) <= 1e-6 * max(1, abs(expected[lane])) for lane in range(3)),
                      str(got))

    # Random rays aimed near random triangles: bit-identical to the float32 C# port
    random = numpy.random.RandomState(1)
    mismatches, hits = 0, 0
    case_count = 4000
    for case in range(case_count):
        mode = reference.ANY if case % 3 == 2 else reference.CLOSEST
        V0 = random.uniform(-5, 5, 3)
        E1 = random.uniform(-3, 3, 3)
        E2 = random.uniform(-3, 3, 3)
        target = V0 + random.uniform(-0.3, 1.0) * E1 + random.uniform(-0.3, 1.0) * E2
        origin = random.uniform(-10, 10, 3)
        direction = target - origin
        if case % 50 == 0:
            direction = E1.copy()                         # in the triangle plane: parallel
        limit = 1e10 if case % 4 == 0 else random.uniform(0.3, 1.5)   # t = 1 at the target
        record = triangle_record(0, V0, E1, E2)
        hit, result = run_triangle(program, record, origin, direction, mode, limit)
        reference_hit, reference_result = intersect_reference(V0, E1, E2, origin, direction)
        if reference_hit:
            t = numpy.float32(value(reference_result[0]))
            reference_hit = t > numpy.float32(1e-7) and t < numpy.float32(limit)
        if mode == reference.ANY:
            reference_result = None
        hits += reference_hit
        if hit != reference_hit or (hit and result != reference_result):
            mismatches += 1
            if mismatches <= 5:
                print("random case %d: interpreter %s %s, reference %s %s"
                      % (case, hit, result, reference_hit, reference_result))
    print("random triangles: %d cases, %d hits, %d mismatches" % (case_count, hits, mismatches))
    check("random triangles bit-identical to IntersectTriangle + range", mismatches == 0)
    check("random triangles cover hits and misses", 0.1 * case_count < hits < 0.9 * case_count)


# ---- box.asm + triangle.asm (traversal) ----------------------------------------

def load_program(name):
    with open(os.path.join(assembler.microcode_directory, name + ".asm")) as source_file:
        return assembler.assemble(source_file.read())


def traversal_pipeline(scene):
    uniforms = [0] * isa.UNIFORM_COUNT
    uniforms[isa.UNIFORM_FIELDS["root_node"]] = len(scene["nodes"]) - 1
    return pipeline_model.Pipeline({"box": load_program("box"), "triangle": load_program("triangle")},
                                   pipeline_model.TRAVERSAL_ROUTES, reference.scene_records(scene), uniforms)


def trace(pipeline, scene, ray):
    _, mode, origin, direction, limit = ray
    result = pipeline.run_ray(pipeline_model.traversal_fields(mode, origin, direction, limit), "box", "new")
    expected = pipeline_model.reference_outcome(reference.reference_result(scene, mode, origin, direction, limit))
    return pipeline_model.traversal_outcome(result), expected, result


def test_traversal():
    scene = reference.tree_scene()
    pipeline = traversal_pipeline(scene)
    for ray in scene["rays"]:
        label = ray[0]
        outcome, expected, result = trace(pipeline, scene, ray)
        check("tree %s: matches the C# port" % label, outcome == expected, "%s vs %s" % (outcome, expected))
        known = scene["expected"][label]
        if outcome[0] == "closest":
            check("tree %s: bvh_traversal_tb answer" % label, outcome[1] == (-1 if known is None else known))
        else:
            check("tree %s: bvh_traversal_tb answer" % label, outcome[1] == (known == "hit"))
    # Culling as in bvh_traversal_tb: one triangle test for "above" and "below", none for "gap"
    for label, tests in (("above", 1), ("below", 1), ("gap", 0)):
        ray = [ray for ray in scene["rays"] if ray[0] == label][0]
        _, _, result = trace(pipeline, scene, ray)
        check("tree %s: %d triangle tests" % (label, tests),
              sum(1 for program, _, _ in result.passes if program == "triangle") == tests)

    random = numpy.random.RandomState(6)
    totals = {"rays": 0, "mismatches": 0, "closest hits": 0, "occluded": 0, "passes": 0, "instructions": 0}
    for scene_number in range(4):
        scene = reference.random_scene(random, 48 + 16 * scene_number, 150)
        pipeline = traversal_pipeline(scene)
        for ray in scene["rays"]:
            outcome, expected, result = trace(pipeline, scene, ray)
            totals["rays"] += 1
            totals["passes"] += len(result.passes)
            totals["instructions"] += result.instructions
            totals["closest hits"] += outcome[0] == "closest" and outcome[1] >= 0
            totals["occluded"] += outcome == ("any", True)
            if outcome != expected:
                totals["mismatches"] += 1
                if totals["mismatches"] <= 5:
                    print("scene %d %s: pipeline %s, C# port %s" % (scene_number, ray[0], outcome, expected))
    print("random traversals: %(rays)d rays, %(closest hits)d closest hits, %(occluded)d occluded, "
          "%(passes)d passes, %(instructions)d instructions, %(mismatches)d mismatches" % totals)
    check("random traversals bit-identical to ClosestHit / Occluded", totals["mismatches"] == 0)
    check("random traversals cover hits", totals["closest hits"] > 100 and totals["occluded"] > 40)


def main():
    test_instructions()
    program = load_program("triangle")
    test_triangle(program)
    test_traversal()
    print("")
    print("%d/%d checks passed" % (pass_count, pass_count + fail_count))
    print("ALL TESTS PASSED" if fail_count == 0 else "TESTS FAILED")
    sys.exit(0 if fail_count == 0 else 1)


if __name__ == "__main__":
    main()
