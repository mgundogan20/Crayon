using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using UnityEngine;

/// <summary>
/// Bit-exact C# model of the FPGA pipeline with closest-hit BVH traversal:
///   bvh_trav (aabb_test + intersect + culling) -> shade -> hardware PerturbDirection,
/// used to verify the FPGA's output. It follows FakePGA.BounceBVH / IntersectTriangle /
/// MakeHit and BVH.ClosestHit / SafeInv / BoxRayIntersect operation for operation.
///
/// Every operation goes through F.Mul/Add/Sub/Div with an explicit (float)
/// cast, because C# only guarantees single-precision rounding on an explicit
/// cast; this keeps the result identical to the IEEE single cores on any
/// runtime (Mono, IL2CPP, .NET).
///
/// Known, intentional differences from FakePGA.BounceBVH():
///  * PerturbDirection uses the hardware algorithm (xorshift32 + LUT + orthonormal
///    basis) with the per-material cone constants K, C of FpgaScene. Same
///    distribution, but only this version can be reproduced bit-for-bit.
///  * RNG order: per bounce, one draw pair per live ray in ray-index order
///    (rays finish out of order in hardware, so the draw is taken when the ray
///    enters the traversal, not when it is shaded).
///  * BVH.ClosestHit throws past 64 stack entries; the FPGA sets its overrun LED instead.
///  * A ray is "dead" (skipped, like 'ray_col == Vector3.zero') only when all three
///    components are exactly 0; Unity's == is approximate (|a-b|^2 < 1e-10).
/// Not modelled: the Xilinx cores flush denormals to zero (never seen with
/// normal scene scales).
/// </summary>
public static class FpgaReference
{
    // ---------------------------------------------------------------- float32 ops
    [StructLayout(LayoutKind.Explicit)]
    struct FU { [FieldOffset(0)] public float f; [FieldOffset(0)] public uint u; }

    public static uint Bits(float f) { FU x = new FU(); x.f = f; return x.u; }
    public static float FromBits(uint u) { FU x = new FU(); x.u = u; return x.f; }

    [MethodImpl(MethodImplOptions.NoInlining)] public static float Mul(float a, float b) { return (float)(a * b); }
    [MethodImpl(MethodImplOptions.NoInlining)] public static float Add(float a, float b) { return (float)(a + b); }
    [MethodImpl(MethodImplOptions.NoInlining)] public static float Sub(float a, float b) { return (float)(a - b); }
    [MethodImpl(MethodImplOptions.NoInlining)] public static float Div(float a, float b) { return (float)(a / b); }
    // double sqrt rounded once to float == correctly rounded float sqrt
    public static float Sqrt(float a) { return (float)Math.Sqrt((double)a); }
    static float Neg(float a) { return FromBits(Bits(a) ^ 0x80000000u); }

    struct V3
    {
        public float x, y, z;
        public V3(float x, float y, float z) { this.x = x; this.y = y; this.z = z; }
        public float this[int i] { get { return i == 0 ? x : (i == 1 ? y : z); } }
        public Vector3 ToVector3() { return new Vector3(x, y, z); }
    }
    static V3 W3(uint[] w, int o) { return new V3(FromBits(w[o]), FromBits(w[o + 1]), FromBits(w[o + 2])); }
    static V3 Of(Vector3 v) { return new V3(v.x, v.y, v.z); }

    static V3 Cross(V3 a, V3 b)
    {
        return new V3(Sub(Mul(a.y, b.z), Mul(a.z, b.y)),
                      Sub(Mul(a.z, b.x), Mul(a.x, b.z)),
                      Sub(Mul(a.x, b.y), Mul(a.y, b.x)));
    }
    static float Dot(V3 a, V3 b) { return Add(Add(Mul(a.x, b.x), Mul(a.y, b.y)), Mul(a.z, b.z)); }
    static V3 Sub(V3 a, V3 b) { return new V3(Sub(a.x, b.x), Sub(a.y, b.y), Sub(a.z, b.z)); }
    static V3 Add(V3 a, V3 b) { return new V3(Add(a.x, b.x), Add(a.y, b.y), Add(a.z, b.z)); }
    static V3 Mul(V3 a, V3 b) { return new V3(Mul(a.x, b.x), Mul(a.y, b.y), Mul(a.z, b.z)); }
    static V3 Scale(V3 a, float s) { return new V3(Mul(a.x, s), Mul(a.y, s), Mul(a.z, s)); }

    const float EPSILON = 1e-7f;

    // ---------------------------------------------------------------- intersect
    /// <summary>FakePGA.IntersectTriangle: t (and u, v); -1 on a miss.</summary>
    static float Intersect(V3 V0, V3 E1, V3 E2, V3 O, V3 D, out float u, out float v)
    {
        u = 0f; v = 0f;
        V3 P = Cross(D, E2);
        float det = Dot(E1, P);
        if (det > -EPSILON && det < EPSILON) return -1f;
        float invDet = Div(1.0f, det);
        V3 T = Sub(O, V0);
        u = Mul(Dot(T, P), invDet);
        if (u < 0.0f || u > 1.0f) return -1f;
        V3 Q = Cross(T, E1);
        v = Mul(Dot(D, Q), invDet);
        if (v < 0.0f || Add(u, v) > 1.0f) return -1f;
        return Mul(Dot(E2, Q), invDet);
    }

    // ---------------------------------------------------------------- BVH.ClosestHit
    /// <summary>BVH.SafeInv</summary>
    static float SafeInv(float d)
    {
        if (d > -1e-8f && d < 1e-8f) return d < 0f ? -1e30f : 1e30f;
        return Div(1f, d);
    }

    /// <summary>BVH.BoxRayIntersect (unrolled slab test with tMax and entry distance).</summary>
    static bool BoxHit(FpgaScene sc, int node, V3 o, V3 inv, float tMax, out float tEntry)
    {
        int w = node * FpgaScene.NodeWords;
        V3 mn = W3(sc.nodeWords, w), mx = W3(sc.nodeWords, w + 3);
        float tx0 = Mul(Sub(mn.x, o.x), inv.x), tx1 = Mul(Sub(mx.x, o.x), inv.x);
        float ty0 = Mul(Sub(mn.y, o.y), inv.y), ty1 = Mul(Sub(mx.y, o.y), inv.y);
        float tz0 = Mul(Sub(mn.z, o.z), inv.z), tz1 = Mul(Sub(mx.z, o.z), inv.z);
        float xn = tx0 < tx1 ? tx0 : tx1, xf = tx0 < tx1 ? tx1 : tx0;
        float yn = ty0 < ty1 ? ty0 : ty1, yf = ty0 < ty1 ? ty1 : ty0;
        float zn = tz0 < tz1 ? tz0 : tz1, zf = tz0 < tz1 ? tz1 : tz0;
        float tNear = xn > yn ? xn : yn; tNear = tNear > zn ? tNear : zn; tNear = tNear > 0f ? tNear : 0f;
        float tFar = xf < yf ? xf : yf; tFar = tFar < zf ? tFar : zf; tFar = tFar < tMax ? tFar : tMax;
        tEntry = tNear;
        return tNear <= tFar;
    }

    public struct ClosestHitInfo { public float t, u, v; public int tri; }   // tri = -1: nothing taken

    const int STACK_SIZE = 64;   // BVH.STACK_SIZE = bvh_trav stack depth

    /// <summary>BVH.ClosestHit with best.distance = 1e10f on entry.</summary>
    public static ClosestHitInfo ClosestHit(FpgaScene sc, Vector3 origin, Vector3 direction)
    {
        return ClosestHit(sc, Of(origin), Of(direction));
    }

    static ClosestHitInfo ClosestHit(FpgaScene sc, V3 o, V3 d)
    {
        ClosestHitInfo r = new ClosestHitInfo { t = 1e10f, u = 0f, v = 0f, tri = -1 };
        if (sc.nodeCount == 0) return r;
        V3 inv = new V3(SafeInv(d.x), SafeInv(d.y), SafeInv(d.z));
        int[] stack = new int[STACK_SIZE]; float[] stackT = new float[STACK_SIZE]; int sp = 0;
        int root = sc.nodeCount - 1;
        float tRoot;
        if (!BoxHit(sc, root, o, inv, r.t, out tRoot)) return r;
        stack[sp] = root; stackT[sp] = tRoot; sp++;
        while (sp > 0)
        {
            sp--;
            if (stackT[sp] > r.t) continue;                              // cull
            uint link = sc.nodeWords[stack[sp] * FpgaScene.NodeWords + 6];
            if ((link & FpgaScene.LeafFlag) != 0)
            {
                int k = (int)(link & 0xFFFF), w = k * FpgaScene.TriWords;
                float u, v;
                float t = Intersect(W3(sc.triWords, w), W3(sc.triWords, w + 3), W3(sc.triWords, w + 6), o, d, out u, out v);
                if (t > EPSILON && t < r.t) { r.t = t; r.u = u; r.v = v; r.tri = k; }
                continue;
            }
            int left = (int)(link & 0xFFFF), right = (int)(link >> 16);
            float tL, tR;
            bool hitL = BoxHit(sc, left, o, inv, r.t, out tL);
            bool hitR = BoxHit(sc, right, o, inv, r.t, out tR);
            if (hitL && hitR)
            {
                if (tL <= tR) { stack[sp] = right; stackT[sp] = tR; sp++; stack[sp] = left; stackT[sp] = tL; sp++; }
                else { stack[sp] = left; stackT[sp] = tL; sp++; stack[sp] = right; stackT[sp] = tR; sp++; }
            }
            else if (hitL) { stack[sp] = left; stackT[sp] = tL; sp++; }
            else if (hitR) { stack[sp] = right; stackT[sp] = tR; sp++; }
        }
        return r;
    }

    // ---------------------------------------------------------------- RNG + perturb
    public static uint XorShift(uint s)
    {
        s ^= s << 13; s ^= s >> 17; s ^= s << 5; return s;
    }

    static readonly float K_NARROW = FromBits(0x35000000u);   // 1 - cos(0.001f)   (primary jitter)
    static readonly float C_NARROW = FromBits(0x3F7FFFF0u);   // cos(0.001f) - K

    /// <summary>Hardware PerturbDirection(n, maxAngle), cone given as K, C. n is assumed to be unit length.</summary>
    static V3 PerturbHW(V3 n, uint r1, uint r2, float K_CT, float C_CT)
    {
        V3 i1, i2; return PerturbHW(n, r1, r2, K_CT, C_CT, out i1, out i2);
    }

    /// <summary>Same, plus the internals the FPGA exposes with flags bit4: dbgO = (cosT, sinT, f), dbgC = (p, q, a).</summary>
    static V3 PerturbHW(V3 n, uint r1, uint r2, float K_CT, float C_CT, out V3 dbgO, out V3 dbgC)
    {
        float f = FromBits(0x3F800000u | (r1 >> 9));                  // [1,2)
        float ct = Add(Mul(f, K_CT), C_CT);                           // cosTheta
        float st = Sqrt(Sub(1.0f, Mul(ct, ct)));                      // sinTheta
        uint idx = r2 >> 22;
        float p = Mul(st, FromBits(FpgaPerturbLUT.CosBits[idx]));
        float q = Mul(st, FromBits(FpgaPerturbLUT.SinBits[idx]));

        // branch-free orthonormal basis (Duff et al. 2017)
        bool neg = (Bits(n.z) & 0x80000000u) != 0;
        float sg = neg ? -1.0f : 1.0f;
        float a = Div(-1.0f, Add(sg, n.z));
        float b = Mul(Mul(n.x, n.y), a);
        float xxa = Mul(Mul(n.x, n.x), a);
        float yya = Mul(Mul(n.y, n.y), a);
        V3 T = new V3(Add(1.0f, neg ? Neg(xxa) : xxa), neg ? Neg(b) : b, neg ? n.x : Neg(n.x));
        V3 B = new V3(b, Add(sg, yya), Neg(n.y));
        dbgO = new V3(ct, st, f); dbgC = new V3(p, q, a);

        return new V3(Add(Add(Mul(T.x, p), Mul(n.x, ct)), Mul(B.x, q)),
                      Add(Add(Mul(T.y, p), Mul(n.y, ct)), Mul(B.y, q)),
                      Add(Add(Mul(T.z, p), Mul(n.z, ct)), Mul(B.z, q)));
    }

    // ---------------------------------------------------------------- one bounce of one ray
    static void Bounce(FpgaScene sc, ref V3 O, ref V3 D, ref V3 RC, ref V3 AC, bool perturb, uint r1, uint r2)
    {
        ClosestHitInfo h = ClosestHit(sc, O, D);
        float best = h.t, bu = h.u, bv = h.v;
        int bi = h.tri < 0 ? 0 : h.tri;
        bool found = best < 1e9f;

        // MakeHit sets the material whenever a triangle was taken; otherwise material 0 (background)
        int tw = bi * FpgaScene.TriWords;
        int mat = h.tri >= 0 ? (int)sc.triWords[tw + 21] : 0;
        int mw = mat * FpgaScene.MatWords;
        V3 dif = W3(sc.matWords, mw), em = W3(sc.matWords, mw + 3);
        AC = Add(AC, Mul(RC, em));
        RC = Mul(RC, dif);
        if (!found) return;

        // origin = position + surface_normal*1e-4f (OFS precomputed by FpgaScene)
        O = Add(Add(O, Scale(D, best)), W3(sc.triWords, tw + 18));
        // shading normal = ((1-u-v)*N0 + u*N1 + v*N2).normalized
        float wgt = Sub(Sub(1f, bu), bv);
        V3 sn = Add(Add(Scale(W3(sc.triWords, tw + 9), wgt), Scale(W3(sc.triWords, tw + 12), bu)),
                    Scale(W3(sc.triWords, tw + 15), bv));
        float mag = Sqrt(Dot(sn, sn));
        sn = mag > 1e-5f ? new V3(Div(sn.x, mag), Div(sn.y, mag), Div(sn.z, mag)) : new V3(0f, 0f, 0f);
        // direction -= shading_normal * 2 * Dot(direction, shading_normal)
        float dd = Dot(D, sn);
        V3 dir = Sub(D, Scale(new V3(Mul(sn.x, 2f), Mul(sn.y, 2f), Mul(sn.z, 2f)), dd));
        if (perturb) dir = PerturbHW(dir, r1, r2, FromBits(sc.matWords[mw + 6]), FromBits(sc.matWords[mw + 7]));
        D = dir;
    }

    /// <summary>All bounces for one batch of rays (what the FPGA does between GEN and SEND).</summary>
    static void TraceBatch(FpgaScene sc, V3[] O, V3[] D, V3[] RC, V3[] AC, int n, int bounces, bool perturb, ref uint state)
    {
        for (int bnc = 0; bnc < bounces; bnc++)
        {
            for (int r = 0; r < n; r++)
            {
                if (RC[r].x == 0f && RC[r].y == 0f && RC[r].z == 0f) continue;   // dead ray: skipped, no draw
                uint r1 = XorShift(state), r2 = XorShift(r1);                     // one draw per live ray
                state = r2;
                Bounce(sc, ref O[r], ref D[r], ref RC[r], ref AC[r], perturb, r1, r2);
            }
        }
    }

    // ---------------------------------------------------------------- ray-packet frame
    /// <summary>
    /// Frame with rays sent from the PC (ray packet): 'bounces' bounces over 'rays'
    /// in the order sent. ray_col / accum_col are reset to 1 / 0 like on the FPGA.
    /// </summary>
    public static void TraceFrame(FpgaScene sc, RTRay[] rays, int bounces, bool perturb, uint seed)
    {
        int n = rays.Length;
        V3[] O = new V3[n], D = new V3[n], RC = new V3[n], AC = new V3[n];
        for (int r = 0; r < n; r++)
        {
            O[r] = Of(rays[r].origin); D[r] = Of(rays[r].direction);
            RC[r] = new V3(1f, 1f, 1f); AC[r] = new V3(0f, 0f, 0f);
        }
        uint state = seed == 0 ? 1u : seed;
        TraceBatch(sc, O, D, RC, AC, n, bounces, perturb, ref state);
        for (int r = 0; r < n; r++)
        {
            rays[r].origin = O[r].ToVector3(); rays[r].direction = D[r].ToVector3();
            rays[r].ray_col = RC[r].ToVector3(); rays[r].accum_col = AC[r].ToVector3();
        }
    }

    // ---------------------------------------------------------------- camera frame
    public struct CameraSetup
    {
        public Vector3 position, forward, right, up;
        public float fov;          // angle per pixel: (PI * fieldOfView/180) / Y_res, as in GeneratePrimaries
        public int xRes, yRes;
    }

    /// <summary>
    /// Frame with rays generated on the FPGA (camera packet). Primary directions are
    /// computed exactly like FakePGA.GeneratePrimaries():
    ///   d = ((x - X/2)*fov * right + (y - Y/2)*fov * up) + forward ; d /= |d|
    /// then jittered with the hardware PerturbDirection(d, 0.001f).
    /// Pixels are processed x-major in batches of 'batchSize' (= FPGA MAX_RAYS).
    /// Returns accum_col per pixel, index x*yRes + y. Only the first 'maxBatches'
    /// batches are computed (the rest of the array stays zero) -- the RNG stream does
    /// depend on the results (dead rays don't draw), so only a prefix can be checked.
    /// </summary>
    public static Vector3[] TraceCameraFrame(FpgaScene sc, CameraSetup cam, int bounces, bool perturb,
                                             bool jitter, uint seed, int batchSize, int maxBatches = int.MaxValue,
                                             int debugField = 0, bool debugPerturb = false)
    {
        int total = cam.xRes * cam.yRes;
        Vector3[] result = new Vector3[total];
        V3 right = Of(cam.right), up = Of(cam.up), fwd = Of(cam.forward), pos = Of(cam.position);

        V3[] O = new V3[batchSize], D = new V3[batchSize], RC = new V3[batchSize], AC = new V3[batchSize];
        uint state = seed == 0 ? 1u : seed;
        int batch = 0;
        for (int start = 0; start < total && batch < maxBatches; start += batchSize, batch++)
        {
            int n = Math.Min(batchSize, total - start);
            for (int r = 0; r < n; r++)
            {
                int g = start + r, x = g / cam.yRes, y = g % cam.yRes;
                float dx = Mul((float)(x - cam.xRes / 2), cam.fov);
                float dy = Mul((float)(y - cam.yRes / 2), cam.fov);
                V3 d = Add(Add(Scale(right, dx), Scale(up, dy)), fwd);
                float mag = Sqrt(Dot(d, d));
                d = new V3(Div(d.x, mag), Div(d.y, mag), Div(d.z, mag));

                uint r1 = XorShift(state), r2 = XorShift(r1);
                state = r2;
                V3 dO, dC;   // the cores run whether or not jitter is enabled
                V3 dj = PerturbHW(d, r1, r2, K_NARROW, C_NARROW, out dO, out dC);
                if (jitter) d = dj;

                O[r] = pos; D[r] = d; RC[r] = new V3(1f, 1f, 1f); AC[r] = new V3(0f, 0f, 0f);
                if (debugPerturb) { O[r] = dO; RC[r] = dC; }   // flags bit4 (use with 0 bounces)
            }
            TraceBatch(sc, O, D, RC, AC, n, bounces, perturb, ref state);
            for (int r = 0; r < n; r++)   // debugField: 0 accum_col, 1 ray_col, 2 direction, 3 origin
                result[start + r] = (debugField == 1 ? RC[r] : debugField == 2 ? D[r] : debugField == 3 ? O[r] : AC[r]).ToVector3();
        }
        return result;
    }
}
