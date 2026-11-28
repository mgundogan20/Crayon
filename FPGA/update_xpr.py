"""Regenerate the design-source list of FPGA/FPGA.xpr from FPGA/rtl_files.txt.

    python FPGA/update_xpr.py

Run it after adding, removing, or moving RTL files, so opening FPGA.xpr in the Vivado GUI
builds the same design as vivadoSynth.tcl and the Verilator tests. Only the File entries of the
sources_1 file set are rewritten; the rest of the project file is left as it is.
"""

import os
import re
import sys

FPGA_DIR = os.path.dirname(os.path.abspath(__file__))


def rtl_files():
    with open(os.path.join(FPGA_DIR, "rtl_files.txt"), encoding="utf-8") as f:
        return [l.strip() for l in f if l.strip() and not l.strip().startswith("#")]


def main():
    xpr_path = os.path.join(FPGA_DIR, "FPGA.xpr")
    xpr = open(xpr_path, encoding="utf-8", newline="").read()
    nl = "\r\n" if "\r\n" in xpr else "\n"

    m = re.search(r'(<FileSet Name="sources_1"[^>]*>\s*<Filter Type="Srcs"/>)(.*?)(\s*<Config>)', xpr, re.S)
    if not m:
        sys.exit("Could not find the sources_1 file set in FPGA.xpr")

    missing = [p for p in rtl_files() if not os.path.exists(os.path.join(FPGA_DIR, "FPGA.srcs", "sources_1", "new", p))]
    if missing:
        sys.exit("Listed in rtl_files.txt but not found: " + ", ".join(missing))

    entries = []
    for path in rtl_files():
        entries.append(
            f'{nl}      <File Path="$PSRCDIR/sources_1/new/{path}">'
            f'{nl}        <FileInfo>'
            f'{nl}          <Attr Name="UsedIn" Val="synthesis"/>'
            f'{nl}          <Attr Name="UsedIn" Val="implementation"/>'
            f'{nl}          <Attr Name="UsedIn" Val="simulation"/>'
            f'{nl}        </FileInfo>'
            f'{nl}      </File>')
    updated = xpr[:m.start(2)] + "".join(entries) + xpr[m.end(2):]
    if updated == xpr:
        print("FPGA.xpr is already up to date")
        return
    with open(xpr_path, "w", encoding="utf-8", newline="") as f:
        f.write(updated)
    print(f"FPGA.xpr now lists {len(entries)} design sources from rtl_files.txt")


if __name__ == "__main__":
    main()
