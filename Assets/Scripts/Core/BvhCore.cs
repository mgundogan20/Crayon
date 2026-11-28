// Unity-independent BVH construction and closest-hit traversal, used by the BVH component and by
// the dotnet reference tools (so the FPGA receives exactly the tree FakePGA traverses).
// Keep this file free of UnityEngine.
using System;
using System.Collections.Generic;

public static class BvhCore
{
    // Max traversal stack depth. 64 covers any scene below 2^33 triangles.
    public const int StackSize = 64;

    // Morton codes are quantized inside this box (centre 0, size 10 on every axis)
    public const float SceneBoxMin = -5f;
    public const float SceneBoxSize = 10f;

    // Leaves are sorted by Morton code and split recursively (Karras-style). The root is the last
    // node; leaf ids index the triangle array.
    public static RtNode[] Build(RtTriangle[] triangles)
    {
        var tree = new List<RtNode>(Math.Max(1, 2 * triangles.Length - 1));
        if (triangles.Length == 0) return tree.ToArray();

        for (int i = 0; i < triangles.Length; i++)
        {
            RtTriangle tri = triangles[i];
            RayVector3 p1 = RtVec.Add(tri.v0, tri.e1);
            RayVector3 p2 = RtVec.Add(tri.v0, tri.e2);
            RtNode leaf;
            leaf.id = i;
            leaf.left = -1;
            leaf.right = -1;
            leaf.min = RtVec.Min(tri.v0, RtVec.Min(p1, p2));
            leaf.max = RtVec.Max(tri.v0, RtVec.Max(p1, p2));
            leaf.morton = FindMorton(leaf.min, leaf.max);
            tree.Add(leaf);
        }

        // Ties broken by triangle index so the tree does not depend on the sort implementation
        tree.Sort((a, b) => a.morton != b.morton ? a.morton.CompareTo(b.morton) : a.id.CompareTo(b.id));
        CreateSubTree(0, triangles.Length - 1, tree);
        return tree.ToArray();
    }

    static int CreateSubTree(int begin, int end, List<RtNode> tree)
    {
        if (end < begin)
            throw new ArgumentException("End smaller than begin for morton sublist");
        if (begin == end)
            return begin;

        int split = FindMortonSplit(tree, begin, end);
        RtNode parent;
        parent.left = CreateSubTree(begin, split, tree);
        parent.right = CreateSubTree(split + 1, end, tree);
        parent.min = RtVec.Min(tree[parent.left].min, tree[parent.right].min);
        parent.max = RtVec.Max(tree[parent.left].max, tree[parent.right].max);
        parent.morton = FindMorton(parent.min, parent.max);
        parent.id = tree.Count;
        tree.Add(parent);
        return parent.id;
    }

    // https://developer.nvidia.com/blog/thinking-parallel-part-iii-tree-construction-gpu/
    static int FindMortonSplit(List<RtNode> sorted, int first, int last)
    {
        uint firstCode = sorted[first].morton;
        uint lastCode = sorted[last].morton;
        if (firstCode == lastCode)
            return (first + last) >> 1;

        int commonPrefix = Clz(firstCode ^ lastCode);
        int split = first;
        int step = last - first;
        do
        {
            step = (step + 1) >> 1;
            int newSplit = split + step;
            if (newSplit < last)
            {
                int splitPrefix = Clz(firstCode ^ sorted[newSplit].morton);
                if (splitPrefix > commonPrefix)
                    split = newSplit;
            }
        }
        while (step > 1);
        return split;
    }

    static int Clz(uint x)
    {
        if (x == 0) return 32;
        int n = 0;
        if (x <= 0x0000FFFFu) { n += 16; x <<= 16; }
        if (x <= 0x00FFFFFFu) { n += 8; x <<= 8; }
        if (x <= 0x0FFFFFFFu) { n += 4; x <<= 4; }
        if (x <= 0x3FFFFFFFu) { n += 2; x <<= 2; }
        if (x <= 0x7FFFFFFFu) { n += 1; }
        return n;
    }

    static uint Quantize(float normalized)
    {
        // Clamped on both sides: casting a negative float to uint is implementation-defined
        float scaled = Math.Min(normalized * 1024f, 1023f);
        return scaled <= 0f ? 0u : (uint)scaled;
    }

    public static uint FindMorton(RayVector3 min, RayVector3 max)
    {
        uint x = Quantize(((min.x + max.x) * 0.5f - SceneBoxMin) / SceneBoxSize);
        uint y = Quantize(((min.y + max.y) * 0.5f - SceneBoxMin) / SceneBoxSize);
        uint z = Quantize(((min.z + max.z) * 0.5f - SceneBoxMin) / SceneBoxSize);
        return (ExpandBits(z) << 2) | (ExpandBits(y) << 1) | ExpandBits(x);
    }

    static uint ExpandBits(uint v)
    {
        unchecked
        {
            v = (v * 0x00010001u) & 0xFF0000FFu;
            v = (v * 0x00000101u) & 0x0F00F00Fu;
            v = (v * 0x00000011u) & 0xC30C30C3u;
            v = (v * 0x00000005u) & 0x49249249u;
        }
        return v;
    }

    // Closest-hit traversal: intersects triangles at the leaves and keeps the nearest hit. A box
    // is skipped when its entry distance is beyond the closest hit so far, and the nearer child is
    // visited first. bestT is the incoming maximum distance and is lowered on every closer hit.
    // Returns the hit triangle index, or -1 when nothing closer than the incoming bestT was hit.
    public static int ClosestHit(RtNode[] nodes, RtTriangle[] tris, RayVector3 o, RayVector3 d,
                                 ref float bestT, out float bestU, out float bestV)
    {
        int boxTests = 0, triangleTests = 0;
        return ClosestHit(nodes, tris, o, d, ref bestT, out bestU, out bestV, ref boxTests, ref triangleTests);
    }

    // Same traversal, also counting slab tests and triangle tests (for cost visualisation)
    public static int ClosestHit(RtNode[] nodes, RtTriangle[] tris, RayVector3 o, RayVector3 d,
                                 ref float bestT, out float bestU, out float bestV,
                                 ref int boxTests, ref int triangleTests)
    {
        bestU = 0f;
        bestV = 0f;
        int bestTri = -1;
        if (nodes.Length == 0) return bestTri;

        // Per-ray constants for the slab test, computed once instead of per node and axis
        RayVector3 inv = new RayVector3(AabbRayMath.SafeInverse(d.x),
                                        AabbRayMath.SafeInverse(d.y),
                                        AabbRayMath.SafeInverse(d.z));

        Span<int> stack = stackalloc int[StackSize];
        Span<float> stackT = stackalloc float[StackSize];
        int sp = 0;

        int root = nodes.Length - 1;
        boxTests++;
        if (!AabbRayMath.Intersect(nodes[root].min, nodes[root].max, o, inv, bestT, out float tRoot)) return bestTri;
        stack[sp] = root; stackT[sp] = tRoot; sp++;

        while (sp > 0)
        {
            sp--;
            if (stackT[sp] > bestT) continue;

            ref readonly RtNode n = ref nodes[stack[sp]];
            if (n.IsLeaf)
            {
                ref readonly RtTriangle tri = ref tris[n.id];
                triangleTests++;
                bool triangleHit = MollerTrumboreMath.Intersect(tri.v0, tri.e1, tri.e2, o, d,
                                                                out float t, out float u, out float v);
                ClosestHitMath.TryUpdate(triangleHit, t, u, v, n.id, ref bestT, ref bestU, ref bestV, ref bestTri);
                continue;
            }

            boxTests += 2;
            bool hitL = AabbRayMath.Intersect(nodes[n.left].min, nodes[n.left].max, o, inv, bestT, out float tL);
            bool hitR = AabbRayMath.Intersect(nodes[n.right].min, nodes[n.right].max, o, inv, bestT, out float tR);

            // Push the far child first so the near child is popped next
            if (hitL && hitR)
            {
                if (tL <= tR)
                {
                    stack[sp] = n.right; stackT[sp] = tR; sp++;
                    stack[sp] = n.left; stackT[sp] = tL; sp++;
                }
                else
                {
                    stack[sp] = n.left; stackT[sp] = tL; sp++;
                    stack[sp] = n.right; stackT[sp] = tR; sp++;
                }
            }
            else if (hitL) { stack[sp] = n.left; stackT[sp] = tL; sp++; }
            else if (hitR) { stack[sp] = n.right; stackT[sp] = tR; sp++; }
        }
        return bestTri;
    }

    // Builds the full hit record for the closest triangle from its t, u, v (FakePGA.MakeHit)
    public static RtHit MakeHit(in RtTriangle tri, RayVector3 origin, RayVector3 direction, float t, float u, float v)
    {
        RtHit hit;
        hit.distance = t;
        hit.position = RtVec.Add(origin, RtVec.Scale(direction, t));
        hit.surfaceNormal = RtVec.Normalize(RtVec.Cross(tri.e1, tri.e2));
        RayVector3 shading = RtVec.Add(RtVec.Add(RtVec.Scale(tri.n0, 1f - u - v), RtVec.Scale(tri.n1, u)),
                                       RtVec.Scale(tri.n2, v));
        hit.shadingNormal = RtVec.Normalize(shading);
        hit.material = tri.material;
        return hit;
    }
}
