using System.Collections.Generic;
using UnityEngine;

public struct RTRay
{
    public Vector3 origin;
    public Vector3 direction;
    public Vector3 ray_col;
    public Vector3 accum_col;
}

public struct Hit
{
    public float distance;
    public Vector3 position;
    public Vector3 surface_normal;   // geometric (face) normal
    public Vector3 shading_normal;   // interpolated vertex normal
    public int material_id;
}

public class FakePGA : MonoBehaviour
{

    // Lists to hold objects and primitives
    public List<RTObject> loadedMeshes = new List<RTObject>();
    public Triangle[] all_tri = new Triangle[0];

    // Primary ray settings
    public float fov;
    public int X_res;
    public int Y_res;

    public GameObject rtCam;

    // Wall-clock time of the last Frame() call, in milliseconds (read-only, shown in the Inspector)
    public float lastFrameMs;
    // Wall-clock time of the most recent GeneratePrimaries / BounceBVH call, in milliseconds
    public float lastPrimariesMs;
    public float lastBounceMs;
    public BVH bvh;

    public int num_bounces = 3;

    // FPGA settings: the BVH accelerator on the Nexys A7 does GeneratePrimaries + BounceBVH
    [Header("FPGA")]
    public bool useFpga = false;            // trace on the FPGA instead of BounceBVH
    public GameObject fpga_comm;            // object with the FpgaPolygonSender
    public bool fpgaJitter = true;          // primary-ray jitter (PerturbDirection 0.001f) on the FPGA
    public bool fpgaPerturb = true;         // material PerturbDirection after each bounce
    public uint fpgaSeed = 12345;           // RNG seed (incremented every frame)
    public bool verifyFpga = true;          // compare the FPGA result bit-for-bit with FpgaReference
    public int verifyBatches = 1;           // batches of FpgaPolygonSender.MaxRays rays checked
    public bool fpgaShowReference = false;  // debug: display FpgaReference's image instead of the FPGA's
    public string fpgaDumpFolder = "";      // debug: if set, the next frame's bytes are saved there (once)
    [Range(0, 3)] public int fpgaDebugField = 0;  // debug readback: 0 accum_col, 1 ray_col, 2 direction, 3 origin
    public bool fpgaDebugPerturb = false;   // debug: generated rays carry perturb internals (use 0 bounces, field 3 or 1)
    public bool fpgaDebugNarrowCone = false; // debug: every material gets the primary-jitter cone (K, C of 0.001 rad)
    private bool fpgaSceneNarrow = false;
    private uint frameCounter = 0;
    private FpgaScene fpgaScene;            // materials + triangles + flattened BVH, built once



    // Start is called once before the first execution of Update after the MonoBehaviour is created
    void Start()
    {
        // Find the tree in the scene
        bvh = Object.FindObjectsByType<BVH>(FindObjectsSortMode.None)[0];

        // Find all active instances of RTObject and populate the list
        RTObject[] foundScripts = Object.FindObjectsByType<RTObject>(FindObjectsSortMode.None);
        loadedMeshes.AddRange(foundScripts);

        // Hookup the camera with the tag "RTcam" to GeneratePrimaries
        rtCam = GameObject.FindWithTag("RTcam");
        if (rtCam == null)
        {
            Debug.LogError("FakePGA: no GameObject tagged RTcam found");
            return;
        }
        fov = rtCam.GetComponent<Camera>().fieldOfView;

        // Populate triangle array (BVH leaf ids index into it)
        List<Triangle> tris = new List<Triangle>();
        foreach (RTObject obj in loadedMeshes)
        {
            tris.AddRange(obj.mesh.triangles);
        }
        all_tri = tris.ToArray();
    }

    // Update is called once per frame: trace a frame as soon as the BVH is ready
    void Update()
    {
        if (rtCam == null || bvh == null || !bvh.IsBuilt) return;
        Frame();
    }

    void Frame()
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        if (useFpga)
        {
            RTRay[,] frays = new RTRay[X_res, Y_res];
            TraceCameraOnFpga(frays);
            RenderFrame(frays);
            lastFrameMs = (float)stopwatch.Elapsed.TotalMilliseconds;
            return;
        }
        RTRay[,] rays = GeneratePrimaries(rtCam, fov, X_res, Y_res);

        for (int i = 0; i < num_bounces; i++)
        {
            // DrawDebugRays(rays);
            BounceBVH(rays);
        }

        RenderFrame(rays);

        lastFrameMs = (float)stopwatch.Elapsed.TotalMilliseconds;
    }


    void BounceBVH(RTRay[,] rays)
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        const float EPSILON = 1e-7f;
        int width = rays.GetLength(0);
        int height = rays.GetLength(1);

        // Every ray of the frame is a separate work item; each (x, y) only writes its own rays[x, y]
        System.Threading.Tasks.Parallel.For(0, width * height, i => {
            int x = i / height;
            int y = i % height;
            {
                ref RTRay ray = ref rays[x, y];
                if (ray.ray_col == Vector3.zero) return;

                Hit first_hit;
                first_hit.surface_normal = new Vector3(0, 0, 0);
                first_hit.shading_normal = new Vector3(0, 0, 0);
                first_hit.material_id = 0; //material[0] Should be the background material
                first_hit.position = new Vector3(0, 0, 0);
                first_hit.distance = 1e10f;

                // Traversal tests triangles at the leaves and culls boxes beyond the closest hit
                bvh.ClosestHit(ray, all_tri, ref first_hit);

                // Update color
                ray.accum_col += Vector3.Scale(ray.ray_col, RTObject.materials[first_hit.material_id].emissionColor);
                ray.ray_col = Vector3.Scale(ray.ray_col, RTObject.materials[first_hit.material_id].diffuseColor);

                // Update ray
                if (first_hit.distance < 1e9f)
                {
                    ray.origin = first_hit.position + (first_hit.surface_normal * 1e-4f);
                    ray.direction -= first_hit.shading_normal * 2 * Vector3.Dot(ray.direction, first_hit.shading_normal);
                    ray.direction = PerturbDirection(ray.direction, (Mathf.PI / 256f) * (0xFF - RTObject.materials[first_hit.material_id].smoothness));
                }
            }
        });

        lastBounceMs = (float)stopwatch.Elapsed.TotalMilliseconds;
    }

    // ---------------------------------------------------------------- FPGA path
    // Same camera vectors / fov / pixel order as GeneratePrimaries(), all bounces of
    // BounceBVH() on the FPGA. Any resolution: the FPGA works in batches of MaxRays rays.
    void TraceCameraOnFpga(RTRay[,] rays)
    {
        if (fpgaScene == null || fpgaSceneNarrow != fpgaDebugNarrowCone)
        {
            fpgaScene = FpgaScene.Build(all_tri, RTObject.materials, bvh.Nodes);
            fpgaSceneNarrow = fpgaDebugNarrowCone;
            if (fpgaDebugNarrowCone)   // same K, C words as perturb.v K_N, C_N (FpgaReference reads them too)
                for (int m = 0; m < fpgaScene.matCount; m++)
                {
                    fpgaScene.matWords[m * FpgaScene.MatWords + 6] = 0x35000000u;
                    fpgaScene.matWords[m * FpgaScene.MatWords + 7] = 0x3F7FFFF0u;
                }
            CheckBvhTraversal();
        }
        FpgaReference.CameraSetup cam = new FpgaReference.CameraSetup
        {
            position = rtCam.transform.position,
            forward = rtCam.transform.forward,
            right = rtCam.transform.right,
            up = rtCam.transform.up,
            fov = (Mathf.PI * fov / 180) / Y_res,      // 'delta' of GeneratePrimaries
            xRes = X_res,
            yRes = Y_res
        };
        int total = X_res * Y_res;
        uint seed = fpgaSeed + frameCounter++;
        FpgaPolygonSender link = fpga_comm.GetComponent<FpgaPolygonSender>();

        var sw = System.Diagnostics.Stopwatch.StartNew();
        Vector3[] accum;
        try
        {
            link.Connect();
            link.SendScene(fpgaScene);
            link.SendCamera(cam, num_bounces, fpgaPerturb, fpgaJitter, seed, fpgaDebugField, fpgaDebugPerturb);   // starts the frame
            accum = link.ReceiveFrame(total);
        }
        catch (System.Exception e)
        {
            Debug.LogError("FPGA frame failed: " + e.Message);
            link.Disconnect();
            return;
        }
        Debug.Log($"FPGA frame: {X_res}x{Y_res} rays x {all_tri.Length} tris ({fpgaScene.nodeCount} BVH nodes) x {num_bounces} bounces in {sw.ElapsedMilliseconds} ms (incl. UART)");

        bool dump = !string.IsNullOrEmpty(fpgaDumpFolder);
        if ((verifyFpga && verifyBatches > 0) || fpgaShowReference || dump)
        {
            int batches = (fpgaShowReference || dump) ? int.MaxValue : verifyBatches;
            Vector3[] reference = FpgaReference.TraceCameraFrame(fpgaScene, cam, num_bounces, fpgaPerturb, fpgaJitter, seed,
                                                                 FpgaPolygonSender.MaxRays, batches, fpgaDebugField, fpgaDebugPerturb);
            int check = (int)System.Math.Min((long)total, (long)verifyBatches * FpgaPolygonSender.MaxRays), bad = 0;
            // classify: which side is black, and does the FPGA only produce red (x) light?
            int refOnly = 0, fpgaOnly = 0, bothLit = 0, bothBlackDiff = 0, fpgaLit = 0, fpgaRedOnly = 0, refLit = 0;
            for (int i = 0; i < check; i++)
            {
                Vector3 a = accum[i], r = reference[i];
                bool aLit = a.x != 0f || a.y != 0f || a.z != 0f, rLit = r.x != 0f || r.y != 0f || r.z != 0f;
                if (aLit) { fpgaLit++; if (a.y == 0f && a.z == 0f) fpgaRedOnly++; }
                if (rLit) refLit++;
                if (FpgaReference.Bits(a.x) != FpgaReference.Bits(r.x) ||
                    FpgaReference.Bits(a.y) != FpgaReference.Bits(r.y) ||
                    FpgaReference.Bits(a.z) != FpgaReference.Bits(r.z))
                {
                    if (rLit && !aLit) refOnly++; else if (aLit && !rLit) fpgaOnly++; else if (aLit) bothLit++; else bothBlackDiff++;
                    if (bad < 5)
                        Debug.LogWarning($"pixel {i} (x {i / Y_res}, y {i % Y_res}): FPGA {a.ToString("R")} != reference {r.ToString("R")}");
                    bad++;
                }
            }
            if (verifyFpga)
            {
                string fld = new[] { "accum_col", "ray_col", "direction", "origin" }[fpgaDebugField & 3];
                if (bad == 0) Debug.Log($"FPGA {fld} is bit-exact with FpgaReference ({check} rays checked).");
                else Debug.LogError($"FPGA {fld} differs from FpgaReference on {bad}/{check} rays.");
                Debug.Log($"FPGA check: lit pixels FPGA {fpgaLit} (red-only {fpgaRedOnly}), reference {refLit}. " +
                          $"Mismatches: reference lit / FPGA black {refOnly}, FPGA lit / reference black {fpgaOnly}, " +
                          $"both lit {bothLit}, other {bothBlackDiff}.");
            }
            if (dump)
            {
                DumpFpgaFrame(cam, seed, accum, reference);
                fpgaDumpFolder = "";                          // once
            }
            if (fpgaShowReference) accum = reference;
        }

        for (int x = 0; x < X_res; x++)
            for (int y = 0; y < Y_res; y++)
                rays[x, y].accum_col = accum[x * Y_res + y];
    }

    // Debug: the exact bytes of one frame, so it can be replayed in the RTL simulation.
    //   stim.bin      scene + camera packets as sent
    //   fpga.bin      result packets as received from the board
    //   expected.bin  result packets FpgaReference predicts
    void DumpFpgaFrame(FpgaReference.CameraSetup cam, uint seed, Vector3[] fpga, Vector3[] reference)
    {
        System.IO.Directory.CreateDirectory(fpgaDumpFolder);
        using (var f = System.IO.File.Create(System.IO.Path.Combine(fpgaDumpFolder, "stim.bin")))
        {
            foreach (byte[] p in FpgaPolygonSender.SerializeScene(fpgaScene)) f.Write(p, 0, p.Length);
            byte[] c = FpgaPolygonSender.SerializeCamera(cam, num_bounces, fpgaPerturb, fpgaJitter, seed, fpgaDebugField, fpgaDebugPerturb);
            f.Write(c, 0, c.Length);
        }
        WriteResultPackets(System.IO.Path.Combine(fpgaDumpFolder, "fpga.bin"), fpga);
        WriteResultPackets(System.IO.Path.Combine(fpgaDumpFolder, "expected.bin"), reference);
        Debug.Log($"FPGA frame dumped to {fpgaDumpFolder} ({X_res}x{Y_res}, {num_bounces} bounces, seed {seed}).");
    }

    static void WriteResultPackets(string path, Vector3[] v)
    {
        using (var w = new System.IO.BinaryWriter(System.IO.File.Create(path)))
            for (int s = 0; s < v.Length; s += FpgaPolygonSender.MaxRays)
            {
                int n = System.Math.Min(FpgaPolygonSender.MaxRays, v.Length - s);
                w.Write((byte)0xA5); w.Write((byte)0x5D); w.Write((byte)(n & 0xFF)); w.Write((byte)(n >> 8));
                for (int i = s; i < s + n; i++)
                {
                    w.Write(FpgaReference.Bits(v[i].x)); w.Write(FpgaReference.Bits(v[i].y)); w.Write(FpgaReference.Bits(v[i].z));
                }
            }
    }

    // The FPGA runs its own copy of BVH.ClosestHit (FpgaReference models it bit for bit).
    // Checked once on a few primaries: same closest triangle, distance and shading normal.
    void CheckBvhTraversal()
    {
        RTRay[,] p = GeneratePrimaries(rtCam, fov, X_res, Y_res);
        int bad = 0, n = 0, sameTri = 0;
        for (int x = 0; x < X_res; x += System.Math.Max(1, X_res / 8))
            for (int y = 0; y < Y_res; y += System.Math.Max(1, Y_res / 8), n++)
            {
                Hit h = new Hit { distance = 1e10f };
                bvh.ClosestHit(p[x, y], all_tri, ref h);
                FpgaReference.ClosestHitInfo r = FpgaReference.ClosestHit(fpgaScene, p[x, y].origin, p[x, y].direction);
                bool sameT = FpgaReference.Bits(h.distance) == FpgaReference.Bits(r.t);
                bool sameM = r.tri < 0 ? h.distance >= 1e10f : h.material_id == all_tri[r.tri].material_id;
                if (sameT && sameM) continue;
                long ulps = System.Math.Abs((long)FpgaReference.Bits(h.distance) - (long)FpgaReference.Bits(r.t));
                if (sameM && ulps <= 4) sameTri++;
                if (bad < 4)
                    Debug.LogWarning($"ray ({x},{y}): BVH.ClosestHit t={h.distance:R} mat={h.material_id}, " +
                                     $"FpgaReference t={r.t:R} tri={r.tri} mat={(r.tri < 0 ? -1 : all_tri[r.tri].material_id)}, {ulps} ulp apart");
                bad++;
            }
        if (bad == 0) Debug.Log($"FPGA BVH traversal: same closest hits as BVH.ClosestHit on {n} rays.");
        else Debug.LogError($"FPGA BVH traversal differs from BVH.ClosestHit on {bad}/{n} rays " +
                            $"({sameTri} of them only by <= 4 ulp in t on the same material, i.e. float rounding).");
    }

    // Möller–Trumbore, test only: returns true with distance t and barycentrics u, v when the
    // ray hits the triangle. Normals and position are left to MakeHit, which runs once per ray
    // for the closest hit instead of for every candidate. Called by BVH.ClosestHit at the leaves.
    public static bool IntersectTriangle(in Triangle tri, Vector3 origin, Vector3 direction,
                                         out float t, out float u, out float v)
    {
        const float EPSILON = 1e-7f;
        t = -1f; u = 0f; v = 0f;

        // Begin calculating determinant; also used for u
        Vector3 P = Vector3.Cross(direction, tri.E2);
        float det = Vector3.Dot(tri.E1, P);

        // Ray is parallel to the triangle plane
        if (det > -EPSILON && det < EPSILON) return false;

        float invDet = 1.0f / det;

        // Distance from V0 to ray origin
        Vector3 T = origin - tri.V0;

        // First barycentric coordinate
        u = Vector3.Dot(T, P) * invDet;
        if (u < 0.0f || u > 1.0f) return false;

        // Second barycentric coordinate
        Vector3 Q = Vector3.Cross(T, tri.E1);
        v = Vector3.Dot(direction, Q) * invDet;
        if (v < 0.0f || u + v > 1.0f) return false;

        // Distance along the ray to the hit point
        t = Vector3.Dot(tri.E2, Q) * invDet;
        return true;
    }

    // Builds the full Hit for the closest triangle from its t, u, v
    public static Hit MakeHit(in Triangle tri, in RTRay ray, float t, float u, float v)
    {
        Hit hit;
        hit.distance = t;
        hit.position = ray.origin + t * ray.direction;
        hit.surface_normal = Vector3.Cross(tri.E1, tri.E2);
        hit.surface_normal /= hit.surface_normal.magnitude;
        // Smooth shading: interpolate the vertex normals with the barycentrics
        hit.shading_normal = ((1f - u - v) * tri.N0 + u * tri.N1 + v * tri.N2).normalized;
        hit.material_id = tri.material_id;
        return hit;
    }

    //--------------------------------------------------------------

    private RTRay[,] GeneratePrimaries(GameObject camera, float fov, int X_res, int Y_res)
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        Vector3 camera_origin = camera.transform.position;
        Vector3 camera_direction = camera.transform.forward;
        Vector3 right = camera.transform.right;
        Vector3 up = camera.transform.up;

        RTRay[,] rays = new RTRay[X_res, Y_res];
        float delta = (Mathf.PI * fov / 180) / Y_res;

        // TODO: Should be done with matrices
        for (int cur_x = 0; cur_x < X_res; cur_x++)
        {
            for (int cur_y = 0; cur_y < Y_res; cur_y++)
            {
                float deltax = (cur_x - X_res / 2) * delta;
                float deltay = (cur_y - Y_res / 2) * delta;
                Vector3 direction = (deltax * right + deltay * up) + camera_direction;
                direction /= direction.magnitude;

                rays[cur_x, cur_y].origin = camera_origin;
                rays[cur_x, cur_y].direction = PerturbDirection(direction, 0.001f);


                rays[cur_x, cur_y].ray_col = new Vector3(1, 1, 1);
                rays[cur_x, cur_y].accum_col = new Vector3(0, 0, 0);
            }
        }

        lastPrimariesMs = (float)stopwatch.Elapsed.TotalMilliseconds;
        return rays;
    }

    // Debug: one pixel per ray drawn over the Game view
    Texture2D debugTex;
    public int accumFrames = 2;
    Color[] accum;      // running sum of the current batch
    int accumCount = 0;

    void RenderFrame(RTRay[,] rays)
    {
        int w = rays.GetLength(0), h = rays.GetLength(1);
        if (debugTex == null || debugTex.width != w || debugTex.height != h)
        {
            debugTex = new Texture2D(w, h, TextureFormat.RGBA32, false);
            debugTex.filterMode = FilterMode.Point;
            accum = new Color[w * h];   // zero-filled by default
            accumCount = 0;
        }

        Vector3 c;
        for (int x = 0; x < w; x++)
        {
            for (int y = 0; y < h; y++)
            {
                c = rays[x, y].accum_col;
                accum[y * w + x] += new Color(c.x, c.y, c.z, 1.0f);
            }
        }

        if (++accumCount < accumFrames)
            return;

        // Batch complete: show the average, then start a new batch
        float inv = 1.0f / accumCount;
        for (int i = 0; i < accum.Length; i++)
            accum[i] *= inv;
        debugTex.SetPixels(accum);
        debugTex.Apply();

        System.Array.Clear(accum, 0, accum.Length);
        accumCount = 0;
    }

    void OnGUI()
    {
        if (debugTex != null)
            GUI.DrawTexture(new Rect(0, 0, Screen.width, Screen.height), debugTex, ScaleMode.ScaleToFit);
    }

    // Debug: draw every stride-th ray in the Scene view, colored by ray_col
    void DrawDebugRays(RTRay[,] rays, int stride = 40, float length = 0.25f, float duration = 10.0f)
    {
        for (int x = 0; x < rays.GetLength(0); x += stride)
        {
            for (int y = 0; y < rays.GetLength(1); y += stride)
            {
                Vector3 c = rays[x, y].ray_col;
                Debug.DrawRay(rays[x, y].origin, rays[x, y].direction.normalized * length, new Color(c.x, c.y, c.z), duration);
            }
        }
    }

    // UnityEngine.Random only works on the main thread, so each thread gets its own System.Random
    [System.ThreadStatic] static System.Random threadRng; static int rngSeed = System.Environment.TickCount;

    static float RandomRange(float min, float max)
    {
        if (threadRng == null)
            threadRng = new System.Random(System.Threading.Interlocked.Increment(ref rngSeed));
        return min + (float)threadRng.NextDouble() * (max - min);
    }

    public static Vector3 PerturbDirection(Vector3 initial, float maxAngleRad)
    {
        // Get angle from z
        float cosTheta = RandomRange(Mathf.Cos(maxAngleRad), 1f);
        float sinTheta = Mathf.Sqrt(1f - cosTheta * cosTheta);

        // Get angle from x
        float phi = RandomRange(0f, 2 * Mathf.PI);

        // Convert to cartesian
        Vector3 localDir = new Vector3(
            sinTheta * Mathf.Cos(phi),
            cosTheta,
            sinTheta * Mathf.Sin(phi)
        );

        // Rotation maps z axis to initial direction
        Quaternion rotationToNormal = Quaternion.FromToRotation(Vector3.up, initial);

        // Rotate to align
        return rotationToNormal * localDir;
    }

}