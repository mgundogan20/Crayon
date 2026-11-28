using System;
using System.Collections.Generic;
using UnityEngine;

/// <summary>
/// Everything the FPGA needs about the (static) scene, as the 32-bit words of the
/// material, triangle and BVH packets. Built once from FakePGA.all_tri,
/// RTObject.materials and BVH.Nodes; FpgaReference reads the same words, so the
/// hardware and the reference always see identical data.
///
/// Triangle (22 words): V0, E1, E2, N0, N1, N2, OFS, material id
///   OFS = (Cross(E1,E2) / |Cross(E1,E2)|) * 1e-4f -- the per-triangle constant of
///   BounceBVH's "position + surface_normal*1e-4f", precomputed here with the exact
///   float operations of FakePGA.MakeHit, so the FPGA needs no cross product.
/// Material (8 words): diffuse, emission, K, C with
///   maxAngle = (PI/256f) * (0xFF - smoothness)  (as in BounceBVH)
///   K = 1 - cos(maxAngle), C = cos(maxAngle) - K  (perturb.v: cosTheta = f*K + C, f in [1,2))
/// BVH node (7 words): min, max, link -- in BVH's own order (root = last node)
///   link = left | right << 16 for an inner node, 0x80000000 | triangle for a leaf.
///   min/max are the node's aabbox, sent as is (BVH.BoxRayIntersect uses them directly).
/// </summary>
public class FpgaScene
{
    public const int MaxTriangles = 128;   // rt_core MAX_TRIANGLES
    public const int MaxNodes = 255;       // 2*MaxTriangles-1, packet_parser MAX_NODES
    public const int MaxMaterials = 16;    // packet_parser MAX_MATERIALS
    public const int TriWords = 22, NodeWords = 7, MatWords = 8;
    public const uint LeafFlag = 0x80000000u;

    public int triCount, nodeCount, matCount;
    public uint[] triWords, nodeWords, matWords;

    static float Mul(float a, float b) { return FpgaReference.Mul(a, b); }
    static float Add(float a, float b) { return FpgaReference.Add(a, b); }
    static float Sub(float a, float b) { return FpgaReference.Sub(a, b); }
    static float Div(float a, float b) { return FpgaReference.Div(a, b); }
    static uint B(float f) { return FpgaReference.Bits(f); }

    public static FpgaScene Build(IReadOnlyList<Triangle> tris, List<Mat> mats, IReadOnlyList<BVH.Node> tree)
    {
        if (tris.Count > MaxTriangles)
            throw new ArgumentException($"The FPGA supports at most {MaxTriangles} triangles (got {tris.Count}).");
        if (mats.Count == 0 || mats.Count > MaxMaterials)
            throw new ArgumentException($"The FPGA supports 1..{MaxMaterials} materials (got {mats.Count}).");
        if (tree.Count > MaxNodes)
            throw new ArgumentException($"The FPGA supports at most {MaxNodes} BVH nodes (got {tree.Count}).");

        FpgaScene sc = new FpgaScene();

        // ---- materials
        sc.matCount = mats.Count;
        sc.matWords = new uint[mats.Count * MatWords];
        for (int m = 0; m < mats.Count; m++)
        {
            float angle = (Mathf.PI / 256f) * (0xFF - mats[m].smoothness);   // same expression as BounceBVH
            float c = Mathf.Cos(angle);
            float k = Sub(1f, c);
            float cc = Sub(c, k);
            Vector3 d = mats[m].diffuseColor, e = mats[m].emissionColor;
            uint[] w = { B(d.x), B(d.y), B(d.z), B(e.x), B(e.y), B(e.z), B(k), B(cc) };
            Array.Copy(w, 0, sc.matWords, m * MatWords, MatWords);
        }

        // ---- triangles
        sc.triCount = tris.Count;
        sc.triWords = new uint[tris.Count * TriWords];
        for (int i = 0; i < tris.Count; i++)
        {
            Triangle t = tris[i];
            if (t.material_id < 0 || t.material_id >= mats.Count)
                throw new ArgumentException($"Triangle {i} uses material {t.material_id}, only {mats.Count} are sent.");
            // surface_normal = Cross(E1, E2); surface_normal /= surface_normal.magnitude; * 1e-4f
            float nx = Sub(Mul(t.E1.y, t.E2.z), Mul(t.E1.z, t.E2.y));
            float ny = Sub(Mul(t.E1.z, t.E2.x), Mul(t.E1.x, t.E2.z));
            float nz = Sub(Mul(t.E1.x, t.E2.y), Mul(t.E1.y, t.E2.x));
            float mag = (float)Math.Sqrt(Add(Add(Mul(nx, nx), Mul(ny, ny)), Mul(nz, nz)));
            nx = Div(nx, mag); ny = Div(ny, mag); nz = Div(nz, mag);
            Vector3 ofs = new Vector3(Mul(nx, 1e-4f), Mul(ny, 1e-4f), Mul(nz, 1e-4f));
            Vector3[] v = { t.V0, t.E1, t.E2, t.N0, t.N1, t.N2, ofs };
            int o = i * TriWords;
            for (int k = 0; k < 7; k++)
            {
                sc.triWords[o + 3 * k] = B(v[k].x); sc.triWords[o + 3 * k + 1] = B(v[k].y); sc.triWords[o + 3 * k + 2] = B(v[k].z);
            }
            sc.triWords[o + 21] = (uint)t.material_id;
        }

        // ---- BVH: as built (root = last), children / triangle in the link word
        sc.nodeCount = tree.Count;
        sc.nodeWords = new uint[tree.Count * NodeWords];
        for (int i = 0; i < tree.Count; i++)
        {
            BVH.Node nd = tree[i];
            bool leaf = nd.left == -1 && nd.right == -1;
            uint link;
            if (leaf)
            {
                if (nd.id < 0 || nd.id >= tris.Count)
                    throw new ArgumentException($"BVH leaf points at triangle {nd.id}, only {tris.Count} are sent.");
                link = LeafFlag | (uint)nd.id;
            }
            else
            {
                if (nd.left < 0 || nd.left >= tree.Count || nd.right < 0 || nd.right >= tree.Count)
                    throw new ArgumentException($"BVH node {i} has a bad child.");
                link = (uint)nd.left | ((uint)nd.right << 16);
            }
            Vector3 mn = nd.aabbox.min, mx = nd.aabbox.max;
            uint[] w = { B(mn.x), B(mn.y), B(mn.z), B(mx.x), B(mx.y), B(mx.z), link };
            Array.Copy(w, 0, sc.nodeWords, i * NodeWords, NodeWords);
        }
        return sc;
    }
}
