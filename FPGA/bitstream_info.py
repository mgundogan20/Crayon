"""Manage the prebuilt bitstream committed in FPGA/bitstream/.

    python FPGA/bitstream_info.py publish [--from FPGA/output]
        Copies top.bit from a vivadoSynth.tcl output folder into FPGA/bitstream/ and writes
        BUILD_INFO.txt: build time, Vivado version, timing and utilization from the reports, and
        a SHA-256 of every RTL and constraints file the build used.
    python FPGA/bitstream_info.py check
        Reports whether the committed bitstream still matches the current RTL and constraints
        (exit code 1 if any file changed since it was built).
"""

import argparse
import datetime
import hashlib
import os
import re
import shutil
import sys

FPGA_DIR = os.path.dirname(os.path.abspath(__file__))
SOURCES = [os.path.join("FPGA.srcs", "sources_1", "new"), os.path.join("FPGA.srcs", "constrs_1", "new")]
# Single files that also decide what the bitstream contains (synthesis options)
SOURCE_FILES = ["synth_options.tcl"]
PREBUILT = os.path.join(FPGA_DIR, "bitstream")


def source_hashes():
    hashes = {}
    for folder in SOURCES:
        root = os.path.join(FPGA_DIR, folder)
        files = []
        for dirpath, _, names in os.walk(root):
            files += [os.path.join(dirpath, n) for n in names if n.endswith((".v", ".xdc"))]
        for path in sorted(files):
            with open(path, "rb") as f:
                # Line endings normalized so a Windows/Unix checkout hashes the same
                data = f.read().replace(b"\r\n", b"\n")
            name = folder.replace(os.sep, "/") + "/" + os.path.relpath(path, root).replace(os.sep, "/")
            hashes[name] = hashlib.sha256(data).hexdigest()
    for name in SOURCE_FILES:
        with open(os.path.join(FPGA_DIR, name), "rb") as f:
            hashes[name] = hashlib.sha256(f.read().replace(b"\r\n", b"\n")).hexdigest()
    return hashes


def report_lines(path, patterns):
    if not os.path.exists(path):
        return []
    text = open(path, encoding="utf-8", errors="replace").read().splitlines()
    return [line.strip() for line in text if any(re.search(p, line) for p in patterns)]


def timing_summary(path):
    """Worst setup and hold slack from report_timing_summary's design summary table."""
    if not os.path.exists(path):
        return None
    lines = open(path, encoding="utf-8", errors="replace").read().splitlines()
    for i, line in enumerate(lines):
        if line.strip().startswith("WNS(ns)"):
            values = lines[i + 2].split()
            met = any("All user specified timing constraints are met" in l for l in lines)
            return f"WNS {values[0]} ns, TNS {values[1]} ns, WHS {values[4]} ns, THS {values[5]} ns" + \
                   (" -- all timing constraints met" if met else " -- TIMING NOT MET")
    return None


def core_clock_mhz():
    """The core clock: CLK_HZ's default in top.v."""
    text = open(os.path.join(FPGA_DIR, SOURCES[0], "top.v"), encoding="utf-8").read()
    match = re.search(r"parameter\s+integer\s+CLK_HZ\s*=\s*([\d_]+)", text)
    return f"{int(match.group(1).replace('_', '')) / 1e6:g}" if match else "?"


def publish(build_dir):
    bit = os.path.join(build_dir, "top.bit")
    if not os.path.exists(bit):
        sys.exit(f"{bit} not found: run vivado -mode batch -source FPGA/vivadoSynth.tcl first")
    timing = timing_summary(os.path.join(build_dir, "post_impl_timing.rpt"))
    if timing is None or "NOT MET" in timing:
        sys.exit(f"Refusing to publish: post-route timing is {'missing' if timing is None else 'not met'} ({timing})")

    os.makedirs(PREBUILT, exist_ok=True)
    shutil.copy2(bit, os.path.join(PREBUILT, "top.bit"))
    version = None
    for line in report_lines(os.path.join(build_dir, "post_impl_timing.rpt"), [r"Tool Version"]):
        version = line.split(":", 1)[1].strip().rstrip("|").strip()
        break
    util = []
    for line in report_lines(os.path.join(build_dir, "post_impl_utilization.rpt"),
                             [r"^\| Slice LUTs ", r"^\| Slice Registers ", r"^\| Block RAM Tile ", r"^\| DSPs "]):
        if line.split("|")[1].strip() not in [u.split("|")[1].strip() for u in util]:
            util.append(line)
    power = report_lines(os.path.join(build_dir, "post_impl_power.rpt"), [r"^\| Total On-Chip Power"])
    bit_hash = hashlib.sha256(open(bit, "rb").read()).hexdigest()

    with open(os.path.join(PREBUILT, "BUILD_INFO.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write(f"Prebuilt bitstream for the Nexys 4 DDR / Nexys A7-100T (xc7a100tcsg324-1), {core_clock_mhz()} MHz.\n")
        f.write("Program it with: vivado -mode batch -source FPGA/vivadoBitstream.tcl\n")
        f.write("Check it still matches the sources with: python FPGA/bitstream_info.py check\n\n")
        f.write(f"Published:  {datetime.datetime.now().astimezone().isoformat(timespec='seconds')}\n")
        f.write(f"Built with: {version or 'Vivado (version not recorded)'} using FPGA/vivadoSynth.tcl\n")
        f.write(f"Timing:     {timing}\n")
        for line in util + power:
            cells = [c.strip() for c in line.strip("|").split("|")]
            f.write(f"            {cells[0]}: {cells[1]}" + (f" of {cells[4]} ({cells[5]}%)" if len(cells) > 5 else "") + "\n")
        f.write(f"top.bit SHA-256: {bit_hash}\n\n")
        f.write("Sources (SHA-256, line endings normalized):\n")
        for name, digest in source_hashes().items():
            f.write(f"{digest}  {name}\n")
    print(f"Published {bit} to {PREBUILT} ({timing})")


def check():
    info = os.path.join(PREBUILT, "BUILD_INFO.txt")
    if not os.path.exists(info):
        sys.exit("No prebuilt bitstream: FPGA/bitstream/BUILD_INFO.txt is missing")
    recorded = {}
    for line in open(info, encoding="utf-8"):
        m = re.match(r"^([0-9a-f]{64})  (\S+)$", line.strip())
        if m:
            recorded[m.group(2)] = m.group(1)
    current = source_hashes()
    changed = sorted(n for n in current if recorded.get(n) != current[n])
    removed = sorted(n for n in recorded if n not in current)
    if not changed and not removed:
        print(f"FPGA/bitstream/top.bit matches the current sources ({len(current)} files)")
        return 0
    # Files only moved or renamed: same contents, so the bitstream is still valid
    if sorted(current.values()) == sorted(recorded.values()):
        print(f"FPGA/bitstream/top.bit matches the current sources ({len(current)} files; "
              f"{len(changed)} moved since it was published, `publish` updates the recorded paths)")
        return 0
    print("FPGA/bitstream/top.bit is OUT OF DATE; changed since it was built:")
    for name in changed:
        print(f"  {'added   ' if name not in recorded else 'modified'} {name}")
    for name in removed:
        print(f"  removed  {name}")
    print("Rebuild with vivadoSynth.tcl, then: python FPGA/bitstream_info.py publish")
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("publish")
    p.add_argument("--from", dest="build_dir", default=os.path.join(FPGA_DIR, "output"))
    sub.add_parser("check")
    args = parser.parse_args()
    if args.command == "publish":
        publish(args.build_dir)
        return 0
    return check()


if __name__ == "__main__":
    sys.exit(main())
