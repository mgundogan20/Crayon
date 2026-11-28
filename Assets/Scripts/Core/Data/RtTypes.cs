// Unity-independent scene and ray types shared by FakePGA (in Unity) and the dotnet
// reference tools under FPGA/testcases. Keep this file free of UnityEngine.
using System;

public struct RtTriangle
{
    public int material;
    public RayVector3 v0;
    public RayVector3 e1;
    public RayVector3 e2;
    // Unit vertex normals of v0, v0+e1, v0+e2, interpolated with (1-u-v, u, v)
    public RayVector3 n0;
    public RayVector3 n1;
    public RayVector3 n2;
}

public struct RtMaterial
{
    public RayVector3 diffuse;
    public RayVector3 emission;
    public byte smoothness;

    public bool IsEmissive => emission.x != 0f || emission.y != 0f || emission.z != 0f;
}

public struct RtNode
{
    public int left;   // -1 for a leaf
    public int right;  // -1 for a leaf
    public int id;     // triangle index for a leaf, own node index otherwise
    public uint morton;
    public RayVector3 min;
    public RayVector3 max;

    public bool IsLeaf => left == -1 && right == -1;
}

public struct RtCamera
{
    public RayVector3 origin;
    public RayVector3 forward;
    public RayVector3 right;
    public RayVector3 up;
    public float fovDegrees;
    public int xRes;
    public int yRes;

    // Angle between neighbouring primary rays, as computed by FakePGA.GeneratePrimaries
    public float Delta => (float)Math.PI * fovDegrees / 180f / yRes;
}

public struct RtRayState
{
    public RayVector3 origin;
    public RayVector3 direction;
    public RayVector3 rayColor;    // throughput
    public RayVector3 accumColor;  // radiance gathered so far
}

public struct RtHit
{
    public float distance;
    public RayVector3 position;
    public RayVector3 surfaceNormal;  // geometric (face) normal
    public RayVector3 shadingNormal;  // interpolated vertex normal
    public int material;
}

public sealed class RtScene
{
    public RtTriangle[] triangles = new RtTriangle[0];
    public RtNode[] nodes = new RtNode[0];
    public RtMaterial[] materials = new RtMaterial[0];
    public int[] lights = new int[0];

    // Emissive, non-background triangles, in triangle order (as FakePGA.Start builds them)
    public static int[] FindLights(RtTriangle[] triangles, RtMaterial[] materials)
    {
        var lights = new System.Collections.Generic.List<int>();
        for (int i = 0; i < triangles.Length; i++)
        {
            int m = triangles[i].material;
            if (m != 0 && materials[m].IsEmissive) lights.Add(i);
        }
        return lights.ToArray();
    }
}

public static class RtVec
{
    public static readonly RayVector3 Zero = new RayVector3(0f, 0f, 0f);
    public static readonly RayVector3 One = new RayVector3(1f, 1f, 1f);

    public static RayVector3 Add(RayVector3 a, RayVector3 b) => new RayVector3(a.x + b.x, a.y + b.y, a.z + b.z);
    public static RayVector3 Sub(RayVector3 a, RayVector3 b) => new RayVector3(a.x - b.x, a.y - b.y, a.z - b.z);
    public static RayVector3 Scale(RayVector3 a, float s) => new RayVector3(a.x * s, a.y * s, a.z * s);
    public static RayVector3 Mul(RayVector3 a, RayVector3 b) => new RayVector3(a.x * b.x, a.y * b.y, a.z * b.z);
    public static float Dot(RayVector3 a, RayVector3 b) => a.x * b.x + a.y * b.y + a.z * b.z;
    public static RayVector3 Cross(RayVector3 a, RayVector3 b) =>
        new RayVector3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
    public static float Length(RayVector3 a) => (float)Math.Sqrt(Dot(a, a));
    public static RayVector3 Normalize(RayVector3 a) => Scale(a, 1f / Length(a));
    public static RayVector3 Min(RayVector3 a, RayVector3 b) =>
        new RayVector3(Math.Min(a.x, b.x), Math.Min(a.y, b.y), Math.Min(a.z, b.z));
    public static RayVector3 Max(RayVector3 a, RayVector3 b) =>
        new RayVector3(Math.Max(a.x, b.x), Math.Max(a.y, b.y), Math.Max(a.z, b.z));
    public static bool IsZero(RayVector3 a) => a.x == 0f && a.y == 0f && a.z == 0f;
}
