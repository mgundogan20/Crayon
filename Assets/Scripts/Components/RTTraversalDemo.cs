using System.Collections;
using System.Collections.Generic;
using System.IO;
using UnityEngine;

// Side-by-side demo of the ray-tracing accelerator against FakePGA, its software reference.
//
// Both renderers draw the same scene from the same camera, continuously:
//  - FPGA: the accelerator on a programmed Nexys A7 board, driven over USB by FpgaBoardClient
//    (no Python needed). The scene is uploaded once; every camera move sends one render command
//    and reads the averaged frame back. While a new frame renders, the previous one stays on screen.
//    In the Editor the RTL simulation (Verilator) can stand in for the board.
//  - FakePGA: the same path tracer in C# on the CPU (FakePGACore.TracePixel on every core),
//    progressively: it restarts at once when the camera moves and refines one sample per frame.
// With "Use FPGA settings" on (the default), FakePGA renders exactly the FPGA's image (same
// resolution, samples, seeds, bounces, and 8-bit averaging), so timings compare like for like and
// the Difference view shows how closely the hardware matches the software.
//
// The UI (main menu, timing bar, view toggles) is in RTTraversalDemoUI.cs. Keys: Space toggles
// FPGA / FakePGA, Tab side by side, H difference, R re-render, Esc menu; right mouse + WASD/QE to walk.
public partial class RTTraversalDemo : MonoBehaviour
{
    public enum ViewMode
    {
        PathTraced,      // FakePGA's path tracer, progressively averaged
        MaterialColor,   // closest hit's diffuse + emission
        ShadingNormal,   // interpolated shading normal mapped to RGB
        Depth,           // distance to the closest hit, white = near
        TraversalCost    // BVH slab + triangle tests of the primary ray (blue = cheap, red = expensive)
    }

    public enum FpgaSource
    {
        Board,           // a programmed Nexys board over USB-UART
        RtlSimulation    // the accelerator's Verilog in Verilator (Editor only; minutes per frame)
    }

    [System.Serializable]
    public class Settings
    {
        [Header("Scene")]
        [Tooltip("Scene Objects: the RTObjects in this Unity scene. The others are presets built at runtime.")]
        public DemoScenes.Preset scene = DemoScenes.Preset.SceneObjects;
        [Tooltip("Seed of the first sample; sample k uses seed + k on both renderers.")]
        public uint seed = 1;

        [Header("FPGA")]
        public FpgaSource fpgaSource = FpgaSource.Board;
        [Tooltip("Serial port of the board; empty finds it automatically.")]
        public string boardPort = "";
        [Tooltip("Rows of the FPGA frame; width follows the window. The frame buffer holds 16,384 pixels.")]
        [Range(8, FpgaProtocol.MaxSide)] public int fpgaHeight = 72;
        [Tooltip("Samples per pixel, rendered and averaged on the chip.")]
        [Range(1, FpgaProtocol.MaxSamples)] public int fpgaSamples = 8;
        [Range(0, FpgaProtocol.MaxBounces)] public int fpgaBounces = 3;
        public bool fpgaShadowRays = true;

        [Header("FakePGA")]
        [Tooltip("Render FakePGA with the FPGA's resolution, samples, bounces, and shadow rays (fair comparison).")]
        public bool matchFpga = true;
        [Tooltip("Rows of the FakePGA image when not matching the FPGA.")]
        [Range(16, 720)] public int height = 180;
        [Range(1, 4096)] public int samples = 64;
        [Range(0, 7)] public int bounces = 3;
        public bool shadowRays = true;
        [Tooltip("Add one sample per frame and show the image as it converges.")]
        public bool progressive = true;
        [Tooltip("Trace on every CPU thread (Parallel.For), or on one thread like a plain software renderer.")]
        public bool multithreaded = true;
        public ViewMode viewMode = ViewMode.PathTraced;
        [Tooltip("Distance shown as black in Depth view.")]
        [Min(0.1f)] public float maxDepth = 15f;

        [Header("Demo")]
        [Tooltip("Open the main menu at start.")]
        public bool startInMenu = true;
        [Tooltip("Hold the right mouse button to look, WASD to move, Q/E down/up, Shift faster.")]
        public bool flyCamera = true;
    }

    public GameObject rtCam;
    public Settings settings = new Settings();

    // ---------------------------------------------------------------- scene
    readonly List<RTObject> meshes = new List<RTObject>();
    RtScene scene;
    long sceneVersion;
    byte[] sceneLoad;                  // FpgaProtocol.EncodeLoad(scene)
    bool sceneDirty = true;
    DemoScenes.Preset builtPreset = DemoScenes.Preset.SceneObjects;
    GameObject presetRoot;
    readonly List<GameObject> sceneObjects = new List<GameObject>();
    Vector3 cameraStartPosition;
    Quaternion cameraStartRotation;
    float cameraStartFov = 60f;
    CamControl camControl;

    // A "view" is one camera pose with one set of settings; both renderers tag their frames with it
    int viewVersion;
    bool viewDirty = true;
    int lastScreenW, lastScreenH;

    // ---------------------------------------------------------------- FakePGA (CPU)
    RtCamera fakeCam;
    int fakeW, fakeH, fakeTarget, fakeSamples, fakeView = -1;
    bool fakeMatched;
    Color[] fakeSum;                   // float average (own settings)
    int[] fakeByteSum;                 // 8-bit sums, averaged like the FPGA (matched settings)
    bool fakeHasImage;                 // fakeTex holds a rendered image (possibly of a previous view)
    double fakeComputeMs;              // wall clock spent tracing the current view's samples so far
    double fakeSampleMs = -1;          // wall clock of the latest sample (also from views since left)
    double fakeResolveMs;              // wall clock to average the samples into the final 8-bit image
    double fakeFrameMs = -1;           // full-frame time: measured, or projected from the samples done
    Texture2D fakeTex;
    System.Threading.Tasks.Task<FakeJob> fakeTask;   // samples being traced on worker threads

    sealed class FakeJob
    {
        public int view, samples;
        public double traceMs, resolveMs;
        public Color32[] pixels;
    }
    bool FakeComplete => fakeSamples >= fakeTarget;

    // ---------------------------------------------------------------- FPGA
    FpgaBoardClient board;
    int fpgaW, fpgaH;
    Texture2D fpgaTex;
    bool fpgaHasFrame, fpgaWanted;
    int fpgaFrameView = -1;
    FpgaBoardClient.Result lastFpga;
    string fpgaProblem;                // why there is no current FPGA frame (null if fine)
    float nextBoardRetry;
    FpgaJob simJob;
    int simView;
    string FpgaDir => Path.GetFullPath(Path.Combine(Application.dataPath, "..", "FpgaExport", "demo"));
    string RepoRoot => Path.GetFullPath(Path.Combine(Application.dataPath, ".."));

    // FPGA frame vs FakePGA image of the same view (matched settings only)
    readonly RenderComparison difference = new RenderComparison();
    bool differenceValid;
    string differenceNote = "";

    public FpgaBoardClient Board => board;

    IEnumerator Start()
    {
        yield return null;   // MaterialBox and RTObject have run Awake
        foreach (RTObject obj in Object.FindObjectsByType<RTObject>(FindObjectsSortMode.None))
            sceneObjects.Add(obj.gameObject);
        if (rtCam == null) rtCam = GameObject.FindWithTag("RTcam");
        if (rtCam == null)
        {
            Debug.LogError("No camera tagged RTcam");
            yield break;
        }
        cameraStartPosition = rtCam.transform.position;
        cameraStartRotation = rtCam.transform.rotation;
        Camera c = rtCam.GetComponent<Camera>();
        if (c != null) cameraStartFov = c.fieldOfView;
        if (settings.flyCamera)
        {
            camControl = rtCam.GetComponent<CamControl>();
            if (camControl == null) camControl = rtCam.AddComponent<CamControl>();
        }
        board = new FpgaBoardClient(settings.boardPort);   // finds the board in the background
        menuOpen = settings.startInMenu;
        display = DisplayMode.Fpga;
        // Build the scene now, so the menu can show its size and whether it fits on the FPGA
        ApplyScenePreset();
        EnsureScene();
        ComputeResolutions();
        ApplySettings();
    }

    void OnDestroy()
    {
        board?.Dispose();
        board = null;
        simJob?.Cancel();
        if (fakeTex != null) Destroy(fakeTex);
        if (fpgaTex != null) Destroy(fpgaTex);
    }

    void OnValidate()
    {
        if (Application.isPlaying) viewDirty = true;
    }

    // Call after any setting change; the scene is gathered again only when it may have changed
    public void ApplySettings(bool rebuildScene = false)
    {
        if (rebuildScene) sceneDirty = true;
        viewDirty = true;
    }

    public void Rerender()
    {
        viewDirty = true;
    }

    void Update()
    {
        if (rtCam == null || board == null) return;
        if (camControl != null) camControl.enabled = !menuOpen;
        PollBoard();
        PollSimulation();
        if (fakeTask != null && fakeTask.IsCompleted) FinishFakeJob();
        if (menuOpen) return;   // nothing renders behind the menu

        if (rtCam.transform.hasChanged || Screen.width != lastScreenW || Screen.height != lastScreenH)
            viewDirty = true;
        if (viewDirty) StartView();
        if (scene == null) return;

        // FakePGA on worker threads: one sample per job (progressive), or the whole image at once.
        // The UI keeps running meanwhile, so neither renderer waits on the other.
        if (fakeTask == null && fakeView == viewVersion && !FakeComplete && settings.viewMode == ViewMode.PathTraced)
            StartFakeJob();

        // FPGA board: send every new view at once. The board client renders the newest one as soon
        // as it finishes the current frame, without waiting for Unity's next frame.
        if (settings.fpgaSource == FpgaSource.Board && fpgaWanted &&
            (board.Connected || Time.unscaledTime >= nextBoardRetry))
            SubmitFpga();
    }

    // A new camera pose or new settings: restart FakePGA, ask the FPGA for a new frame
    void StartView()
    {
        viewDirty = false;
        rtCam.transform.hasChanged = false;
        lastScreenW = Screen.width;
        lastScreenH = Screen.height;
        viewVersion++;

        ApplyScenePreset();
        if (!EnsureScene()) return;

        ComputeResolutions();
        RestartFake();
        if (settings.fpgaSource == FpgaSource.Board)
        {
            fpgaWanted = true;
        }
        else if (startSimulationRequested)
        {
            startSimulationRequested = false;
            StartSimulation();
        }
        differenceValid = false;
        differenceNote = "Waiting for both renders of this view";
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

    // Gathers the scene exactly as FakePGA does, builds its BVH and the FPGA's load command
    bool EnsureScene()
    {
        if (scene != null && !sceneDirty) return true;
        sceneDirty = false;
        scene = null;
        sceneLoad = null;
        if (RTObject.materials.Count == 0)
        {
            sceneProblem = "No materials: the scene needs a MaterialBox (index 0 is the background).";
            return false;
        }
        RtScene s = FakePGA.GatherScene(meshes, out _);
        if (s.triangles.Length == 0)
        {
            sceneProblem = "The scene has no triangles (check the RTObject components).";
            return false;
        }
        s.nodes = BvhCore.Build(s.triangles);
        scene = s;
        sceneProblem = null;
        sceneVersion++;
        fpgaProblem = null;
        fpgaHasFrame = false;   // a frame of the previous scene would be misleading
        try
        {
            sceneLoad = FpgaProtocol.EncodeLoad(scene);
        }
        catch (System.Exception ex)
        {
            sceneLoad = null;
            fpgaProblem = "This scene cannot be sent to the FPGA: " + ex.Message;
        }
        return true;
    }

    string sceneProblem;

    // Image aspect follows the area the image is drawn in; the FPGA frame must fit its frame buffer
    void ComputeResolutions()
    {
        Rect area = ImageAreaPixels();
        float aspect = area.height > 1f ? area.width / area.height : 16f / 9f;
        FpgaResolution(settings.fpgaHeight, aspect, out fpgaW, out fpgaH);
        fakeMatched = settings.matchFpga && settings.viewMode == ViewMode.PathTraced;
        if (settings.matchFpga)
        {
            fakeW = fpgaW;
            fakeH = fpgaH;
        }
        else
        {
            fakeH = Mathf.Max(1, settings.height);
            fakeW = Mathf.Max(1, Mathf.RoundToInt(fakeH * aspect));
        }
    }

    public static void FpgaResolution(int rows, float aspect, out int w, out int h)
    {
        h = Mathf.Clamp(rows, 8, FpgaProtocol.MaxSide);
        w = Mathf.Clamp(Mathf.RoundToInt(h * aspect), 8, FpgaProtocol.MaxSide);
        while (w * h > FpgaProtocol.MaxPixels)
        {
            h--;
            w = Mathf.Clamp(Mathf.RoundToInt(h * aspect), 8, FpgaProtocol.MaxSide);
        }
    }

    RtCamera CameraAt(int w, int h)
    {
        Camera unityCamera = rtCam.GetComponent<Camera>();
        return FakePGA.CameraFrom(rtCam, unityCamera != null ? unityCamera.fieldOfView : 60f, w, h);
    }

    int FakeBounces => settings.matchFpga ? settings.fpgaBounces : settings.bounces;
    bool FakeShadows => settings.matchFpga ? settings.fpgaShadowRays : settings.shadowRays;
    int FakeTargetSamples => settings.matchFpga ? settings.fpgaSamples : settings.samples;

    // ---------------------------------------------------------------- FakePGA

    void RestartFake()
    {
        fakeCam = CameraAt(fakeW, fakeH);
        Texture2D before = fakeTex;
        EnsureTexture(ref fakeTex, fakeW, fakeH);
        if (fakeTex != before) fakeHasImage = false;   // new size: nothing to show until the first sample
        fakeView = viewVersion;
        fakeSamples = 0;
        fakeComputeMs = 0;
        int n = fakeW * fakeH;
        if (settings.viewMode != ViewMode.PathTraced)
        {
            fakeTarget = 1;
            var sw = System.Diagnostics.Stopwatch.StartNew();
            RenderDiagnosticView();
            fakeComputeMs = sw.Elapsed.TotalMilliseconds;
            fakeSamples = 1;
            fakeFrameMs = fakeComputeMs;
            fakeHasImage = true;
            return;
        }
        fakeTarget = Mathf.Max(1, FakeTargetSamples);
        if (fakeMatched) fakeByteSum = new int[n * 3];
        else fakeSum = new Color[n];
    }

    // Traces the next sample(s) on worker threads: FakePGACore.TracePixel with seed + sample index on
    // every pixel, then averages all samples so far into the 8-bit image. Everything the job uses is
    // captured here, so a view change while it runs only makes its result stale.
    void StartFakeJob()
    {
        int count = settings.progressive ? 1 : fakeTarget - fakeSamples;
        uint firstSeed = settings.seed + (uint)fakeSamples;
        int before = fakeSamples;
        int bounces = FakeBounces;
        bool shadows = FakeShadows;
        RtCamera c = fakeCam;
        RtScene s = scene;
        int w = fakeW, n = fakeW * fakeH;
        bool matched = fakeMatched;
        int[] bytes = fakeByteSum;
        Color[] sums = fakeSum;
        int view = fakeView;
        // One thread: the same work, run as a plain loop over the pixels
        var options = new System.Threading.Tasks.ParallelOptions
        {
            MaxDegreeOfParallelism = settings.multithreaded ? -1 : 1,
        };

        fakeTask = System.Threading.Tasks.Task.Run(() =>
        {
            var job = new FakeJob { view = view, samples = count };
            var sw = System.Diagnostics.Stopwatch.StartNew();
            for (int k = 0; k < count; k++)
            {
                uint seed = firstSeed + (uint)k;
                System.Threading.Tasks.Parallel.For(0, n, options, i =>
                {
                    RayVector3 col = FakePGACore.TracePixel(c, s, bounces, shadows, i % w, i / w, seed);
                    if (matched)
                    {
                        // Each sample rounded to 8 bits, as one FPGA pass stores it
                        bytes[3 * i] += FakePGACore.ToByte(col.x);
                        bytes[3 * i + 1] += FakePGACore.ToByte(col.y);
                        bytes[3 * i + 2] += FakePGACore.ToByte(col.z);
                    }
                    else
                    {
                        sums[i] += new Color(col.x, col.y, col.z, 1f);
                    }
                });
            }
            job.traceMs = sw.Elapsed.TotalMilliseconds;

            sw.Restart();
            int total = before + count;
            var pixels = new Color32[n];
            if (matched)
            {
                // Rounded average of the 8-bit samples, exactly what the FPGA's frame accumulator returns
                for (int i = 0; i < n; i++)
                    pixels[i] = new Color32((byte)((bytes[3 * i] + total / 2) / total), (byte)((bytes[3 * i + 1] + total / 2) / total),
                                            (byte)((bytes[3 * i + 2] + total / 2) / total), 255);
            }
            else
            {
                float inv = 1f / total;
                for (int i = 0; i < n; i++)
                {
                    Color a = sums[i] * inv;
                    pixels[i] = new Color32(FakePGACore.ToByte(a.r), FakePGACore.ToByte(a.g), FakePGACore.ToByte(a.b), 255);
                }
            }
            job.resolveMs = sw.Elapsed.TotalMilliseconds;
            job.pixels = pixels;
            return job;
        });
    }

    void FinishFakeJob()
    {
        System.Threading.Tasks.Task<FakeJob> task = fakeTask;
        fakeTask = null;
        if (task.IsFaulted)
        {
            Debug.LogException(task.Exception);
            return;
        }
        FakeJob job = task.Result;
        if (settings.viewMode != ViewMode.PathTraced) return;   // switched to a diagnostic view meanwhile
        fakeSampleMs = job.traceMs / job.samples;
        fakeResolveMs = job.resolveMs;
        if (job.view == fakeView)
        {
            fakeSamples += job.samples;
            fakeComputeMs += job.traceMs;
        }
        // Projected until every sample is in: per-sample time x samples, plus one final average
        fakeFrameMs = (fakeSamples > 0 ? fakeComputeMs / fakeSamples : fakeSampleMs) * fakeTarget + fakeResolveMs;

        // A job for a view the camera has since left is still the latest image: show it (as the FPGA
        // keeps its last frame) but do not count it toward the new view
        if (fakeTex != null && job.pixels.Length == fakeTex.width * fakeTex.height &&
            (job.view == fakeView || fakeSamples == 0))
        {
            fakeTex.SetPixels32(job.pixels);
            fakeTex.Apply();
            fakeHasImage = true;
        }
        if (job.view == fakeView && FakeComplete) UpdateDifference();
    }

    // Material colors, normals, depth, or BVH cost from FakePGA's own primary rays
    void RenderDiagnosticView()
    {
        RtCamera c = fakeCam;
        RtScene s = scene;
        ViewMode mode = settings.viewMode;
        float maxDepth = settings.maxDepth;
        uint seed = settings.seed;
        int w = fakeW;
        int triangleCount = scene.triangles.Length;
        var pixels = new Color[fakeW * fakeH];
        System.Threading.Tasks.Parallel.For(0, pixels.Length, i =>
        {
            RtRayState ray = FakePGACore.GeneratePrimary(c, i % w, i / w, seed);
            float t = FakePGACore.FarDistance;
            int boxTests = 0, triangleTests = 0;
            int tri = BvhCore.ClosestHit(s.nodes, s.triangles, ray.origin, ray.direction, ref t,
                                         out float u, out float v, ref boxTests, ref triangleTests);
            switch (mode)
            {
                case ViewMode.MaterialColor:
                    RtMaterial m = tri >= 0 ? s.materials[s.triangles[tri].material] : s.materials[0];
                    pixels[i] = tri >= 0 ? ToColor(ToVector(m.diffuse) + ToVector(m.emission)) : ToColor(ToVector(m.emission));
                    break;
                case ViewMode.ShadingNormal:
                    pixels[i] = tri >= 0
                        ? ToColor(ToVector(BvhCore.MakeHit(s.triangles[tri], ray.origin, ray.direction, t, u, v).shadingNormal) * 0.5f + Vector3.one * 0.5f)
                        : Color.black;
                    break;
                case ViewMode.Depth:
                    pixels[i] = tri >= 0 ? ToColor(Vector3.one * Mathf.Clamp01(1f - t / maxDepth)) : Color.black;
                    break;
                default:
                    // Relative to brute force: every triangle tested
                    pixels[i] = ToColor(Heat((float)(boxTests + triangleTests) / Mathf.Max(1, triangleCount)));
                    break;
            }
        });
        fakeTex.SetPixels(pixels);
        fakeTex.Apply();
    }

    // ---------------------------------------------------------------- FPGA board

    void SubmitFpga()
    {
        fpgaWanted = false;
        if (scene == null) return;
        if (sceneLoad == null)
        {
            fpgaProblem ??= "This scene cannot be sent to the FPGA.";
            return;
        }
        RtCamera cam = CameraAt(fpgaW, fpgaH);
        string limits = FpgaProtocol.CheckLimits(scene, cam, settings.fpgaBounces, settings.fpgaSamples);
        if (limits != null)
        {
            fpgaProblem = "This scene does not fit the FPGA: " + limits;
            return;
        }
        board.Submit(new FpgaBoardClient.Request
        {
            tag = viewVersion,
            sceneVersion = sceneVersion,
            load = sceneLoad,
            render = FpgaProtocol.EncodeRender(cam, settings.fpgaBounces, settings.fpgaShadowRays, settings.seed,
                                               settings.fpgaSamples),
            width = fpgaW,
            height = fpgaH,
            samples = settings.fpgaSamples,
        });
        fpgaProblem = null;
    }

    void PollBoard()
    {
        if (!board.TryTakeResult(out FpgaBoardClient.Result r)) return;
        if (r.error != null)
        {
            fpgaProblem = r.error;
            nextBoardRetry = Time.unscaledTime + 3f;   // retry on the next view change, at most every 3 s
            return;
        }
        ShowFpgaFrame(r.rgb, r.width, r.height, r.tag);
        lastFpga = r;
    }

    void ShowFpgaFrame(byte[] rgb, int w, int h, int view)
    {
        EnsureTexture(ref fpgaTex, w, h);
        var pixels = new Color32[w * h];
        for (int i = 0; i < pixels.Length; i++)
            pixels[i] = new Color32(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2], 255);
        fpgaTex.SetPixels32(pixels);
        fpgaTex.Apply();
        fpgaHasFrame = true;
        fpgaFrameView = view;
        fpgaProblem = null;
        UpdateDifference();
    }

    public void ReconnectBoard(string port)
    {
        settings.boardPort = port ?? "";
        board.Connect(port);
        fpgaProblem = null;
        nextBoardRetry = 0f;
        fpgaWanted = true;
    }

    public bool FpgaFrameIsCurrent => fpgaHasFrame && fpgaFrameView == viewVersion;

    // ---------------------------------------------------------------- RTL simulation (Editor)

    bool startSimulationRequested;

    public void RequestSimulation()
    {
        startSimulationRequested = true;
        viewDirty = true;
    }

    void StartSimulation()
    {
        simJob?.Cancel();
        simJob = null;
        if (!Application.isEditor || scene == null) return;
        RtCamera cam = CameraAt(fpgaW, fpgaH);
        try
        {
            FpgaExport.Write(FpgaDir, scene, cam, settings.fpgaBounces, settings.fpgaShadowRays, settings.seed,
                             settings.fpgaSamples);
            simJob = FpgaJob.StartSimulation(RepoRoot, FpgaDir);
            simView = viewVersion;
            simW = fpgaW;
            simH = fpgaH;
            simSamples = settings.fpgaSamples;
            fpgaProblem = null;
        }
        catch (System.Exception ex)
        {
            fpgaProblem = "Could not start the RTL simulation: " + ex.Message;
        }
    }

    int simW, simH, simSamples;
    public bool SimulationRunning => simJob != null && !simJob.Finished;
    public float SimulationSeconds => simJob != null ? (float)(System.DateTime.Now - simJob.Started).TotalSeconds : 0f;

    void PollSimulation()
    {
        if (simJob == null || !simJob.Finished) return;
        FpgaJob job = simJob;
        simJob = null;
        string hex = Path.Combine(FpgaDir, "fpga_rgb.hex");
        if (!File.Exists(hex))
        {
            string[] lines = job.Output.Split(new[] { '\n' }, System.StringSplitOptions.RemoveEmptyEntries);
            fpgaProblem = "The RTL simulation failed: " + (lines.Length > 0 ? lines[lines.Length - 1].Trim() : "no output");
            Debug.LogError("RTL simulation output:\n" + job.Output);
            return;
        }
        ShowFpgaFrame(FpgaExport.ReadRgbHex(hex, simW * simH), simW, simH, simView);
        lastFpga = new FpgaBoardClient.Result
        {
            cycles = job.RenderCycles() ?? 0, width = simW, height = simH, samples = simSamples, roundTripMs = -1,
        };
    }

    // ---------------------------------------------------------------- difference

    void UpdateDifference()
    {
        differenceValid = false;
        if (!settings.matchFpga || settings.viewMode != ViewMode.PathTraced)
        {
            differenceNote = "Turn on \"Use the FPGA's settings\" in the menu to compare";
            return;
        }
        if (!fpgaHasFrame || fakeTex == null || !FakeComplete || fpgaFrameView != fakeView)
        {
            differenceNote = "Waiting for both renders of this view";
            return;
        }
        if (fpgaTex.width != fakeTex.width || fpgaTex.height != fakeTex.height)
        {
            differenceNote = "The two images have different sizes";
            return;
        }
        difference.Capture(fakeTex, "FakePGA");
        differenceValid = difference.Compare(fpgaTex);
        differenceNote = "";
    }

    // ---------------------------------------------------------------- validation (RTCore menu)

    public bool SceneReady => scene != null;

    // BvhCore.ClosestHit against testing every triangle, on 100 of FakePGA's primary rays from the
    // current camera; returns the number of rays where they disagree
    public int VerifyTraversal()
    {
        if (scene == null) return -1;
        int w = Mathf.Max(fpgaW, 64), h = Mathf.Max(fpgaH, 36);
        RtCamera cam = CameraAt(w, h);
        int errors = 0;
        for (int i = 0; i < 100; i++)
        {
            int x = (i * 73) % w, y = (i * 37) % h;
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

    // ---------------------------------------------------------------- helpers

    static void EnsureTexture(ref Texture2D tex, int w, int h)
    {
        if (tex != null && tex.width == w && tex.height == h) return;
        if (tex != null) Destroy(tex);
        tex = new Texture2D(w, h, TextureFormat.RGBA32, false) { filterMode = FilterMode.Bilinear, wrapMode = TextureWrapMode.Clamp };
    }

    // Blue (cheap) -> green -> red (as many tests as brute force), on a square-root scale
    static Vector3 Heat(float fraction)
    {
        float t = Mathf.Sqrt(Mathf.Clamp01(fraction));
        return t < 0.5f ? Vector3.Lerp(new Vector3(0f, 0f, 0.6f), new Vector3(0f, 0.9f, 0f), t * 2f)
                        : Vector3.Lerp(new Vector3(0f, 0.9f, 0f), new Vector3(1f, 0.1f, 0f), t * 2f - 1f);
    }

    static Vector3 ToVector(RayVector3 v) => new Vector3(v.x, v.y, v.z);
    static Color ToColor(Vector3 c) => new Color(c.x, c.y, c.z, 1f);
}
