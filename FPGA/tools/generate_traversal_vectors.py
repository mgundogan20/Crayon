"""Writes the stimulus and expected results for traversal_tb (roadmap step 6).

    python3 FPGA/tools/generate_traversal_vectors.py

Two sets, each a scene plus one ray per slot; the expected slot fields and final
exits come from box.asm + triangle.asm in microcode_pipeline, which must also
agree with the float32 ports of BVH.ClosestHit / BVH.Occluded (checked here):
  traversal_tree_*    the bvh_traversal_tb tree and its 12 rays
  traversal_random_*  a random scene of RANDOM_TRIANGLE_COUNT triangles and
                      RANDOM_RAY_COUNT rays in both modes, all in flight at once
Per set: _nodes.mem, _triangles.mem (scene records), _slots.mem (initial fields,
slot x SLOT_FIELD_COUNT), _expected.mem (final fields), _exits.mem (final exit
per slot: 0 closest_done, 1 any_clear, 2 occluded, FF unused). Counts, the
root, and the programs' exit numbers go to traversal_vectors.vh.
"""
import os
import sys

import numpy

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import microcode_assembler as assembler          # noqa: E402
import microcode_isa as isa                      # noqa: E402
import microcode_pipeline as pipeline_model      # noqa: E402
import traversal_reference as reference          # noqa: E402

tools_directory = os.path.dirname(os.path.abspath(__file__))
vector_directory = os.path.join(tools_directory, "..", "FPGA.srcs", "sim_1", "new")

SLOT_FIELD_COUNT = 16
RANDOM_TRIANGLE_COUNT = 64
RANDOM_RAY_COUNT = 256
FINAL_EXITS = {("box", "closest_done"): 0, ("box", "any_clear"): 1, ("triangle", "occluded"): 2}


def load_program(name):
    with open(os.path.join(assembler.microcode_directory, name + ".asm")) as source_file:
        return assembler.assemble(source_file.read())


def write_lines(name, lines):
    with open(os.path.join(vector_directory, name), "w") as output_file:
        output_file.write("\n".join(lines) + "\n")


def words_hex(words):
    return "".join("%08X" % (word & 0xFFFFFFFF) for word in reversed(words))


def power_of_two(count):
    value = 1
    while value < count:
        value *= 2
    return value


def write_set(prefix, scene, programs):
    records = reference.scene_records(scene)
    uniforms = [0] * isa.UNIFORM_COUNT
    uniforms[isa.UNIFORM_FIELDS["root_node"]] = len(scene["nodes"]) - 1
    pipeline = pipeline_model.Pipeline(programs, pipeline_model.TRAVERSAL_ROUTES, records, uniforms)
    slot_count = power_of_two(len(scene["rays"]))
    initial, expected, exits = {}, {}, {}
    counts = {"passes": 0, "triangle passes": 0, "closest hits": 0, "occluded": 0}
    for slot, ray in enumerate(scene["rays"]):
        _, mode, origin, direction, limit = ray
        fields = pipeline_model.traversal_fields(mode, origin, direction, limit)
        result = pipeline.run_ray(fields, "box", "new")
        outcome = pipeline_model.traversal_outcome(result)
        wanted = pipeline_model.reference_outcome(reference.reference_result(scene, mode, origin, direction, limit))
        if outcome != wanted:
            raise RuntimeError("%s %s: pipeline %s, C# port %s" % (prefix, ray[0], outcome, wanted))
        initial[slot] = fields
        expected[slot] = result.fields
        exits[slot] = FINAL_EXITS[result.final]
        counts["passes"] += len(result.passes)
        counts["triangle passes"] += sum(1 for program, _, _ in result.passes if program == "triangle")
        counts["closest hits"] += outcome[0] == "closest" and outcome[1] >= 0
        counts["occluded"] += outcome == ("any", True)
    write_lines(prefix + "_nodes.mem", [words_hex(record) for record in records["node"]])
    write_lines(prefix + "_triangles.mem", [words_hex(record) for record in records["triangle"]])
    write_lines(prefix + "_slots.mem", [words_hex(initial.get(slot, {}).get(field, [0, 0, 0]))
                                        for slot in range(slot_count) for field in range(SLOT_FIELD_COUNT)])
    write_lines(prefix + "_expected.mem", [words_hex(expected.get(slot, {}).get(field, [0, 0, 0]))
                                           for slot in range(slot_count) for field in range(SLOT_FIELD_COUNT)])
    write_lines(prefix + "_exits.mem", ["%02X" % exits.get(slot, 0xFF) for slot in range(slot_count)])
    print("%s: %d triangles, %d nodes, %d rays, %d passes (%d triangle tests), %d closest hits, %d occluded"
          % (prefix, len(scene["triangles"]), len(scene["nodes"]), len(scene["rays"]), counts["passes"],
             counts["triangle passes"], counts["closest hits"], counts["occluded"]))
    return {"RAY_COUNT": len(scene["rays"]), "SLOT_COUNT": slot_count, "NODE_COUNT": len(scene["nodes"]),
            "TRIANGLE_COUNT": len(scene["triangles"]), "PASS_COUNT": counts["passes"]}


def main():
    programs = {"box": load_program("box"), "triangle": load_program("triangle")}
    sets = {"TREE": write_set("traversal_tree", reference.tree_scene(), programs),
            "RANDOM": write_set("traversal_random",
                                reference.random_scene(numpy.random.RandomState(16), RANDOM_TRIANGLE_COUNT,
                                                       RANDOM_RAY_COUNT), programs)}
    with open(os.path.join(vector_directory, "traversal_vectors.vh"), "w") as header_file:
        header_file.write("// GENERATED by FPGA/tools/generate_traversal_vectors.py. Do not edit.\n")
        header_file.write("localparam integer TRAVERSAL_FIELD_COUNT = %d;\n" % SLOT_FIELD_COUNT)
        for set_name, values in sets.items():
            for name, value in values.items():
                header_file.write("localparam integer %s_%s = %d;\n" % (set_name, name, value))
        for program_name, program in programs.items():
            for exit_name, number in sorted(program.queues.items(), key=lambda item: item[1]):
                header_file.write("localparam integer %s_EXIT_%s = %d;\n"
                                  % (program_name.upper(), exit_name.upper(), number))
        for (program_name, exit_name), number in sorted(FINAL_EXITS.items(), key=lambda item: item[1]):
            header_file.write("localparam integer FINAL_%s = %d;\n" % (exit_name.upper(), number))


if __name__ == "__main__":
    main()
