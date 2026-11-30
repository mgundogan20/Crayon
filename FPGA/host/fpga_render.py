"""Render a scene on the FPGA accelerator over the USB-UART.

Input is a scene stream: the UART load command followed by one render command, as written by
FakePGA's "Export FPGA scene" context menu in Unity (FpgaExport/scene.bin) or by
`RtReference scene <dir>` (<dir>/scene.bin). The board must be programmed and out of reset.

    python FPGA/host/fpga_render.py FpgaExport/scene.bin --port COM5

Steps: send the load command, wait until the light list is built (status bit 0), send the
render command, poll status until the frame is valid, then read the frame with READ_FRAME.
Samples: the render command carries the sample count (its last two bytes, set by the export).
The FPGA renders every sample itself and accumulates them in its frame buffer, so the averaged
frame is read back once.
Writes fpga.ppm (row 0 at the top) and fpga_rgb.hex (one RRGGBB line per pixel) next to the
scene file, so `RtReference compare <that folder>` can compare the frame with FakePGA's
reference image. Requires pyserial.
"""

import argparse
import os
import struct
import sys
import time

import serial

SYNC = 0xA5
CMD_RENDER = 0x5E
CMD_READ_FRAME = 0x5F
CMD_STATUS = 0x60
RENDER_BYTES = 64

STATUS_SCENE_READY = 0x01
STATUS_BUSY = 0x02
STATUS_FRAME_VALID = 0x04
STATUS_STACK_OVERFLOW = 0x08
STATUS_BAD_RENDER = 0x10


def read_exact(port, count, what):
    data = port.read(count)
    if len(data) != count:
        sys.exit(f"Timed out reading {what}: got {len(data)} of {count} bytes")
    return data


def status(port):
    port.write(bytes([SYNC, CMD_STATUS]))
    st, cycles = struct.unpack("<BI", read_exact(port, 5, "status"))
    return st, cycles


def wait_for(port, mask, timeout, what):
    deadline = time.monotonic() + timeout
    while True:
        st, cycles = status(port)
        if st & STATUS_BAD_RENDER:
            sys.exit("The FPGA rejected the render command (bad parameters or scene not ready)")
        if st & mask:
            return st, cycles
        if time.monotonic() > deadline:
            sys.exit(f"Timed out waiting for {what} (status 0x{st:02X})")
        time.sleep(0.01)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("scene", help="scene stream: load command followed by a render command")
    parser.add_argument("--port", default="COM5")
    parser.add_argument("--baud", type=int, default=3_000_000,
                        help="UART baud of the bitstream: 3000000 for top.bit, 12000000 for top_96MHz.bit")
    parser.add_argument("--out", default=None, help="PPM path (default: fpga.ppm next to the scene file)")
    parser.add_argument("--timeout", type=float, default=60.0, help="seconds to wait for the load and the render")
    parser.add_argument("--clock-mhz", type=float, default=75.0,
                        help="core clock of the bitstream: 75 for top.bit, 96 for top_96MHz.bit")
    args = parser.parse_args()

    stream = open(args.scene, "rb").read()
    render = stream[-(RENDER_BYTES + 2):]
    if len(stream) < RENDER_BYTES + 2 or render[0] != SYNC or render[1] != CMD_RENDER:
        sys.exit("The file does not end with a render command")
    load = stream[:-(RENDER_BYTES + 2)]
    width, height = struct.unpack_from("<HH", render, 2 + 52)
    samples = struct.unpack_from("<H", render, len(render) - 2)[0]
    clock_hz = args.clock_mhz * 1e6
    folder = os.path.dirname(os.path.abspath(args.scene))

    with serial.Serial(args.port, args.baud, timeout=2) as port:
        port.reset_input_buffer()
        start = time.monotonic()
        port.write(load)
        port.flush()
        wait_for(port, STATUS_SCENE_READY, args.timeout, "the scene load")
        print(f"Scene loaded: {len(load)} bytes in {time.monotonic() - start:.2f} s")

        render_start = time.monotonic()
        port.write(render)
        port.flush()
        st, cycles = wait_for(port, STATUS_FRAME_VALID, args.timeout, "the render")
        if st & STATUS_STACK_OVERFLOW:
            print("Warning: a traversal stack overflowed; some rays may have missed geometry")
        print(f"Rendered {width}x{height} x {samples} sample(s) in {cycles} cycles "
              f"({cycles / clock_hz * 1e3:.3f} ms at {args.clock_mhz:g} MHz, {cycles // max(samples, 1)} per sample)")

        port.write(bytes([SYNC, CMD_READ_FRAME]))
        pixels = read_exact(port, width * height * 3, "the frame")
        print(f"Frame read back; {time.monotonic() - render_start:.2f} s for render and readback")

    out = args.out or os.path.join(folder, "fpga.ppm")
    with open(out, "wb") as f:
        f.write(f"P6\n{width} {height}\n255\n".encode("ascii"))
        for row in range(height - 1, -1, -1):          # pixel index y * width + x, y = 0 at the bottom
            f.write(pixels[3 * width * row:3 * width * (row + 1)])
    hex_path = os.path.join(folder, "fpga_rgb.hex")
    with open(hex_path, "w") as f:
        for i in range(width * height):
            f.write("%02X%02X%02X\n" % (pixels[3 * i], pixels[3 * i + 1], pixels[3 * i + 2]))
    print(f"Wrote {out} and {hex_path}")
    if os.path.exists(os.path.join(folder, "reference_rgb.hex")):
        print(f'Compare with FakePGA: dotnet run --project FPGA/testcases/RtReference -- compare "{folder}"')


if __name__ == "__main__":
    main()
