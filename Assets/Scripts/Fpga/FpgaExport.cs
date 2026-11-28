// Writes a folder with everything needed to render one view on the FPGA (board or RTL simulation)
// and compare it with FakePGA. Used by FakePGA's "Export FPGA scene" and by the demo's FPGA modes.
// Keep this file free of UnityEngine.
//
//   scene.bin          UART load + render commands (send with FPGA/host/fpga_render.py)
//   reference_rgb.hex  FakePGA's render of the same view: one RRGGBB line per pixel, pixel index
//                      y * width + x. With N samples it is AverageSamples of seeds seed..seed+N-1,
//                      the same average the host computes from N FPGA frames.
//   params.txt         width height nodes triangles materials lights samples
//                      (read by RtReference compare, raytrace_tb, and fpga_render.py)
//
// Samples: the render command carries N. The FPGA renders the frame N times with seeds seed,
// seed+1, ..., rounds each pass to 8 bits, sums the passes on the chip (rt_frame_accum), and
// returns (sum + N/2) / N per channel. ReferenceImage computes FakePGA's image the same way.
using System;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;

public static class FpgaExport
{
    // Returns FakePGA's reference image as RGB bytes. Throws if the scene does not fit the FPGA.
    public static byte[] Write(string dir, RtScene scene, RtCamera cam, int bounces, bool shadowRays, uint seed,
                               int samples = 1)
    {
        string limits = FpgaProtocol.CheckLimits(scene, cam, bounces, samples);
        if (limits != null)
            throw new InvalidOperationException("This scene does not fit the FPGA: " + limits);

        Directory.CreateDirectory(dir);
        foreach (string stale in new[] { "fpga_rgb.hex", "fpga.ppm", "comparison.ppm" })
        {
            string path = Path.Combine(dir, stale);
            if (File.Exists(path)) File.Delete(path);
        }

        byte[] load = FpgaProtocol.EncodeLoad(scene);
        byte[] render = FpgaProtocol.EncodeRender(cam, bounces, shadowRays, seed, samples);
        File.WriteAllBytes(Path.Combine(dir, "scene.bin"), load.Concat(render).ToArray());

        byte[] rgb = ReferenceImage(scene, cam, bounces, shadowRays, seed, samples);
        WriteRgbHex(Path.Combine(dir, "reference_rgb.hex"), rgb);
        File.WriteAllText(Path.Combine(dir, "params.txt"),
            $"{cam.xRes} {cam.yRes} {scene.nodes.Length} {scene.triangles.Length} {scene.materials.Length} {scene.lights.Length} {samples}\n");
        return rgb;
    }

    // FakePGA's image as the FPGA path computes it: each sample rounded to 8 bits (what one FPGA
    // frame holds), then the samples averaged per channel with rounding (AverageSamples)
    public static byte[] ReferenceImage(RtScene scene, RtCamera cam, int bounces, bool shadowRays, uint seed, int samples)
    {
        int pixels = cam.xRes * cam.yRes;
        var sum = new int[pixels * 3];
        System.Threading.Tasks.Parallel.For(0, pixels, i =>
        {
            for (int k = 0; k < samples; k++)
            {
                RayVector3 c = FakePGACore.TracePixel(cam, scene, bounces, shadowRays, i % cam.xRes, i / cam.xRes,
                                                      unchecked(seed + (uint)k));
                sum[3 * i] += FakePGACore.ToByte(c.x);
                sum[3 * i + 1] += FakePGACore.ToByte(c.y);
                sum[3 * i + 2] += FakePGACore.ToByte(c.z);
            }
        });
        return AverageSamples(sum, samples);
    }

    // Per-channel sums of N 8-bit frames -> rounded average (what rt_frame_accum returns)
    public static byte[] AverageSamples(int[] sum, int samples)
    {
        var rgb = new byte[sum.Length];
        for (int i = 0; i < sum.Length; i++) rgb[i] = (byte)((sum[i] + samples / 2) / samples);
        return rgb;
    }

    public static void WriteRgbHex(string path, byte[] rgb)
    {
        var sb = new StringBuilder(rgb.Length * 3);
        for (int i = 0; i < rgb.Length; i += 3)
            sb.Append(rgb[i].ToString("X2")).Append(rgb[i + 1].ToString("X2")).Append(rgb[i + 2].ToString("X2")).Append('\n');
        File.WriteAllText(path, sb.ToString());
    }

    // Reads an RRGGBB-per-line file (fpga_rgb.hex from the board or the simulation)
    public static byte[] ReadRgbHex(string path, int pixels)
    {
        string[] lines = File.ReadAllLines(path).Where(l => l.Trim().Length > 0).ToArray();
        if (lines.Length != pixels)
            throw new InvalidDataException($"{path}: expected {pixels} pixels, found {lines.Length}");
        var rgb = new byte[pixels * 3];
        for (int i = 0; i < pixels; i++)
        {
            uint v = uint.Parse(lines[i].Trim(), NumberStyles.HexNumber, CultureInfo.InvariantCulture);
            rgb[3 * i] = (byte)(v >> 16);
            rgb[3 * i + 1] = (byte)(v >> 8);
            rgb[3 * i + 2] = (byte)v;
        }
        return rgb;
    }
}
