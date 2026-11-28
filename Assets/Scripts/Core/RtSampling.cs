// Deterministic sampling shared by FakePGA and the FPGA accelerator.
//
// Every random number is a hash of (pixel index, frame seed, pass/stream), so a ray's samples do
// not depend on thread scheduling or on the order rays are processed in. The FPGA computes the
// same 32-bit hash, which makes FakePGA and hardware renders directly comparable.
// Keep this file free of UnityEngine.
using System;

public static class RtSampling
{
    // Streams drawn per pass. Pass 0 generates the primary ray; pass b+1 is bounce b.
    public const int StreamLight = 0;
    public const int StreamCos = 1;
    public const int StreamPhi = 2;

    // Azimuth is quantized to 2^PhiBits steps (the FPGA uses a sine/cosine table of this size)
    public const int PhiBits = 10;

    // Cone half-angle of the primary-ray jitter in FakePGA.GeneratePrimaries
    public const double PrimaryJitterRadians = 0.001;

    static uint Rotate(uint x, int k) => (x << k) | (x >> (32 - k));

    // Bob Jenkins' lookup3 final mix: only add/xor/rotate, cheap in hardware
    public static uint Hash(uint a, uint b, uint c)
    {
        unchecked
        {
            a += 0xDEADBEEFu;
            b += 0xDEADBEEFu;
            c += 0xDEADBEEFu;
            c ^= b; c -= Rotate(b, 14);
            a ^= c; a -= Rotate(c, 11);
            b ^= a; b -= Rotate(a, 25);
            c ^= b; c -= Rotate(b, 16);
            a ^= c; a -= Rotate(c, 4);
            b ^= a; b -= Rotate(a, 14);
            c ^= b; c -= Rotate(b, 24);
            return c;
        }
    }

    public static uint Random(int pixel, uint seed, int pass, int stream) =>
        Hash((uint)pixel, seed, (uint)((pass << 8) | stream));

    // Uniform index in [0, count): multiply-shift instead of a modulo
    public static int PickIndex(uint random, int count) => (int)(((ulong)random * (uint)count) >> 32);

    // 1 - cos(max cone angle), computed in double so the FPGA's table and FakePGA agree
    public static double OneMinusCosDouble(double maxAngleRadians) => 1.0 - Math.Cos(maxAngleRadians);

    // Cone used for reflected bounces: (pi/256) * (255 - smoothness), as in FakePGA.BounceBVH
    public static double SmoothnessConeAngle(byte smoothness) => Math.PI / 256.0 * (255 - smoothness);

    public static float OneMinusCosForSmoothness(byte smoothness) =>
        (float)OneMinusCosDouble(SmoothnessConeAngle(smoothness));

    public static float PrimaryOneMinusCos => (float)OneMinusCosDouble(PrimaryJitterRadians);

    // Uniform direction inside the cone of half-angle acos(1 - oneMinusCosMax) around `axis`
    // (assumed unit length). Same distribution as the earlier Quaternion.FromToRotation version,
    // but uses a closed-form rotation that the FPGA evaluates with one reciprocal.
    public static RayVector3 PerturbDirection(RayVector3 axis, float oneMinusCosMax, uint cosRandom, uint phiRandom)
    {
        // cos(theta) uniform in [cos(max), 1]; sin(theta) from h = 1 - cos(theta) keeps tiny
        // cones accurate: sin^2 = h * (2 - h)
        float r = (cosRandom >> 16) / 65536f;
        float h = r * oneMinusCosMax;
        float cosTheta = 1f - h;
        float sinTheta = (float)Math.Sqrt(Math.Max(0f, h * (2f - h)));

        int phiIndex = (int)(phiRandom >> (32 - PhiBits));
        double phi = 2.0 * Math.PI * phiIndex / (1 << PhiBits);
        float lx = sinTheta * (float)Math.Cos(phi);
        float ly = cosTheta;
        float lz = sinTheta * (float)Math.Sin(phi);

        // Rotation taking +y to m: R = I + [v]x + [v]x^2 / (1 + m.y), v = y x m.
        // For axes in the lower hemisphere rotate to -axis and negate (cone is symmetric),
        // so 1 + m.y stays in [1, 2].
        bool flip = axis.y < 0f;
        RayVector3 m = flip ? RtVec.Scale(axis, -1f) : axis;
        float k = 1f / (1f + m.y);
        float a = k * m.x * m.x;
        float b = k * m.z * m.z;
        float c = k * m.x * m.z;

        var result = new RayVector3(
            (1f - a) * lx + m.x * ly - c * lz,
            -m.x * lx + m.y * ly - m.z * lz,
            -c * lx + m.z * ly + (1f - b) * lz);
        return flip ? RtVec.Scale(result, -1f) : result;
    }
}
