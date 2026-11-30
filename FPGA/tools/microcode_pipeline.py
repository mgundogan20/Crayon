"""Several stage programs linked by queues, on the reference interpreter (roadmap step 6).

The software model of the ray pipeline: each ray slot keeps its fields and its
traversal stack across passes, and every pass runs one program on a fresh
context (registers do not survive a pass, so the interpreter's unwritten-read
check proves that each program reloads what it needs). An EXIT is routed by a
table {(program, exit name): (program, entry name)}; an exit that is not in the
table ends the ray there. With no RAND in the programs the result does not
depend on the order in which slots run, so the RTL must match it bit for bit
whatever its scheduling.

    pipeline = Pipeline({"box": box_program, "triangle": triangle_program}, ROUTES,
                        memories, uniforms)
    result = pipeline.run_ray(fields, "box", "new")
    result.final       ("box", "closest_done")    the exit that ended the ray
    result.fields      slot fields at the end
    result.passes      [("box", "new", "triangle"), ...]
"""
import microcode_interpreter as interpreter

STACK_DEPTH = 64   # stack_memory's stack_depth in top.v

# The traversal (step 6). Exits not listed end the ray.
TRAVERSAL_ROUTES = {
    ("box", "triangle"): ("triangle", "start"),
    ("triangle", "continue"): ("box", "continue"),
}


class RayResult(object):
    def __init__(self, final, fields, passes, instructions):
        self.final = final
        self.fields = fields
        self.passes = passes
        self.instructions = instructions


class Pipeline(object):
    def __init__(self, programs, routes, memories, uniforms, pass_limit=10000):
        self.programs = programs
        self.routes = routes
        self.memories = memories
        self.uniforms = uniforms
        self.pass_limit = pass_limit
        self.exit_names = {name: {number: exit_name for exit_name, number in program.queues.items()}
                           for name, program in programs.items()}

    def run_ray(self, fields, program_name, entry_name):
        environment = interpreter.Environment(memories=self.memories, uniforms=self.uniforms,
                                              slot={field: list(lanes) for field, lanes in fields.items()})
        passes, instructions = [], 0
        for _ in range(self.pass_limit):
            program = self.programs[program_name]
            environment.exit_queue = None
            interpreter.nan_seen[0] = False
            _, executed = interpreter.run(program.words, program.constants, environment,
                                          entry=program.entries[entry_name])
            instructions += executed
            if interpreter.nan_seen[0]:
                raise interpreter.InterpreterError("%s.%s produced a NaN" % (program_name, entry_name))
            if len(environment.stack) > STACK_DEPTH:
                raise RuntimeError("stack overflow (%d entries)" % len(environment.stack))
            exit_name = self.exit_names[program_name][environment.exit_queue]
            passes.append((program_name, entry_name, exit_name))
            route = self.routes.get((program_name, exit_name))
            if route is None:
                return RayResult((program_name, exit_name), environment.slot, passes, instructions)
            program_name, entry_name = route
        raise RuntimeError("ray did not finish in %d passes" % self.pass_limit)


# ---- traversal helpers (step 6) ----------------------------------------------------

def traversal_fields(mode, origin, direction, max_distance):
    """Slot fields a producer writes before sending a ray to box.asm's new entry."""
    import microcode_isa as isa
    import traversal_reference as reference
    return {isa.SLOT_FIELDS["origin"]: reference.vector_words(origin),
            isa.SLOT_FIELDS["direction"]: reference.vector_words(direction),
            isa.SLOT_FIELDS["trace"]: [mode, reference.word(max_distance), 0]}


def traversal_outcome(result):
    """('closest', triangle, t word, u word, v word) or ('any', occluded), from a finished ray."""
    import microcode_isa as isa
    if result.final == ("box", "closest_done"):
        triangle = result.fields[isa.SLOT_FIELDS["hit_triangle"]][0]
        triangle = triangle - (1 << 32) if triangle >> 31 else triangle
        return ("closest", triangle) + tuple(result.fields[isa.SLOT_FIELDS["closest"]])
    if result.final == ("box", "any_clear"):
        return ("any", False)
    if result.final == ("triangle", "occluded"):
        return ("any", True)
    raise RuntimeError("unexpected final exit %s" % (result.final,))


def reference_outcome(reference_result):
    """traversal_reference.reference_result in the same form as traversal_outcome."""
    import traversal_reference as reference
    if reference_result[0] == "closest":
        triangle, t, u, v = reference_result[1:]
        return ("closest", triangle, reference.word(t), reference.word(u), reference.word(v))
    return reference_result
