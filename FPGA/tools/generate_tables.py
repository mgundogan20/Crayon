"""Writes the float32 lookup tables used by the tracer RTL as $readmemh files.

cosine_table.mem            1024 entries: cos(2*pi*k/1024). sin(x) is entry (k - 256) mod 1024.
smoothness_cosine_table.mem  256 entries: cos((pi/256) * (255 - smoothness)), the cosine of the
                             largest perturbation angle in FakePGA.BounceBVH.
angle_table.mem             1024 two-word records {sin, cos} (cos in the low word): the stage
                             engines' "angle" LOAD kind, cos = cosine_table[k] and
                             sin = cosine_table[(k - 256) mod 1024], exactly direction_perturber's values.

Run from anywhere: python3 FPGA/tools/generate_tables.py
"""
import math
import os
import struct

output_directory = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "FPGA.srcs", "sources_1", "new")


def float_hex(value):
    return "%08X" % struct.unpack("<I", struct.pack("<f", value))[0]


def write_table(name, values):
    with open(os.path.join(output_directory, name), "w") as table_file:
        for value in values:
            table_file.write(float_hex(value) + "\n")


cosines = [math.cos(2 * math.pi * index / 1024) for index in range(1024)]
write_table("cosine_table.mem", cosines)
with open(os.path.join(output_directory, "angle_table.mem"), "w") as table_file:
    for index in range(1024):
        table_file.write(float_hex(cosines[(index - 256) % 1024]) + float_hex(cosines[index]) + "\n")
write_table("smoothness_cosine_table.mem", [math.cos((math.pi / 256) * (255 - smoothness)) for smoothness in range(256)])
