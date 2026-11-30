using System.Collections;
using System.Collections.Generic;
using System.IO;
using UnityEngine;

// Interactive viewer for FakePGA's renderer. It uses no ray-tracing code of its own:
//  - the scene is FakePGA.GatherScene (same triangles, order, materials, and lights),
//  - the BVH is BvhCore.Build (what the BVH component builds),
//  - the camera is FakePGA.CameraFrom,
//  - every pixel of the path-traced view is FakePGACore.TracePixel (the per-pixel work of
//    FakePGA.Frame), and samples are averaged exactly as FakePGA averages frames: sample k uses
//    seed + k, summed as Colors and scaled by 1/n.
// So with the same scene, camera, resolution, bounces, and seed, the image is identical to
// FakePGA's. Samples are accumulated progressively, so the Monte Carlo noise visibly falls; the
// panel shows render time and MSE against a captured reference.
// Renderer: FakePGA (in Unity), FPGA simulation (the Verilog in Verilator), or FPGA board (over
// USB). The FPGA modes export the view (FpgaExport), run the render in the background (FpgaJob),
// and compare the FPGA frame with FakePGA's render of the same view and seed.
// Scene: the RTObjects in this Unity scene, or a preset built at runtime (DemoScenes).
// Keys in the Game view: 1-5 view mode, 6 show the target (captured reference) image,
// 7 run the noise experiment (render a converged target, then plot error vs samples),
// Tab side by side with material colors, R restart, C capture the current image as the MSE
// reference, X clear it, H error heatmap.
public class RTTraversalDemo : MonoBehaviour
{
    public enum ViewMode
    {
        PathTraced,      // FakePGA's path tracer, progressively averaged
        MaterialColor,   // closest hit's diffuse + emission
        ShadingNormal,   // interpolated shading normal mapped to RGB
        Depth,           // distance to the closest hit, white = near
        TraversalCost    // BVH slab + triangle tests of the primary ray (blue = cheap, red = expensive)
    }

    public enum RendererKind
    {
        FakePGA,          // software path tracer in Unity
        FpgaSimulation,   // the accelerator's Verilog in Verilator (no board needed)
        FpgaBoard         // a programmed Nexys board over USB-UART
    }

    [System.Serializable]
    public class Settings
    {
        [Header("Scene and renderer")]
        [Tooltip("Scene Objects: the RTObjects in this Unity scene. The others are presets built at runtime.")]
        public DemoScenes.Preset scene = DemoScenes.Preset.SceneObjects;
        [Tooltip("FakePGA renders in Unity. FPGA Simulation runs the accelerator's Verilog in Verilator (no board " +
                 "needed; the first run compiles it, 1-3 min). FPGA Board renders on a programmed board. Both FPGA " +
                 "modes show the FPGA's frame and compare it with FakePGA's render of the same view and seed.")]
        public RendererKind renderer = RendererKind.FakePGA;
        [Tooltip("Rows of the FPGA frame; width follows the Game view. The FPGA holds 16,384 pixels (256 per side), " +
                 "so a wide view is lowered to fit: about 96 rows at 16:9.")]
        [Range(8, 256)] public int fpgaHeight = 72;
        [Tooltip("Samples per pixel rendered and averaged on the FPGA itself (seeds Seed..Seed+N-1); only the " +
                 "averaged frame is read back. The FakePGA target is averaged over the same seeds.")]
        [Range(1, FpgaProtocol.MaxSamples)] public int fpgaSamples = 8;
        [Tooltip("Serial port of the board (FPGA Board).")]
        public string serialPort = "COM5";
        [Tooltip("Python 3 with pyserial installed (FPGA Board).")]
        public string python = "python";

        [Header("Image")]
        [Tooltip("Rows of the image. Width follows the Game view's aspect ratio.")]
        [Range(16, 720)] public int height = 180;

        [Header("Path tracing (FakePGA)")]
        [Tooltip("Bounces per path (FakePGA.num_bounces).")]
        [Range(0, 7)] public int bounces = 3;
        [Tooltip("Shadow rays toward a random emissive triangle at every hit (FakePGA.shadowRaysOn).")]
        public bool shadowRays = true;
        [Tooltip("Seed of the first sample; sample k uses seed + k (FakePGA.frameSeed).")]
        public uint seed = 1;
        [Tooltip("Samples (frames with different seeds) to average. Noise falls roughly with 1/sqrt(samples).")]
        [Range(1, 4096)] public int samples = 64;
        [Tooltip("Add one sample per frame and show the image as it converges.")]
        public bool progressive = true;

        [Header("Noise experiment (key 7)")]
        [Tooltip("Samples of the converged target image the experiment measures against.")]
        [Range(16, 4096)] public int targetSamples = 256;
        [Tooltip("Samples rendered while measuring; error is recorded after every sample.")]
        [Range(2, 1024)] public int experimentSamples = 64;

        [Header("View")]
        public ViewMode viewMode = ViewMode.PathTraced;
        [Tooltip("Distance shown as black in Depth view.")]
        [Min(0.1f)] public float maxDepth = 15f;

        [Header("Behaviour")]
        [Tooltip("Restart rendering when a setting changes or the camera moves (play mode).")]
        public bool autoRender = true;
        [Tooltip("Add a fly camera to RTcam in Play mode: hold the right mouse button to look, WASD to move, " +
                 "Q/E down/up, Shift faster, mouse wheel for speed.")]
        public bool flyCamera = true;
        [Tooltip("Write RTDemoComparison.png when the target sample count is reached.")]
        public bool saveImage = true;
        public bool logStats = true;
        [Tooltip("Show the configuration, timing, and MSE against the captured reference.")]
        public bool showMetrics = true;
        [Tooltip("Show the per-pixel error against the reference instead of the image.")]
        public bool showErrorHeatmap = false;
        [Tooltip("Show the captured reference (target) image instead of the current render (key 6).")]
        public bool showTarget = false;
    }

    public GameObject rtCam;
    public Settings settings = new Settings();
    // false: the selected view fills the screen; true: material colors | selected view side by side
    public bool showComparison = false;

    readonly List<RTObject> meshes = new List<RTObject>();
    RtScene scene;
    RtCamera cam;
    int width, height;
    Color[] sum;               // running sum of path-traced samples
    Color[] display;
    int samplesDone;
    Texture2D flatView, mainView;
    bool dirty, sceneDirty = true;
    float lastSampleMs, totalMs;
    readonly RenderComparison comparison = new RenderComparison();

    // Scene presets: the scene's own RTObjects are hidden while a preset is shown
    DemoScenes.Preset builtPreset = DemoScenes.Preset.SceneObjects;
    GameObject presetRoot;
    readonly List<GameObject> sceneObjects = new List<GameObject>();
    Vector3 cameraStartPosition;
    Quaternion cameraStartRotation;
    float cameraStartFov = 60f;

    // FPGA renderer
    FpgaJob fpgaJob;
    bool fpgaHandled;
    string fpgaStatus = "";
    string FpgaDir => Path.GetFullPath(Path.Combine(Application.dataPath, "..", "FpgaExport", "demo"));
    string RepoRoot => Path.GetFullPath(Path.Combine(Application.dataPath, ".."));

    // Noise experiment: build a converged target with an independent seed, capture it, then
    // re-render from one sample and record the error after every sample
    enum Experiment { Off, BuildingTarget, Measuring }
    Experiment experiment = Experiment.Off;
    uint experimentSeed;
    bool experimentRestart;
    readonly List<Vector2> errorHistory = new List<Vector2>();   // (samples, MSE vs target)
    const uint IndependentSeedOffset = 1000003;
    public bool ExperimentRunning => experiment != Experiment.Off;
    public List<Vector2> ErrorHistory => errorHistory;

    public RenderComparison Comparison => comparison;
    public string FpgaStatus => fpgaStatus;
    public bool FpgaBusy => fpgaJob != null && !fpgaHandled;
    public int TriangleCount => scene != null ? scene.triangles.Length : 0;
    public int SamplesDone => samplesDone;
    public Texture2D Image => mainView;
    // Target reached (path traced) or diagnostic view rendered
    public bool completed { get; private set; }
    // Primary rays where BVH traversal and brute force disagree (out of 100)
    public int verificationMismatches { get; private set; }

    IEnumerator Start()
    {
        yield return null;   // MaterialBox and RTObject have run Awake
        foreach (RTObject obj in Object.FindObjectsByType<RTObject>(FindObjectsSortMode.None))
            sceneObjects.Add(obj.gameObject);
        if (rtCam == null) rtCam = GameObject.FindWithTag("RTcam");
        if (rtCam != null)
        {
            cameraStartPosition = rtCam.transform.position;
            cameraStartRotation = rtCam.transform.rotation;
            Camera c = rtCam.GetComponent<Camera>();
            if (c != null) cameraStartFov = c.fieldOfView;
            // Fly camera (right mouse to look, WASD/QE to move), also in scenes built before it existed
            if (settings.flyCamera && rtCam.GetComponent<CamControl>() == null) rtCam.AddComponent<CamControl>();
        }
        Restart();
    }

    void OnDisable()
    {
        fpgaJob?.Cancel();
    }

    // Shows the selected scene: the scene's own RTObjects, or a preset built at runtime
    void ApplyScenePreset()
    {
        if (settings.scene == builtPreset && (builtPreset == DemoScenes.Preset.SceneObjects || presetRoot != null))
            return;
        if (presetRoot != null)
        {
            presetRoot.SetActive(false);   // inactive at once, so GatherScene no longer finds it
            Destroy(presetRoot);
            presetRoot = null;
        }
        bool own = settings.scene == DemoScenes.Preset.SceneObjects;
        foreach (GameObject go in sceneObjects)
            if (go != null) go.SetActive(own);
        if (own)
        {
            MaterialBox box = Object.FindAnyObjectByType<MaterialBox>();
            if (box != null && box.materials != null)
            {
                RTObject.materials.Clear();
                RTObject.materials.AddRange(box.materials);
            }
            rtCam.transform.SetPositionAndRotation(cameraStartPosition, cameraStartRotation);
            Camera c = rtCam.GetComponent<Camera>();
            if (c != null) c.fieldOfView = cameraStartFov;
        }
        else
        {
            presetRoot = DemoScenes.Build(settings.scene, rtCam);
        }
        rtCam.transform.hasChanged = false;
        builtPreset = settings.scene;
        sceneDirty = true;
    }

    // Gathers the scene exactly as FakePGA does and builds its BVH; false if there is nothing to render
    bool EnsureScene()
    {
        if (scene != null && !sceneDirty) return true;
        if (RTObject.materials.Count == 0)
        {
            Debug.LogError("No materials: the scene needs a MaterialBox (index 0 is the background).");
            return false;
        }
        scene = FakePGA.GatherScene(meshes, out _);
        if (scene.triangles.Length == 0)
        {
            Debug.LogError("No triangles found. Check RTObject components.");
            scene = null;
            return false;
        }
        scene.nodes = BvhCore.Build(scene.triangles);
        sceneDirty = false;
        if (scene.lights.Length == 0)
            Debug.LogWarning("No emissive triangles: FakePGA only lights the scene with emissive materials and the background.");
        return true;
    }

    // FPGA modes: export the view, start the simulation or the board render in the background,
    // and show FakePGA's render of the same view and seed until the FPGA frame arrives
    void RestartFpga()
    {
        float aspect = (Screen.width > 0 && Screen.height > 0) ? (float)Screen.width / Screen.height : 16f / 9f;
        height = Mathf.Clamp(settings.fpgaHeight, 8, FpgaProtocol.MaxSide);
        width = Mathf.Clamp(Mathf.RoundToInt(height * aspect), 8, FpgaProtocol.MaxSide);
        while (width * height > FpgaProtocol.MaxPixels) { height--; width = Mathf.Clamp(Mathf.RoundToInt(height * aspect), 8, FpgaProtocol.MaxSide); }
        Camera unityCamera = rtCam.GetComponent<Camera>();
        cam = FakePGA.CameraFrom(rtCam, unityCamera != null ? unityCamera.fieldOfView : 60f, width, height);
        EnsureTextures();
        samplesDone = 0;
        totalMs = 0f;
        fpgaHandled = false;

        byte[] reference;
        try
        {
            reference = FpgaExport.Write(FpgaDir, scene, cam, settings.bounces, settings.shadowRays, settings.seed,
                                         settings.fpgaSamples);
        }
        catch (System.Exception ex)
        {
            fpgaStatus = ex.Message;
            Debug.LogError("FPGA renderer: " + ex.Message);
            return;
        }
        SetRgb(flatView, reference);
        SetRgb(mainView, reference);
        comparison.Capture(flatView, $"FakePGA, same view, {settings.fpgaSamples} sample(s) from seed {settings.seed}");

        try
        {
            fpgaJob = settings.renderer == RendererKind.FpgaSimulation
                ? FpgaJob.StartSimulation(RepoRoot, FpgaDir)
                : FpgaJob.StartBoard(RepoRoot, FpgaDir, settings.python, settings.serialPort);
            fpgaStatus = settings.renderer == RendererKind.FpgaSimulation
                ? "Simulating the FPGA's Verilog (the first run compiles it: 1-3 min). Showing FakePGA meanwhile."
                : $"Rendering on the board at {settings.serialPort}. Showing FakePGA meanwhile.";
        }
        catch (System.Exception ex)
        {
            fpgaJob = null;
            fpgaStatus = "Could not start the FPGA render: " + ex.Message +
                         (settings.renderer == RendererKind.FpgaBoard
                             ? $" (is '{settings.python}' on PATH? Set Python in the demo settings)"
                             : " (is PowerShell available?)");
            Debug.LogError(fpgaStatus);
        }
    }

    // Picks up a finished FPGA render: shows the frame and compares it with FakePGA's
    void PollFpga()
    {
        if (fpgaJob == null || fpgaHandled || !fpgaJob.Finished) return;
        fpgaHandled = true;
        string hex = Path.Combine(FpgaDir, "fpga_rgb.hex");
        float seconds = (float)(System.DateTime.Now - fpgaJob.Started).TotalSeconds;
        if (!File.Exists(hex))
        {
            fpgaStatus = "The FPGA render failed: " + ExplainFailure(fpgaJob.Output);
            Debug.LogError("FPGA render failed. Output:\n" + fpgaJob.Output);
            return;
        }
        SetRgb(mainView, FpgaExport.ReadRgbHex(hex, width * height));
        comparison.Compare(mainView);
        long? cycles = fpgaJob.RenderCycles();
        string where = settings.renderer == RendererKind.FpgaSimulation ? "RTL simulation" : "board";
        fpgaStatus = cycles.HasValue
            ? $"FPGA frame ({where}): {width}x{height}, {settings.fpgaSamples} sample(s) in {cycles.Value:N0} clock cycles = " +
              $"{cycles.Value * 1e3 / FpgaProtocol.ClockHz:F2} ms at {FpgaProtocol.ClockHz / 1e6:F0} MHz   ({seconds:F0} s wall time)"
            : $"FPGA frame ({where}): {width}x{height}, {settings.fpgaSamples} sample(s) ({seconds:F0} s wall time)";
        samplesDone = settings.fpgaSamples;
        if (settings.logStats) Debug.Log(fpgaStatus + "\n" + fpgaJob.Output);
        Finish();
    }

    // Turns the usual failures of the board/simulation scripts into something actionable
    string ExplainFailure(string output)
    {
        if (output.Contains("No module named 'serial'"))
            return $"Python has no pyserial. Install it with: {settings.python} -m pip install pyserial";
        if (output.Contains("could not open port") || output.Contains("FileNotFoundError") || output.Contains("PermissionError"))
            return $"Could not open {settings.serialPort}. Check the board is plugged in and the port " +
                   "(Device Manager > Ports), and close other programs using it.";
        if (output.Contains("Timed out"))
            return "No answer from the board. Is it programmed (FPGA/vivadoBitstream.tcl) and out of reset (press BTNC)?";
        if (output.Contains("Verilator was not found"))
            return "Verilator was not found (see FPGA/testcases/README.md for the requirements).";
        if (output.Contains(".NET SDK was not found"))
            return "The .NET SDK was not found; it is needed to prepare the simulation.";
        string[] lines = output.Split(new[] { '\n' }, System.StringSplitOptions.RemoveEmptyEntries);
        return lines.Length > 0 ? lines[lines.Length - 1].Trim() + " (full output in the Console)" : "no output";
    }

    void EnsureTextures()
    {
        if (flatView == null || flatView.width != width || flatView.height != height)
        {
            if (flatView != null) Destroy(flatView);
            if (mainView != null) Destroy(mainView);
            // RGBA32 like FakePGA's display texture, so quantization matches too
            flatView = new Texture2D(width, height, TextureFormat.RGBA32, false) { filterMode = FilterMode.Bilinear };
            mainView = new Texture2D(width, height, TextureFormat.RGBA32, false) { filterMode = FilterMode.Bilinear };
        }
    }

    static void SetRgb(Texture2D tex, byte[] rgb)
    {
        var pixels = new Color32[rgb.Length / 3];
        for (int i = 0; i < pixels.Length; i++)
            pixels[i] = new Color32(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2], 255);
        tex.SetPixels32(pixels);
        tex.Apply();
    }

    void OnValidate()
    {
        if (Application.isPlaying) dirty = true;
    }

    void Update()
    {
        if (scene == null || rtCam == null) return;
        if (captureUnityPending) { captureUnityPending = false; CaptureUnityRender(); }
        PollFpga();
        // FPGA renders take seconds to minutes, so in FPGA modes only R or a setting change restarts
        if (settings.autoRender && settings.renderer == RendererKind.FakePGA && rtCam.transform.hasChanged)
        {
            rtCam.transform.hasChanged = false;
            dirty = true;
        }
        if (dirty)
        {
            Restart();
            return;
        }
        if (settings.renderer == RendererKind.FakePGA && settings.viewMode == ViewMode.PathTraced && samplesDone < settings.samples)
        {
            // The target is built as fast as possible; everything else progressively
            if (settings.progressive && experiment != Experiment.BuildingTarget) RenderSample();
            else while (samplesDone < settings.samples) RenderSample();
            if (samplesDone >= settings.samples)
            {
                Finish();
                AdvanceExperiment();
            }
        }
    }

    [ContextMenu("Run Noise Experiment")]
    public void RunNoiseExperiment()
    {
        if (settings.renderer != RendererKind.FakePGA)
        {
            Debug.LogWarning("The noise experiment runs with the FakePGA renderer; set Renderer to FakePGA.");
            return;
        }
        experimentSeed = settings.seed;
        settings.viewMode = ViewMode.PathTraced;
        settings.seed = experimentSeed + IndependentSeedOffset;   // target noise independent of the measured run
        settings.samples = settings.targetSamples;
        experiment = Experiment.BuildingTarget;
        experimentRestart = true;
        Restart();
    }

    void AdvanceExperiment()
    {
        if (experiment == Experiment.BuildingTarget)
        {
            comparison.Capture(mainView, $"converged target, {samplesDone} samples (independent seed)");
            settings.seed = experimentSeed;
            settings.samples = settings.experimentSamples;
            experiment = Experiment.Measuring;
            experimentRestart = true;
            Restart();
        }
        else if (experiment == Experiment.Measuring)
        {
            experiment = Experiment.Off;
            if (settings.logStats && errorHistory.Count > 0)
            {
                var sb = new System.Text.StringBuilder("Noise experiment, MSE vs target by samples:");
                for (int n = 1; n <= errorHistory.Count; n *= 2)
                    sb.Append($"  {n}: {errorHistory[n - 1].y:F6}");
                Debug.Log(sb.ToString());
            }
        }
    }

    [ContextMenu("Restart Rendering")]
    public void Restart()
    {
        // Any restart not issued by the experiment itself (setting change, camera move) ends it
        if (!experimentRestart) experiment = Experiment.Off;
        experimentRestart = false;
        dirty = false;
        completed = false;
        errorHistory.Clear();
        if (rtCam == null) rtCam = GameObject.FindWithTag("RTcam");
        if (rtCam == null)
        {
            Debug.LogError("No camera tagged RTcam");
            return;
        }
        rtCam.transform.hasChanged = false;
        fpgaJob?.Cancel();
        fpgaJob = null;
        fpgaStatus = "";

        ApplyScenePreset();
        if (!EnsureScene()) return;
        if (settings.renderer != RendererKind.FakePGA)
        {
            RestartFpga();
            return;
        }

        height = Mathf.Max(1, settings.height);
        width = (Screen.width > 0 && Screen.height > 0)
            ? Mathf.Max(1, Mathf.RoundToInt(height * (float)Screen.width / Screen.height))
            : height * 16 / 9;
        Camera unityCamera = rtCam.GetComponent<Camera>();
        cam = FakePGA.CameraFrom(rtCam, unityCamera != null ? unityCamera.fieldOfView : 60f, width, height);
        EnsureTextures();
        sum = new Color[width * height];
        display = new Color[width * height];
        samplesDone = 0;
        totalMs = 0f;

        RenderPrimaryViews();
        verificationMismatches = VerifyTraversal();
        if (settings.viewMode != ViewMode.PathTraced) Finish();
    }

    // One sample per pixel: exactly FakePGA.Frame's work for seed + samplesDone
    void RenderSample()
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        uint seed = settings.seed + (uint)samplesDone;
        int bounces = settings.bounces;
        bool shadows = settings.shadowRays;
        RtCamera c = cam;
        RtScene s = scene;
        int w = width;
        Color[] acc = sum;
        System.Threading.Tasks.Parallel.For(0, width * height, i =>
        {
            int x = i % w, y = i / w;
            RayVector3 col = FakePGACore.TracePixel(c, s, bounces, shadows, x, y, seed);
            acc[y * w + x] += new Color(col.x, col.y, col.z, 1.0f);
        });
        samplesDone++;

        // Average exactly as FakePGA.RenderFrame does
        float inv = 1.0f / samplesDone;
        for (int i = 0; i < sum.Length; i++) display[i] = sum[i] * inv;
        mainView.SetPixels(display);
        mainView.Apply();
        if (comparison.Compare(mainView)) errorHistory.Add(new Vector2(samplesDone, comparison.Mse));

        lastSampleMs = (float)stopwatch.Elapsed.TotalMilliseconds;
        totalMs += lastSampleMs;
    }

    // Material colors (for the side-by-side view) and the diagnostic views, from FakePGA's own
    // primary rays (seed = settings.seed) traced through the same BvhCore traversal
    void RenderPrimaryViews()
    {
        var flat = new Color[width * height];
        var diag = new Color[width * height];
        RtCamera c = cam;
        RtScene s = scene;
        ViewMode mode = settings.viewMode;
        float maxDepth = settings.maxDepth;
        uint seed = settings.seed;
        int w = width;
        int triangleCount = scene.triangles.Length;
        System.Threading.Tasks.Parallel.For(0, width * height, i =>
        {
            int x = i % w, y = i / w;
            RtRayState ray = FakePGACore.GeneratePrimary(c, x, y, seed);
            float t = FakePGACore.FarDistance;
            int boxTests = 0, triangleTests = 0;
            int tri = BvhCore.ClosestHit(s.nodes, s.triangles, ray.origin, ray.direction, ref t,
                                         out float u, out float v, ref boxTests, ref triangleTests);
            RtMaterial background = s.materials[0];
            Vector3 materialColor = tri >= 0
                ? ToVector(s.materials[s.triangles[tri].material].diffuse) + ToVector(s.materials[s.triangles[tri].material].emission)
                : ToVector(background.emission);
            flat[i] = ToColor(materialColor);

            switch (mode)
            {
                case ViewMode.MaterialColor:
                    diag[i] = flat[i];
                    break;
                case ViewMode.ShadingNormal:
                    diag[i] = tri >= 0
                        ? ToColor(ToVector(BvhCore.MakeHit(s.triangles[tri], ray.origin, ray.direction, t, u, v).shadingNormal) * 0.5f + Vector3.one * 0.5f)
                        : Color.black;
                    break;
                case ViewMode.Depth:
                    diag[i] = tri >= 0 ? ToColor(Vector3.one * Mathf.Clamp01(1f - t / maxDepth)) : Color.black;
                    break;
                case ViewMode.TraversalCost:
                    // Relative to brute force: every triangle tested
                    diag[i] = ToColor(Heat((float)(boxTests + triangleTests) / Mathf.Max(1, triangleCount)));
                    break;
            }
        });
        flatView.SetPixels(flat);
        flatView.Apply();
        if (settings.viewMode != ViewMode.PathTraced)
        {
            mainView.SetPixels(diag);
            mainView.Apply();
            comparison.Compare(mainView);
        }
    }

    void Finish()
    {
        if (completed) return;
        completed = true;

        string filename = null;
        if (settings.saveImage)
        {
            // Saved comparison: material colors | selected view, side by side
            var both = new Texture2D(width * 2, height, TextureFormat.RGBA32, false);
            both.SetPixels(0, 0, width, height, flatView.GetPixels());
            both.SetPixels(width, 0, width, height, mainView.GetPixels());
            both.Apply();
            filename = Path.GetFullPath(Path.Combine(Application.dataPath, "../RTDemoComparison.png"));
            File.WriteAllBytes(filename, both.EncodeToPNG());
            Destroy(both);
        }

        if (settings.logStats && settings.renderer != RendererKind.FakePGA)
        {
            if (comparison.HasReference) Debug.Log("FPGA vs FakePGA: " + comparison.Summary());
            if (filename != null) Debug.Log("Saved image (FakePGA | FPGA): " + filename);
        }
        else if (settings.logStats)
        {
            Debug.Log($"FakePGA demo: {ConfigLabel()}: {scene.triangles.Length} triangles, {scene.nodes.Length} BVH nodes, " +
                      $"{scene.lights.Length} light triangles, {totalMs:F0} ms");
            Debug.Log($"BVH traversal vs brute force: {verificationMismatches} mismatches out of 100 rays");
            if (comparison.HasReference) Debug.Log("MSE " + comparison.Summary());
            if (filename != null) Debug.Log("Saved image: " + filename);
        }
    }

    // BvhCore.ClosestHit against testing every triangle, on 100 of FakePGA's primary rays
    int VerifyTraversal()
    {
        int errors = 0;
        for (int i = 0; i < 100; i++)
        {
            int x = (i * 73) % width, y = (i * 37) % height;
            RtRayState ray = FakePGACore.GeneratePrimary(cam, x, y, settings.seed);
            float tBvh = FakePGACore.FarDistance;
            int bvhTri = BvhCore.ClosestHit(scene.nodes, scene.triangles, ray.origin, ray.direction, ref tBvh, out _, out _);

            float tAll = FakePGACore.FarDistance, bu = 0f, bv = 0f;
            int allTri = -1;
            for (int k = 0; k < scene.triangles.Length; k++)
            {
                RtTriangle tri = scene.triangles[k];
                bool hit = MollerTrumboreMath.Intersect(tri.v0, tri.e1, tri.e2, ray.origin, ray.direction,
                                                        out float t, out float u, out float v);
                ClosestHitMath.TryUpdate(hit, t, u, v, k, ref tAll, ref bu, ref bv, ref allTri);
            }
            if (bvhTri != allTri && Mathf.Abs(tBvh - tAll) > 1e-5f) errors++;
        }
        return errors;
    }

    string ConfigLabel()
    {
        string sceneName = DemoScenes.Describe(settings.scene);
        if (settings.renderer != RendererKind.FakePGA)
            return $"{sceneName}, {width}x{height}, {settings.bounces} bounces, shadows {(settings.shadowRays ? "on" : "off")}, " +
                   $"seed {settings.seed}";
        return sceneName + ", " + (settings.viewMode == ViewMode.PathTraced
            ? $"path traced {width}x{height}, {settings.bounces} bounces, shadows {(settings.shadowRays ? "on" : "off")}, " +
              $"seed {settings.seed}, {samplesDone} samples"
            : $"{settings.viewMode} {width}x{height}");
    }

    [ContextMenu("Capture MSE Reference")]
    public void CaptureReference()
    {
        comparison.Capture(mainView, ConfigLabel());
        Debug.Log("MSE reference captured: " + comparison.ReferenceLabel);
    }

    // Demo plan: compare the ray-traced image with Unity's own built-in shaders. Renders the RTcam
    // view with Unity's rasterizer (Unity lights, built-in materials) at the ray tracer's resolution
    // and captures it as the target, so 6 shows it and H shows the difference.
    bool captureUnityPending;

    [ContextMenu("Capture Unity Render As Target")]
    public void CaptureUnityRender()
    {
        if (mainView == null || rtCam == null) return;
        Camera c = rtCam.GetComponent<Camera>();
        if (c == null) return;
        int w = mainView.width, h = mainView.height;
        RenderTexture rt = RenderTexture.GetTemporary(w, h, 24);
        RenderTexture prevTarget = c.targetTexture, prevActive = RenderTexture.active;
        c.targetTexture = rt;
        c.Render();
        RenderTexture.active = rt;
        Texture2D tex = new Texture2D(w, h, TextureFormat.RGBA32, false);
        tex.ReadPixels(new Rect(0, 0, w, h), 0, 0);
        tex.Apply();
        c.targetTexture = prevTarget;
        RenderTexture.active = prevActive;
        RenderTexture.ReleaseTemporary(rt);
        comparison.Capture(tex, "Unity built-in render (rasterized)");   // Capture copies the pixels
        Destroy(tex);
        Debug.Log("Unity render captured as target: press 6 to show it, H for the error heatmap");
    }

    [ContextMenu("Clear MSE Reference")]
    public void ClearReference() => comparison.Clear();

    // Blue (cheap) -> green -> red (as many tests as brute force), on a square-root scale
    static Vector3 Heat(float fraction)
    {
        float t = Mathf.Sqrt(Mathf.Clamp01(fraction));
        return t < 0.5f ? Vector3.Lerp(new Vector3(0f, 0f, 0.6f), new Vector3(0f, 0.9f, 0f), t * 2f)
                        : Vector3.Lerp(new Vector3(0f, 0.9f, 0f), new Vector3(1f, 0.1f, 0f), t * 2f - 1f);
    }

    static Vector3 ToVector(RayVector3 v) => new Vector3(v.x, v.y, v.z);
    static Color ToColor(Vector3 c) => new Color(c.x, c.y, c.z, 1f);

    // Log-log plot of MSE against samples, with the 1/N slope Monte Carlo noise should follow
    void DrawErrorPlot()
    {
        if (errorHistory.Count < 2) return;
        const float w = 340f, h = 180f, pad = 30f;
        Rect box = new Rect(Screen.width - w - 10f, Screen.height - h - 40f, w, h);
        GUI.Box(box, GUIContent.none);
        GUI.Label(new Rect(box.x + 6f, box.y + 2f, w - 12f, 20f), "Error vs target (log-log)   white: measured   gray: 1/N");

        float maxN = Mathf.Max(settings.samples, errorHistory[errorHistory.Count - 1].x);
        float first = errorHistory[0].y;
        float lo = float.MaxValue, hi = float.MinValue;
        foreach (Vector2 p in errorHistory)
        {
            if (p.y <= 0f) continue;
            lo = Mathf.Min(lo, p.y);
            hi = Mathf.Max(hi, p.y);
        }
        if (first > 0f) { lo = Mathf.Min(lo, first / maxN); hi = Mathf.Max(hi, first); }
        if (!(hi > lo)) return;
        float logLo = Mathf.Log10(lo), logHi = Mathf.Log10(hi);
        Rect plot = new Rect(box.x + pad + 20f, box.y + 26f, w - pad - 34f, h - 26f - pad);
        float logMaxN = Mathf.Log(Mathf.Max(2f, maxN));

        Color old = GUI.color;
        GUI.color = new Color(1f, 1f, 1f, 0.35f);
        GUI.DrawTexture(new Rect(plot.x, plot.yMax, plot.width, 1f), Texture2D.whiteTexture);
        GUI.DrawTexture(new Rect(plot.x, plot.y, 1f, plot.height), Texture2D.whiteTexture);
        if (first > 0f)
            for (int i = 0; i <= 60; i++)
            {
                float n = Mathf.Pow(maxN, i / 60f);
                Vector2 q = PlotPoint(plot, logMaxN, logLo, logHi, n, first / n);
                GUI.DrawTexture(new Rect(q.x - 1f, q.y - 1f, 2f, 2f), Texture2D.whiteTexture);
            }
        GUI.color = Color.white;
        foreach (Vector2 p in errorHistory)
        {
            if (p.y <= 0f) continue;
            Vector2 q = PlotPoint(plot, logMaxN, logLo, logHi, p.x, p.y);
            GUI.DrawTexture(new Rect(q.x - 1.5f, q.y - 1.5f, 3f, 3f), Texture2D.whiteTexture);
        }
        GUI.color = old;
        GUI.Label(new Rect(plot.x - 4f, plot.yMax + 2f, 80f, 20f), "1");
        GUI.Label(new Rect(plot.xMax - 70f, plot.yMax + 2f, 80f, 20f), $"{maxN:F0} samples");
        GUI.Label(new Rect(box.x + 4f, plot.y - 8f, 60f, 20f), $"{hi:0.0e0}");
        GUI.Label(new Rect(box.x + 4f, plot.yMax - 12f, 60f, 20f), $"{lo:0.0e0}");
        GUI.Label(new Rect(box.x + 4f, plot.y + plot.height / 2f - 10f, 40f, 20f), "MSE");
    }

    static Vector2 PlotPoint(Rect plot, float logMaxN, float logLo, float logHi, float n, float mse)
    {
        return new Vector2(plot.x + plot.width * Mathf.Log(n) / logMaxN,
                           plot.yMax - plot.height * (Mathf.Log10(mse) - logLo) / (logHi - logLo));
    }

    void OnGUI()
    {
        if (flatView == null || mainView == null)
            return;

        Event e = Event.current;
        if (e.type == EventType.KeyDown)
        {
            bool handled = true;
            if (e.keyCode == KeyCode.Tab) showComparison = !showComparison;
            else if (e.keyCode == KeyCode.R) { sceneDirty = true; dirty = true; }
            else if (e.keyCode == KeyCode.C) CaptureReference();
            else if (e.keyCode == KeyCode.U) captureUnityPending = true;   // rendered in Update, not OnGUI
            else if (e.keyCode == KeyCode.X) ClearReference();
            else if (e.keyCode == KeyCode.H) settings.showErrorHeatmap = !settings.showErrorHeatmap;
            else if (e.keyCode == KeyCode.Alpha6) settings.showTarget = !settings.showTarget;
            else if (e.keyCode == KeyCode.Alpha7) RunNoiseExperiment();
            else if (e.keyCode >= KeyCode.Alpha1 && e.keyCode <= KeyCode.Alpha5 && settings.renderer == RendererKind.FakePGA)
            {
                settings.viewMode = (ViewMode)(e.keyCode - KeyCode.Alpha1);
                dirty = true;
            }
            else handled = false;
            if (handled) e.Use();
        }

        // Opaque backdrop so the live camera view does not show around the image
        Rect screen = new Rect(0, 0, Screen.width, Screen.height);
        GUI.DrawTexture(screen, Texture2D.blackTexture, ScaleMode.StretchToFill);

        Texture2D shown = mainView;
        string showing = "";
        if (settings.showTarget && comparison.ReferenceTexture != null)
        {
            shown = comparison.ReferenceTexture;
            showing = "   SHOWING TARGET IMAGE (6: back to current render)";
        }
        else if (settings.showErrorHeatmap && comparison.Valid)
        {
            shown = comparison.Heatmap;
            showing = "   (showing error heatmap)";
        }
        else if (settings.showTarget)
        {
            showing = "   No target captured yet: press C";
        }
        if (!showComparison)
        {
            GUI.DrawTexture(screen, shown, ScaleMode.ScaleToFit);
        }
        else
        {
            Rect left = new Rect(0, 0, Screen.width / 2f, Screen.height);
            Rect right = new Rect(Screen.width / 2f, 0, Screen.width / 2f, Screen.height);
            GUI.DrawTexture(left, flatView, ScaleMode.ScaleToFit);
            GUI.DrawTexture(right, shown, ScaleMode.ScaleToFit);
        }

        if (settings.showMetrics)
        {
            string progress = settings.viewMode == ViewMode.PathTraced
                ? $"Sample {samplesDone}/{settings.samples}   {lastSampleMs:F0} ms/sample   {totalMs / 1000f:F1} s total"
                : "Diagnostic view of FakePGA's primary rays";
            if (experiment == Experiment.BuildingTarget)
                progress = $"Noise experiment: building the converged target, sample {samplesDone}/{settings.samples}";
            else if (experiment == Experiment.Measuring)
                progress = $"Noise experiment: measuring, sample {samplesDone}/{settings.samples}   {lastSampleMs:F0} ms/sample";
            if (settings.renderer != RendererKind.FakePGA)
            {
                string title = settings.renderer == RendererKind.FpgaSimulation ? "FPGA renderer (RTL simulation): " : "FPGA renderer (board): ";
                string status = fpgaStatus;
                if (fpgaJob != null && !fpgaJob.Finished)
                    status += $"   {(System.DateTime.Now - fpgaJob.Started).TotalSeconds:F0} s";
                comparison.DrawPanel(title + ConfigLabel(), status + showing + "   Tab: FakePGA | FPGA");
            }
            else
                comparison.DrawPanel("FakePGA renderer: " + ConfigLabel(), progress + showing);
            DrawErrorPlot();
        }
        GUI.Label(new Rect(15, Screen.height - 28, Screen.width - 30, 22),
                  "1 Path traced  2 Material  3 Normals  4 Depth  5 Traversal cost  6 Target image  7 Noise experiment   Tab side by side   R restart   C capture target   X clear   H heatmap   Right mouse + WASD/QE: fly");
    }
}
