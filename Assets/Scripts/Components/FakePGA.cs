using System.Collections.Generic;
using System.IO;
using UnityEngine;

// Software reference renderer for the FPGA accelerator. Unity-specific work (gathering meshes,
// camera, display) lives here; the per-ray algorithm is FakePGACore, which the dotnet reference
// tool under FPGA/testcases also runs to produce the images the FPGA output is compared against.
public class FakePGA : MonoBehaviour
{
    // Lists to hold objects and primitives
    public List<RTObject> loadedMeshes = new List<RTObject>();
    public Triangle[] all_tri = new Triangle[0];
    public int[] light_triangles = new int[0];
    public bool shadowRaysOn = true;

    // Same triangles and materials in the Unity-independent form traced by FakePGACore
    public RtTriangle[] rtTriangles = new RtTriangle[0];
    readonly RtScene scene = new RtScene();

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

    // Sampling is a hash of (pixel, seed, bounce): every frame uses the next seed, so averaging
    // frames still converges, and a given seed reproduces a frame exactly (as the FPGA does)
    public uint frameSeed = 1;
    public bool advanceSeedEachFrame = true;

    // On-screen render time and MSE against a captured reference image (keys in the Game view:
    // C capture the displayed image as the reference, X clear it, H toggle the error heatmap)
    public bool showMetrics = true;
    public bool showErrorHeatmap = false;
    public bool showTarget = false;   // key 6: show the captured reference instead of the render
    readonly RenderComparison comparison = new RenderComparison();
    public RenderComparison Comparison => comparison;

    // Start is called once before the first execution of Update after the MonoBehaviour is created
    void Start()
    {
        // Find the tree in the scene
        BVH[] trees = Object.FindObjectsByType<BVH>(FindObjectsSortMode.None);
        if (trees.Length == 0)
        {
            Debug.LogError("FakePGA: the scene needs a GameObject with a BVH component");
            return;
        }
        bvh = trees[0];

        // Hookup the camera with the tag "RTcam" to GeneratePrimaries
        rtCam = GameObject.FindWithTag("RTcam");
        if (rtCam == null)
        {
            Debug.LogError("FakePGA: no GameObject tagged RTcam found");
            return;
        }
        fov = rtCam.GetComponent<Camera>().fieldOfView;

        RtScene gathered = GatherScene(loadedMeshes, out all_tri);
        rtTriangles = gathered.triangles;
        light_triangles = gathered.lights;
        scene.triangles = gathered.triangles;
        scene.materials = gathered.materials;
        scene.lights = gathered.lights;
    }

    // The scene exactly as FakePGA traces it: every active RTObject's world-space triangles in
    // FindObjectsByType order (BVH leaf ids index into them), the MaterialBox material table
    // (index 0 = background), and the emissive non-background triangles as lights. The BVH is
    // not built here: FakePGA gets it from the BVH component, other callers use BvhCore.Build.
    // Shared with RTTraversalDemo so both render the identical scene.
    public static RtScene GatherScene(List<RTObject> meshes, out Triangle[] unityTriangles)
    {
        meshes.Clear();
        meshes.AddRange(Object.FindObjectsByType<RTObject>(FindObjectsSortMode.None));

        List<Triangle> tris = new List<Triangle>();
        foreach (RTObject obj in meshes)
            if (obj.mesh.triangles != null)
                tris.AddRange(obj.mesh.triangles);
        unityTriangles = tris.ToArray();

        var scene = new RtScene();
        scene.triangles = new RtTriangle[unityTriangles.Length];
        for (int i = 0; i < unityTriangles.Length; i++)
            scene.triangles[i] = ToRt(unityTriangles[i]);

        scene.materials = new RtMaterial[RTObject.materials.Count];
        for (int i = 0; i < scene.materials.Length; i++)
            scene.materials[i] = ToRt(RTObject.materials[i]);

        scene.lights = RtScene.FindLights(scene.triangles, scene.materials);
        return scene;
    }

    // Camera as FakePGA uses it: transform basis, vertical field of view, resolution
    public static RtCamera CameraFrom(GameObject camera, float fovDegrees, int xRes, int yRes)
    {
        Transform t = camera.transform;
        RtCamera cam;
        cam.origin = ToRt(t.position);
        cam.forward = ToRt(t.forward);
        cam.right = ToRt(t.right);
        cam.up = ToRt(t.up);
        cam.fovDegrees = fovDegrees;
        cam.xRes = xRes;
        cam.yRes = yRes;
        return cam;
    }

    // Update is called once per frame: trace a frame as soon as the BVH is ready
    void Update()
    {
        if (rtCam == null || bvh == null || !bvh.IsBuilt) return;
        scene.nodes = bvh.Nodes;
        Frame();
    }

    void Frame()
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        RtCamera cam = CurrentCamera();
        RtRayState[,] rays = GeneratePrimaries(cam);

        for (int i = 0; i < num_bounces; i++)
        {
            // DrawDebugRays(rays);
            BounceBVH(rays, i);
        }

        RenderFrame(rays);
        if (advanceSeedEachFrame) frameSeed++;

        lastFrameMs = (float)stopwatch.Elapsed.TotalMilliseconds;
    }

    RtCamera CurrentCamera() => CameraFrom(rtCam, fov, X_res, Y_res);

    void BounceBVH(RtRayState[,] rays, int bounce)
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        int width = rays.GetLength(0);
        int height = rays.GetLength(1);
        uint seed = frameSeed;

        // Every ray of the frame is a separate work item; each (x, y) only writes its own rays[x, y]
        System.Threading.Tasks.Parallel.For(0, width * height, i =>
        {
            int x = i / height;
            int y = i % height;
            FakePGACore.Bounce(ref rays[x, y], scene, shadowRaysOn, y * width + x, seed, bounce);
        });

        lastBounceMs = (float)stopwatch.Elapsed.TotalMilliseconds;
    }

    //--------------------------------------------------------------

    private RtRayState[,] GeneratePrimaries(in RtCamera cam)
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        RtRayState[,] rays = new RtRayState[cam.xRes, cam.yRes];
        for (int cur_x = 0; cur_x < cam.xRes; cur_x++)
            for (int cur_y = 0; cur_y < cam.yRes; cur_y++)
                rays[cur_x, cur_y] = FakePGACore.GeneratePrimary(cam, cur_x, cur_y, frameSeed);

        lastPrimariesMs = (float)stopwatch.Elapsed.TotalMilliseconds;
        return rays;
    }

    // Writes everything needed to render the current view on the FPGA and compare it with
    // FakePGA, to <project>/FpgaExport/:
    //   scene.bin          UART load + render commands (camera, X_res x Y_res, num_bounces,
    //                      shadowRaysOn, current frameSeed, accumFrames as the sample count);
    //                      send with FPGA/host/fpga_render.py. The FPGA averages the samples itself.
    //   reference_rgb.hex  FakePGA's render of the same view, averaged over the same seeds the way
    //                      the FPGA averages (FpgaExport.ReferenceImage), one RRGGBB line per pixel
    //   reference.png      the same image
    //   params.txt         width height nodes triangles materials lights samples
    [ContextMenu("Export FPGA scene")]
    public void ExportFpgaScene()
    {
        if (bvh == null || !bvh.IsBuilt || rtCam == null)
        {
            Debug.LogError("FakePGA: enter Play mode and wait for the BVH before exporting");
            return;
        }
        scene.nodes = bvh.Nodes;
        RtCamera cam = CurrentCamera();
        uint seed = frameSeed;
        int samples = Mathf.Clamp(accumFrames, 1, FpgaProtocol.MaxSamples);
        string dir = Path.GetFullPath(Path.Combine(Application.dataPath, "../FpgaExport"));
        byte[] rgb;
        try
        {
            // Reference: exactly what the FPGA computes for these seeds, rendered by FakePGA's code
            rgb = FpgaExport.Write(dir, scene, cam, num_bounces, shadowRaysOn, seed, samples);
        }
        catch (System.InvalidOperationException ex)
        {
            Debug.LogError("FakePGA: " + ex.Message);
            return;
        }
        var tex = new Texture2D(cam.xRes, cam.yRes, TextureFormat.RGB24, false);
        tex.LoadRawTextureData(rgb);
        File.WriteAllBytes(Path.Combine(dir, "reference.png"), tex.EncodeToPNG());
        Destroy(tex);

        Debug.Log($"FPGA export written to {dir}: {scene.triangles.Length} triangles, {scene.nodes.Length} nodes, " +
                  $"{cam.xRes}x{cam.yRes}, {num_bounces} bounces, shadows {(shadowRaysOn ? "on" : "off")}, seed {seed}, {samples} sample(s)");
    }

    static RayVector3 ToRt(Vector3 v) => new RayVector3(v.x, v.y, v.z);

    static RtTriangle ToRt(in Triangle t)
    {
        RtTriangle r;
        r.material = t.material_id;
        r.v0 = ToRt(t.V0);
        r.e1 = ToRt(t.E1);
        r.e2 = ToRt(t.E2);
        r.n0 = ToRt(t.N0);
        r.n1 = ToRt(t.N1);
        r.n2 = ToRt(t.N2);
        return r;
    }

    static RtMaterial ToRt(in Mat m)
    {
        RtMaterial r;
        r.diffuse = ToRt(m.diffuseColor);
        r.emission = ToRt(m.emissionColor);
        r.smoothness = m.smoothness;
        return r;
    }

    // Debug: one pixel per ray drawn over the Game view
    Texture2D debugTex;
    public int accumFrames = 2;
    Color[] accum;      // running sum of the current batch
    int accumCount = 0;

    void RenderFrame(RtRayState[,] rays)
    {
        int w = rays.GetLength(0), h = rays.GetLength(1);
        if (debugTex == null || debugTex.width != w || debugTex.height != h)
        {
            debugTex = new Texture2D(w, h, TextureFormat.RGBA32, false);
            debugTex.filterMode = FilterMode.Point;
            accum = new Color[w * h];   // zero-filled by default
            accumCount = 0;
        }

        for (int x = 0; x < w; x++)
        {
            for (int y = 0; y < h; y++)
            {
                RayVector3 c = rays[x, y].accumColor;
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
        comparison.Compare(debugTex);

        System.Array.Clear(accum, 0, accum.Length);
        accumCount = 0;
    }

    [ContextMenu("Capture MSE Reference")]
    public void CaptureReference()
    {
        comparison.Capture(debugTex, $"{X_res}x{Y_res}, {num_bounces} bounces, shadows {(shadowRaysOn ? "on" : "off")}, " +
                                     $"{accumFrames} frames averaged");
        Debug.Log("FakePGA MSE reference captured: " + comparison.ReferenceLabel);
    }

    [ContextMenu("Clear MSE Reference")]
    public void ClearReference() => comparison.Clear();

    void OnGUI()
    {
        if (debugTex == null) return;

        Event e = Event.current;
        if (e.type == EventType.KeyDown)
        {
            if (e.keyCode == KeyCode.C) { CaptureReference(); e.Use(); }
            else if (e.keyCode == KeyCode.X) { ClearReference(); e.Use(); }
            else if (e.keyCode == KeyCode.H) { showErrorHeatmap = !showErrorHeatmap; e.Use(); }
            else if (e.keyCode == KeyCode.Alpha6) { showTarget = !showTarget; e.Use(); }
        }

        Texture2D shown = debugTex;
        string showing = "";
        if (showTarget && comparison.ReferenceTexture != null) { shown = comparison.ReferenceTexture; showing = "   SHOWING TARGET IMAGE (6: back)"; }
        else if (showErrorHeatmap && comparison.Valid) { shown = comparison.Heatmap; showing = "   (showing error heatmap)"; }
        else if (showTarget) showing = "   No target captured yet: press C";
        GUI.DrawTexture(new Rect(0, 0, Screen.width, Screen.height), shown, ScaleMode.ScaleToFit);
        if (showMetrics)
            comparison.DrawPanel($"FakePGA {X_res}x{Y_res}, {num_bounces} bounces, {accumFrames} frames averaged",
                $"Frame {lastFrameMs:F0} ms (primaries {lastPrimariesMs:F0} ms, last bounce {lastBounceMs:F0} ms)" +
                showing + "   C capture target  6 show target  X clear  H heatmap");
    }

    // Debug: draw every stride-th ray in the Scene view, colored by its throughput
    void DrawDebugRays(RtRayState[,] rays, int stride = 40, float length = 0.25f, float duration = 10.0f)
    {
        for (int x = 0; x < rays.GetLength(0); x += stride)
        {
            for (int y = 0; y < rays.GetLength(1); y += stride)
            {
                RayVector3 c = rays[x, y].rayColor;
                RayVector3 o = rays[x, y].origin;
                Vector3 d = new Vector3(rays[x, y].direction.x, rays[x, y].direction.y, rays[x, y].direction.z);
                Debug.DrawRay(new Vector3(o.x, o.y, o.z), d.normalized * length, new Color(c.x, c.y, c.z), duration);
            }
        }
    }
}
