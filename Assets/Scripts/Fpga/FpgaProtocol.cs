// Byte-level encoder for the FPGA's UART protocol (see FPGA/README section in the repository
// README). Used by FakePGA's scene exporter and by the dotnet reference tool. All multi-byte fields
// are little-endian; geometry and colors are signed Q16.16 fixed point.
// Keep this file free of UnityEngine.
using System;
using System.Collections.Generic;

public static class FpgaProtocol
{
    public const byte Sync = 0xA5;
    public const byte CmdLoad = 0x5A;
    public const byte CmdFetchNode = 0x5B;
    public const byte CmdFetchTriangle = 0x5C;
    public const byte CmdFetchMaterial = 0x5D;
    public const byte CmdRender = 0x5E;
    public const byte CmdReadFrame = 0x5F;
    public const byte CmdStatus = 0x60;

    public const int NodeBytes = 40;      // int left, right, id; uint morton; Q16.16 min[3], max[3]
    public const int TriangleBytes = 76;  // int material; Q16.16 v0, e1, e2, n0, n1, n2
    public const int MaterialBytes = 25;  // byte smoothness; Q16.16 emission[3], diffuse[3]
    public const int RenderBytes = 64;    // see EncodeRender

    // Status byte returned by CmdStatus (followed by the last render's cycle count, uint32)
    public const byte StatusSceneReady = 0x01;
    public const byte StatusBusy = 0x02;
    public const byte StatusFrameValid = 0x04;
    public const byte StatusStackOverflow = 0x08;
    public const byte StatusBadRender = 0x10;

    // Capacities of the default FPGA build (top.v parameters)
    public const int MaxNodes = 4095;
    public const int MaxTriangles = 2047;
    public const int MaxMaterials = 16;
    public const int MaxPixels = 16384;     // frame buffer
    public const int MaxSide = 256;
    public const int MaxBounces = 7;
    public const int MaxSamples = 256;     // samples per pixel, summed on the chip (16-bit sums)
    public const float MaxCoordinate = 16f; // keep geometry well inside Q16.16 range

    // The bitstreams in FPGA/bitstream/ and their UART baud and core clock (vivadoSynth.tcl --baud,
    // --clk_hz). The host finds the board by trying each baud, fastest first; the baud that answers
    // tells which build is on the board, and so the clock that converts cycle counts to time.
    // top.bit is board-tested; top_96MHz.bit met timing but has not been run on a board yet.
    public static readonly (int baud, double clockHz, string bitstream)[] Builds =
    {
        (12_000_000, 96e6, "top_96MHz.bit"),
        (3_000_000, 75e6, "top.bit"),
    };

    // Null when the scene and render settings fit the FPGA, otherwise what does not fit
    public static string CheckLimits(RtScene scene, in RtCamera cam, int bounces, int samples = 1)
    {
        var problems = new List<string>();
        if (samples < 1 || samples > MaxSamples) problems.Add($"{samples} samples (1..{MaxSamples})");
        if (scene.nodes.Length > MaxNodes) problems.Add($"{scene.nodes.Length} BVH nodes (max {MaxNodes})");
        if (scene.triangles.Length > MaxTriangles) problems.Add($"{scene.triangles.Length} triangles (max {MaxTriangles})");
        if (scene.materials.Length > MaxMaterials) problems.Add($"{scene.materials.Length} materials (max {MaxMaterials})");
        if (cam.xRes < 1 || cam.yRes < 1 || cam.xRes > MaxSide || cam.yRes > MaxSide || cam.xRes * cam.yRes > MaxPixels)
            problems.Add($"resolution {cam.xRes}x{cam.yRes} (each side 1..{MaxSide}, at most {MaxPixels} pixels)");
        if (bounces < 0 || bounces > MaxBounces) problems.Add($"{bounces} bounces (max {MaxBounces})");
        foreach (RtTriangle t in scene.triangles)
        {
            float m = Math.Max(Math.Abs(t.v0.x), Math.Max(Math.Abs(t.v0.y), Math.Abs(t.v0.z)));
            if (m > MaxCoordinate) { problems.Add($"geometry beyond ±{MaxCoordinate} units"); break; }
        }
        return problems.Count == 0 ? null : string.Join(", ", problems);
    }

    public static int ToQ16(float value)
    {
        double scaled = Math.Round((double)value * 65536.0, MidpointRounding.ToEven);
        if (scaled > int.MaxValue) return int.MaxValue;
        if (scaled < int.MinValue) return int.MinValue;
        return (int)scaled;
    }

    public static float FromQ16(int value) => value / 65536f;

    static void PutU8(List<byte> o, int v) => o.Add((byte)v);
    static void PutU16(List<byte> o, int v) { o.Add((byte)v); o.Add((byte)(v >> 8)); }
    static void PutU32(List<byte> o, uint v)
    {
        o.Add((byte)v); o.Add((byte)(v >> 8)); o.Add((byte)(v >> 16)); o.Add((byte)(v >> 24));
    }
    static void PutI32(List<byte> o, int v) => PutU32(o, unchecked((uint)v));
    static void PutVec(List<byte> o, RayVector3 v) { PutI32(o, ToQ16(v.x)); PutI32(o, ToQ16(v.y)); PutI32(o, ToQ16(v.z)); }

    public static void AppendNode(List<byte> o, in RtNode n)
    {
        PutI32(o, n.left); PutI32(o, n.right); PutI32(o, n.id); PutU32(o, n.morton);
        PutVec(o, n.min); PutVec(o, n.max);
    }

    public static void AppendTriangle(List<byte> o, in RtTriangle t)
    {
        PutI32(o, t.material);
        PutVec(o, t.v0); PutVec(o, t.e1); PutVec(o, t.e2);
        PutVec(o, t.n0); PutVec(o, t.n1); PutVec(o, t.n2);
    }

    public static void AppendMaterial(List<byte> o, in RtMaterial m)
    {
        PutU8(o, m.smoothness);
        PutVec(o, m.emission); PutVec(o, m.diffuse);
    }

    // A5 5A, counts, then every node, triangle, and material record
    public static byte[] EncodeLoad(RtScene scene)
    {
        if (scene.nodes.Length == 0 || scene.triangles.Length == 0 || scene.materials.Length == 0)
            throw new ArgumentException("The FPGA loader needs at least one node, triangle, and material");
        if (scene.nodes.Length > 0xFFFF || scene.triangles.Length > 0xFFFF || scene.materials.Length > 0xFF)
            throw new ArgumentException("Scene is larger than the protocol's count fields");

        var o = new List<byte>();
        PutU8(o, Sync); PutU8(o, CmdLoad);
        PutU16(o, scene.nodes.Length); PutU16(o, scene.triangles.Length); PutU8(o, scene.materials.Length);
        foreach (RtNode n in scene.nodes) AppendNode(o, n);
        foreach (RtTriangle t in scene.triangles) AppendTriangle(o, t);
        foreach (RtMaterial m in scene.materials) AppendMaterial(o, m);
        return o.ToArray();
    }

    // Camera delta (radians per pixel) as unsigned Q0.32, for (x - xRes/2) * delta in hardware
    public static uint DeltaQ32(in RtCamera cam) => (uint)Math.Round(cam.Delta * 4294967296.0);

    // A5 5E, origin, forward, right, up (Q16.16), delta (Q0.32), xRes, yRes (uint16),
    // bounces (uint8), flags (bit 0: shadow rays), seed (uint32), samples (uint16, 1..MaxSamples).
    // The FPGA renders the samples with seeds seed..seed+samples-1 and averages them on the chip.
    public static byte[] EncodeRender(in RtCamera cam, int bounces, bool shadowRays, uint seed, int samples = 1)
    {
        var o = new List<byte>();
        PutU8(o, Sync); PutU8(o, CmdRender);
        PutVec(o, cam.origin); PutVec(o, cam.forward); PutVec(o, cam.right); PutVec(o, cam.up);
        PutU32(o, DeltaQ32(cam));
        PutU16(o, cam.xRes); PutU16(o, cam.yRes);
        PutU8(o, bounces); PutU8(o, shadowRays ? 1 : 0);
        PutU32(o, seed);
        PutU16(o, samples);
        return o.ToArray();
    }

    public static byte[] EncodeStatus() => new byte[] { Sync, CmdStatus };

    // Response: xRes * yRes * 3 bytes, R G B per pixel, pixel index y * xRes + x
    public static byte[] EncodeReadFrame() => new byte[] { Sync, CmdReadFrame };
}
