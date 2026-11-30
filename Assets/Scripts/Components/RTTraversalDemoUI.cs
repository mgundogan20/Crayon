using System.Collections.Generic;
using UnityEngine;

// The demo's on-screen UI (IMGUI, no assets): a settings menu (scene, FPGA, FakePGA, accelerator
// specs), a top bar with both renderers' frame times and the speedup, view buttons, and captions
// under the images. Laid out in a 1080-pixel-tall virtual screen and scaled to the window.
public partial class RTTraversalDemo
{
    enum DisplayMode { Fpga, FakePGA, SideBySide, Difference }

    DisplayMode display = DisplayMode.Fpga;
    bool menuOpen = true;
    bool startedOnce;
    readonly Vector2[] columnScroll = new Vector2[4];
    List<KeyValuePair<string, string>> ports = new List<KeyValuePair<string, string>>();
    float portsListedAt = -100f;

    const float TopBarHeight = 64f;
    const float BottomBarHeight = 32f;
    const float CaptionHeight = 44f;
    float vw, vh;   // virtual screen size

    static readonly int[] SampleChoices = { 1, 2, 4, 8, 16, 32, 64, 128, 256 };
    static readonly int[] FakeSampleChoices = { 1, 4, 16, 64, 256, 1024 };
    static readonly string[] ViewNames = { "Path traced", "Materials", "Normals", "Depth", "BVH cost" };

    // What the accelerator in FPGA/bitstream/ is (see the BUILD_INFO files and top.v). The clock and
    // link rows show the build detected on the board (FpgaProtocol.Builds).
    static readonly string[,] AcceleratorInfo =
    {
        { "Board", "Digilent Nexys A7-100T" },
        { "FPGA", "Xilinx Artix-7 XC7A100T" },
        { "Core clock", "" },
        { "Host link", "" },
        { "Rays in flight", "32" },
        { "BVH traversal", "2 box tests + 1 triangle test per clock" },
        { "Traversal stack", "32 entries per ray" },
        { "Intersection", "Slab test, Moller-Trumbore" },
        { "Shading", "Diffuse + glossy, shadow rays" },
        { "Random numbers", "Hash of pixel, seed, bounce" },
        { "Arithmetic", "Q16.16 fixed point" },
        { "Frame buffer", "16,384 px (max 256 per side)" },
        { "Samples / pixel", "1-256" },
        { "Bounces", "0-7" },
        { "Scene capacity", "2,047 tris, 4,095 BVH nodes, 16 materials" },
        { "Logic used", "41.0k LUTs (65%), 29.3k FFs (23%)" },
        { "Memory / DSP", "121.5 BRAM (90%), 237 DSP (99%)" },
        { "On-chip power", "1.46 W" },
    };

    // ---------------------------------------------------------------- layout helpers

    // UI is laid out for an 800 px tall, 1280 px wide virtual screen and scaled to fit, so text
    // stays readable in a small Game view
    static float UiScale() => Mathf.Clamp(Mathf.Min(Screen.height / 800f, Screen.width / 1280f), 0.75f, 3f);

    // Where the image is drawn, in screen pixels (the renderers match its aspect ratio)
    Rect ImageAreaPixels()
    {
        float s = UiScale();
        return new Rect(0f, TopBarHeight * s, Screen.width,
                        Mathf.Max(1f, Screen.height - (TopBarHeight + BottomBarHeight + CaptionHeight) * s));
    }

    Rect ImageArea() => new Rect(0f, TopBarHeight, vw, vh - TopBarHeight - BottomBarHeight);

    static Rect Fit(Rect area, float aspect, float inset = 12f)
    {
        Rect a = new Rect(area.x + inset, area.y + inset, area.width - 2 * inset, area.height - 2 * inset);
        float w = a.width, h = w / aspect;
        if (h > a.height) { h = a.height; w = h * aspect; }
        return new Rect(a.x + (a.width - w) / 2f, a.y + (a.height - h) / 2f, w, h);
    }

    static string Ms(double ms)
    {
        if (ms < 0) return "-";
        if (ms >= 1000) return $"{ms / 1000:0.00} s";
        if (ms >= 100) return $"{ms:0} ms";
        if (ms >= 10) return $"{ms:0.0} ms";
        return $"{ms:0.00} ms";
    }

    // Render time on the chip alone (cycle count at the build's clock)
    double FpgaChipMs => lastFpga != null && lastFpga.cycles > 0 ? lastFpga.cycles * 1e3 / board.ClockHz : -1;

    // The FPGA's frame time as the demo experiences it, measured like FakePGA's: wall clock from
    // sending the camera to having the finished image in PC memory, so it includes all USB traffic
    // (render command, status polls, frame readback). The RTL simulation has no link: chip time.
    double FpgaFrameMs => lastFpga == null ? -1 : lastFpga.roundTripMs > 0 ? lastFpga.roundTripMs : FpgaChipMs;

    int FakeThreads => settings.multithreaded ? SystemInfo.processorCount : 1;

    double FakeFrameMs => fakeFrameMs >= 0 && (fakeSamples > 0 || fakeSampleMs > 0) ? fakeFrameMs : -1;

    // ---------------------------------------------------------------- OnGUI

    void OnGUI()
    {
        DemoStyle.Ensure();
        HandleKeys();

        float s = UiScale();
        vw = Screen.width / s;
        vh = Screen.height / s;
        Matrix4x4 oldMatrix = GUI.matrix;
        GUI.matrix = Matrix4x4.Scale(new Vector3(s, s, 1f));

        GUI.DrawTexture(new Rect(0, 0, vw, vh), DemoStyle.BgTex);
        if (board == null)
        {
            GUI.Label(new Rect(0, vh / 2 - 20, vw, 40), "Loading...", DemoStyle.Centered);
        }
        else
        {
            DrawImages();
            DrawTopBar();
            DrawBottomBar();
            if (menuOpen) DrawMenu();
        }
        GUI.matrix = oldMatrix;
    }

    void HandleKeys()
    {
        Event e = Event.current;
        if (e.type != EventType.KeyDown) return;
        bool used = true;
        switch (e.keyCode)
        {
            case KeyCode.Escape:
                if (menuOpen) CloseMenu(); else menuOpen = true;
                break;
            case KeyCode.Return:
            case KeyCode.KeypadEnter:
                if (menuOpen) CloseMenu(); else used = false;
                break;
            case KeyCode.Space:
                if (menuOpen) { used = false; break; }
                display = display == DisplayMode.Fpga ? DisplayMode.FakePGA : DisplayMode.Fpga;
                break;
            case KeyCode.Tab:
                if (menuOpen) { used = false; break; }
                display = display == DisplayMode.SideBySide ? DisplayMode.Fpga : DisplayMode.SideBySide;
                break;
            case KeyCode.H:
                if (menuOpen) { used = false; break; }
                display = display == DisplayMode.Difference ? DisplayMode.Fpga : DisplayMode.Difference;
                break;
            case KeyCode.R:
                if (menuOpen) { used = false; break; }
                RerenderNow();
                break;
            default:
                used = false;
                break;
        }
        if (used) e.Use();
    }

    void CloseMenu()
    {
        menuOpen = false;
        startedOnce = true;
        RerenderNow();
    }

    void RerenderNow()
    {
        if (settings.fpgaSource == FpgaSource.RtlSimulation) RequestSimulation();
        else Rerender();
    }

    // ---------------------------------------------------------------- images

    void DrawImages()
    {
        Rect area = ImageArea();
        switch (display)
        {
            case DisplayMode.Fpga:
                DrawFrame(area, true);
                break;
            case DisplayMode.FakePGA:
                DrawFrame(area, false);
                break;
            case DisplayMode.SideBySide:
                DrawFrame(new Rect(area.x, area.y, area.width / 2f, area.height), true);
                DrawFrame(new Rect(area.x + area.width / 2f, area.y, area.width / 2f, area.height), false);
                break;
            case DisplayMode.Difference:
                DrawDifference(area);
                break;
        }
    }

    // Image (or placeholder) with a caption underneath
    void DrawFrame(Rect area, bool fpga)
    {
        Texture2D tex = fpga ? (fpgaHasFrame ? fpgaTex : null) : (fakeHasImage ? fakeTex : null);
        Rect imageArea = new Rect(area.x, area.y, area.width, area.height - CaptionHeight);
        float aspect = tex != null ? (float)tex.width / tex.height : imageArea.width / Mathf.Max(1f, imageArea.height);
        Rect r = Fit(imageArea, aspect);
        if (tex != null)
        {
            DemoStyle.Outline(r, DemoStyle.Line);
            GUI.DrawTexture(r, tex, ScaleMode.StretchToFill, false);
        }
        else
        {
            GUI.Box(r, GUIContent.none, DemoStyle.Card_);
            DrawPlaceholder(r, fpga);
        }

        string status = FrameStatus(fpga);
        if (status != null) DemoStyle.DrawTag(r.x + 8, r.y + 8, status);

        GUI.Label(new Rect(r.x - 40, r.yMax + 8, r.width + 80, CaptionHeight - 8),
                  fpga ? FpgaCaption(tex != null) : FakeCaption(), DemoStyle.Caption);
    }

    string FpgaCaption(bool hasFrame)
    {
        string name = settings.fpgaSource == FpgaSource.Board ? "FPGA hardware" : "FPGA, RTL simulation";
        string text = $"Figure 1. {name}";
        if (lastFpga != null && lastFpga.cycles > 0)
        {
            text += $", {lastFpga.width}x{lastFpga.height}, {lastFpga.samples} spp: {Ms(FpgaFrameMs)} per frame";
            if (lastFpga.roundTripMs > 0)
                text += $" including USB ({Ms(FpgaChipMs)} rendering on the chip at {board.ClockHz / 1e6:0} MHz, " +
                        $"{Ms(lastFpga.roundTripMs - FpgaChipMs)} sending the camera and reading the frame back)";
            else
                text += $" on the chip ({lastFpga.cycles:N0} cycles at {board.ClockHz / 1e6:0} MHz, no USB in simulation)";
        }
        text += ".";
        if (hasFrame && fpgaProblem != null) text += " Board problem: " + fpgaProblem;
        return text;
    }

    string FakeCaption()
    {
        string text = $"Figure 2. FakePGA software (C#, {(FakeThreads == 1 ? "1 thread" : FakeThreads + " threads")})";
        if (FakeFrameMs >= 0)
        {
            if (settings.viewMode == ViewMode.PathTraced)
                text += $", {fakeW}x{fakeH}, {fakeTarget} spp: {(FakeComplete ? "" : "~")}{Ms(fakeFrameMs)} per frame " +
                        $"({Ms(fakeSamples > 0 ? fakeComputeMs / fakeSamples : fakeSampleMs)} per sample, " +
                        "wall clock to the finished image)";
            else
                text += $", {fakeW}x{fakeH}, {ViewNames[(int)settings.viewMode].ToLower()} view";
        }
        return text + ".";
    }

    string FrameStatus(bool fpga)
    {
        if (fpga)
        {
            if (settings.fpgaSource == FpgaSource.RtlSimulation)
                return SimulationRunning ? $"Simulating... {SimulationSeconds:0} s" : null;
            switch (board.CurrentPhase)
            {
                case FpgaBoardClient.Phase.Searching: return "Looking for the board...";
                case FpgaBoardClient.Phase.Uploading: return "Uploading scene...";
                case FpgaBoardClient.Phase.Rendering:
                case FpgaBoardClient.Phase.Reading: return fpgaHasFrame ? "Updating..." : "Rendering...";
            }
            if (fpgaHasFrame && !FpgaFrameIsCurrent && fpgaWanted) return "Updating...";
            return null;
        }
        if (settings.viewMode != ViewMode.PathTraced) return null;
        return FakeComplete ? null : $"Sample {fakeSamples} / {fakeTarget}";
    }

    void DrawPlaceholder(Rect r, bool fpga)
    {
        string title, detail;
        if (!fpga)
        {
            title = sceneProblem != null ? "Nothing to render" : "Rendering...";
            detail = sceneProblem ?? "";
        }
        else if (settings.fpgaSource == FpgaSource.RtlSimulation)
        {
            title = SimulationRunning ? "Simulating..." : "RTL simulation";
            detail = fpgaProblem ?? (SimulationRunning ? "First run compiles the RTL (1-3 min)." : "Press R to simulate.");
        }
        else if (fpgaProblem != null)
        {
            title = board.Connected ? "The FPGA can't render this" : "Board not connected";
            detail = fpgaProblem;
        }
        else if (!board.Connected)
        {
            title = "Connecting to the board...";
            detail = board.Message;
        }
        else
        {
            title = "Rendering first frame...";
            detail = "";
        }
        float w = Mathf.Min(r.width - 40, 560);
        GUI.Label(new Rect(r.center.x - w / 2, r.center.y - 50, w, 30), title, DemoStyle.Centered);
        GUI.Label(new Rect(r.center.x - w / 2, r.center.y - 14, w, 60), detail, DemoStyle.CenteredSmall);
        if (fpga && settings.fpgaSource == FpgaSource.Board && !board.Connected)
        {
            if (GUI.Button(new Rect(r.center.x - 130, r.center.y + 50, 120, 32), "Reconnect", DemoStyle.ButtonAccent))
                ReconnectBoard(settings.boardPort);
            if (GUI.Button(new Rect(r.center.x + 10, r.center.y + 50, 120, 32), "Settings", DemoStyle.Button))
                menuOpen = true;
        }
    }

    void DrawDifference(Rect area)
    {
        Rect imageArea = new Rect(area.x, area.y, area.width, area.height - CaptionHeight);
        if (!differenceValid || difference.Heatmap == null)
        {
            Rect r = Fit(imageArea, imageArea.width / Mathf.Max(1f, imageArea.height));
            GUI.Box(r, GUIContent.none, DemoStyle.Card_);
            GUI.Label(new Rect(r.center.x - 300, r.center.y - 40, 600, 30), "Difference: FPGA vs FakePGA", DemoStyle.Centered);
            GUI.Label(new Rect(r.center.x - 300, r.center.y, 600, 60), differenceNote, DemoStyle.CenteredSmall);
            return;
        }
        Texture2D heat = difference.Heatmap;
        Rect img = Fit(imageArea, (float)heat.width / heat.height);
        DemoStyle.Outline(img, DemoStyle.Line);
        GUI.DrawTexture(img, heat, ScaleMode.StretchToFill, false);

        string psnr = float.IsInfinity(difference.Psnr) ? "inf" : difference.Psnr.ToString("0.0");
        string caption = $"Figure 3. Per-pixel difference, FPGA vs FakePGA. PSNR {psnr} dB, " +
                         $"RMS error {100f * Mathf.Sqrt(difference.Mse):0.00}%, " +
                         $"{100f * difference.BadFraction:0.00}% of pixels off by more than 10%.\n" +
                         "Black = identical, yellow = 12% off, red = 25% or more.";
        GUI.Label(new Rect(img.x - 40, img.yMax + 8, img.width + 80, CaptionHeight - 8), caption, DemoStyle.Caption);
    }

    // ---------------------------------------------------------------- top bar

    void DrawTopBar()
    {
        DemoStyle.Fill(new Rect(0, 0, vw, TopBarHeight), DemoStyle.Panel);
        DemoStyle.Fill(new Rect(0, TopBarHeight - 1, vw, 1), DemoStyle.Line);

        const float pad = 16f, buttonW = 104f, buttonH = 32f, gap = 6f;
        GUI.Label(new Rect(pad, 18, 120, 30), "Crayon", DemoStyle.Title);

        // Numbers on one line, board status and scene underneath
        float buttonsW = 5 * buttonW + 4 * gap;
        float x = pad + 120f, w = vw - x - buttonsW - 2 * pad;
        var line = new GUIStyle(DemoStyle.Body) { wordWrap = false, clipping = TextClipping.Clip };
        GUI.Label(new Rect(x, 12, w, 22),
                  $"FPGA (incl. USB): <b>{Ms(FpgaFrameMs)}</b>     FakePGA (CPU, {(FakeThreads == 1 ? "1 thread" : FakeThreads + " threads")}): <b>{Ms(FakeFrameMs)}</b>" +
                  $"     Speedup: <b>{SpeedupText()}</b>     <color=#8a93a6>per frame, wall clock</color>", line);
        var small = new GUIStyle(DemoStyle.Small) { wordWrap = false, clipping = TextClipping.Clip };
        GUI.Label(new Rect(x, 36, w, 20), $"{BoardStatusText()}     {SceneInfoText()}", small);

        // View buttons
        float bx = vw - pad - buttonsW, by = (TopBarHeight - buttonH) / 2f;
        ViewButton(new Rect(bx, by, buttonW, buttonH), DisplayMode.Fpga, "FPGA");
        ViewButton(new Rect(bx + (buttonW + gap), by, buttonW, buttonH), DisplayMode.FakePGA, "FakePGA");
        ViewButton(new Rect(bx + 2 * (buttonW + gap), by, buttonW, buttonH), DisplayMode.SideBySide, "Side by side");
        ViewButton(new Rect(bx + 3 * (buttonW + gap), by, buttonW, buttonH), DisplayMode.Difference, "Difference");
        if (GUI.Button(new Rect(bx + 4 * (buttonW + gap), by, buttonW, buttonH), "Menu", DemoStyle.Button)) menuOpen = true;
    }

    void ViewButton(Rect r, DisplayMode mode, string label)
    {
        bool on = display == mode;
        if (GUI.Toggle(r, on, label, DemoStyle.Option) && !on) display = mode;
    }

    string BoardStatusText()
    {
        if (settings.fpgaSource == FpgaSource.RtlSimulation)
            return SimulationRunning ? $"RTL simulation running ({SimulationSeconds:0} s)" : "Source: RTL simulation (Verilator)";
        if (board.Connected)
            return $"Board: connected on {board.PortName} via {board.LinkKind}, {board.ClockHz / 1e6:0} MHz, {board.Baud / 1e6:0} Mbaud";
        if (board.CurrentPhase == FpgaBoardClient.Phase.Searching) return "Board: searching...";
        return "Board: not connected";
    }

    string SceneInfoText()
    {
        return scene != null
            ? $"Scene: {SceneTitle(settings.scene)}, {scene.triangles.Length:N0} triangles, seed {settings.seed}"
            : $"Scene: {SceneTitle(settings.scene)}";
    }

    // FPGA vs CPU time for the same frame (only meaningful with matching settings)
    string SpeedupText()
    {
        // Both sides measured the same way: wall clock per finished frame, communication included
        double fpgaMs = FpgaFrameMs, fakeMs = FakeFrameMs;
        bool sameWork = lastFpga != null && settings.matchFpga && settings.viewMode == ViewMode.PathTraced &&
                        lastFpga.width == fakeW && lastFpga.height == fakeH && lastFpga.samples == fakeTarget;
        if (!settings.matchFpga) return "n/a (different settings)";
        if (!(fpgaMs > 0 && fakeMs > 0 && sameWork)) return "-";
        double ratio = fakeMs / fpgaMs;
        if (ratio >= 1) return (ratio >= 10 ? $"{ratio:0}x" : $"{ratio:0.0}x") + " (FPGA faster)";
        return (1 / ratio >= 10 ? $"{1 / ratio:0}x" : $"{1 / ratio:0.0}x") + " (CPU faster)";
    }

    void DrawBottomBar()
    {
        float y = vh - BottomBarHeight;
        DemoStyle.Fill(new Rect(0, y, vw, BottomBarHeight), DemoStyle.Panel);
        DemoStyle.Fill(new Rect(0, y, vw, 1), DemoStyle.Line);
        var hint = new GUIStyle(DemoStyle.Small) { alignment = TextAnchor.MiddleLeft, wordWrap = false };
        GUI.Label(new Rect(16, y, vw - 300, BottomBarHeight),
                  "Right mouse: look   WASD: move   Q/E: down/up   Shift: faster   Space: FPGA/FakePGA   " +
                  "Tab: side by side   H: difference   R: re-render   Esc: menu", hint);
        var right = new GUIStyle(hint) { alignment = TextAnchor.MiddleRight };
        GUI.Label(new Rect(vw - 316, y, 300, BottomBarHeight), "Burnt Out Grad Students, EC551", right);
    }

    // ---------------------------------------------------------------- menu

    void DrawMenu()
    {
        GUI.DrawTexture(new Rect(0, 0, vw, vh), DemoStyle.OverlayTex);
        // Centered panel with a maximum size, so it doesn't stretch across wide windows
        float pw = Mathf.Min(vw - 40f, 1240f), ph = Mathf.Min(vh - 40f, 700f);
        Rect panel = new Rect((vw - pw) / 2f, (vh - ph) / 2f, pw, ph);
        GUI.Box(panel, GUIContent.none, DemoStyle.Panel_);

        GUI.Label(new Rect(panel.x + 30, panel.y + 20, 900, 32), "Crayon: FPGA ray tracing", DemoStyle.Title);

        // Footer
        float footerY = panel.yMax - 66;
        DemoStyle.Fill(new Rect(panel.x + 20, footerY - 10, panel.width - 40, 1), DemoStyle.Line);
        string start = startedOnce ? "Back to demo" : "Start demo";
        if (GUI.Button(new Rect(panel.xMax - 210, footerY + 6, 180, 40), start, DemoStyle.ButtonAccent)) CloseMenu();
        GUI.Label(new Rect(panel.xMax - 440, footerY + 16, 220, 24), "Enter: start   Esc: menu",
                  new GUIStyle(DemoStyle.Small) { alignment = TextAnchor.UpperRight });
        GUI.Label(new Rect(panel.x + 30, footerY + 16, 400, 24), "Burnt Out Grad Students, EC551", DemoStyle.Small);
        if (!Application.isEditor && GUI.Button(new Rect(panel.x + 300, footerY + 6, 100, 40), "Quit", DemoStyle.Button))
            Application.Quit();

        // Four columns
        float top = panel.y + 66, bottom = footerY - 20, gap = 12f;
        // Column widths: the accelerator table gets a bit more room so its values don't wrap as much
        float[] weights = { 0.9f, 1.0f, 0.95f, 1.15f };
        float usable = panel.width - 60 - 3 * gap, x = panel.x + 30;
        for (int i = 0; i < 4; i++)
        {
            float colW = usable * weights[i] / 4f;
            Rect col = new Rect(x, top, colW, bottom - top);
            x += colW + gap;
            GUI.Box(col, GUIContent.none, DemoStyle.Card_);
            GUILayout.BeginArea(new Rect(col.x + 14, col.y + 12, col.width - 28, col.height - 20));
            columnScroll[i] = GUILayout.BeginScrollView(columnScroll[i], false, false, GUIStyle.none, GUI.skin.verticalScrollbar);
            switch (i)
            {
                case 0: SceneColumn(); break;
                case 1: FpgaColumn(); break;
                case 2: FakeColumn(); break;
                case 3: AcceleratorColumn(); break;
            }
            GUILayout.EndScrollView();
            GUILayout.EndArea();
        }
    }

    static GUIStyle Colored(GUIStyle s, Color c)
    {
        var copy = new GUIStyle(s);
        copy.normal.textColor = c;
        return copy;
    }

    void ColumnHeader(string title)
    {
        GUILayout.Label(title, new GUIStyle(DemoStyle.Body) { fontSize = 18, fontStyle = FontStyle.Bold });
        GUILayout.Space(4);
    }

    static string SceneTitle(DemoScenes.Preset p)
    {
        switch (p)
        {
            case DemoScenes.Preset.CornellBox: return "Cornell box";
            case DemoScenes.Preset.SmoothnessSpheres: return "Smoothness spheres";
            case DemoScenes.Preset.Simple: return "Simple scene";
            default: return "Shading demo";
        }
    }

    void SceneColumn()
    {
        ColumnHeader("Scene");
        foreach (DemoScenes.Preset p in System.Enum.GetValues(typeof(DemoScenes.Preset)))
        {
            bool on = settings.scene == p;
            var style = new GUIStyle(DemoStyle.Option) { alignment = TextAnchor.MiddleLeft };
            if (GUILayout.Toggle(on, SceneTitle(p), style) && !on)
            {
                settings.scene = p;
                ApplyScenePreset();
                EnsureScene();
                ApplySettings();
            }
        }

        GUILayout.Label("Scene size", DemoStyle.Section);
        if (scene == null)
        {
            GUILayout.Label(sceneProblem ?? "Not built yet", DemoStyle.Small);
        }
        else
        {
            Row("Triangles", $"{scene.triangles.Length:N0} / {FpgaProtocol.MaxTriangles:N0}");
            Row("BVH nodes", $"{scene.nodes.Length:N0} / {FpgaProtocol.MaxNodes:N0}");
            Row("Materials", $"{scene.materials.Length} / {FpgaProtocol.MaxMaterials}");
            Row("Light triangles", $"{scene.lights.Length}");
            RtCamera probe = CameraAt(fpgaW > 0 ? fpgaW : 128, fpgaH > 0 ? fpgaH : 72);
            string limits = FpgaProtocol.CheckLimits(scene, probe, settings.fpgaBounces, settings.fpgaSamples);
            GUILayout.Space(4);
            if (limits == null) GUILayout.Label("Fits on the FPGA", DemoStyle.Small);
            else GUILayout.Label("Too large for the FPGA: " + limits, Colored(DemoStyle.Small, DemoStyle.Bad));
        }

        GUILayout.Label("Random seed", DemoStyle.Section);
        GUILayout.BeginHorizontal();
        if (GUILayout.Button("-", DemoStyle.Button, GUILayout.Width(40)) && settings.seed > 0) { settings.seed--; ApplySettings(); }
        GUILayout.Label(settings.seed.ToString(), new GUIStyle(DemoStyle.Value) { alignment = TextAnchor.MiddleCenter }, GUILayout.Height(32));
        if (GUILayout.Button("+", DemoStyle.Button, GUILayout.Width(40))) { settings.seed++; ApplySettings(); }
        GUILayout.EndHorizontal();
    }

    void FpgaColumn()
    {
        ColumnHeader("FPGA");

        GUILayout.Label("Connection", DemoStyle.Section);
        GUILayout.Label(board.Connected ? $"Connected on {board.PortName}" : board.Message, DemoStyle.Body);

        if (Time.unscaledTime - portsListedAt > 2f)
        {
            ports = WinSerialPort.ListPorts();
            portsListedAt = Time.unscaledTime;
        }
        var names = new List<string> { "Auto" };
        foreach (var p in ports)
            if (!WinSerialPort.IsBluetooth(p.Value)) names.Add(p.Key);
        int current = Mathf.Max(0, names.IndexOf(string.IsNullOrEmpty(settings.boardPort) ? "Auto" : settings.boardPort));
        GUILayout.Label("Port", DemoStyle.Small);
        int picked = GUILayout.SelectionGrid(current, names.ToArray(), Mathf.Min(4, names.Count), DemoStyle.Option);
        if (picked != current) ReconnectBoard(picked == 0 ? "" : names[picked]);
        if (GUILayout.Button("Reconnect", DemoStyle.Button)) ReconnectBoard(settings.boardPort);
        GUILayout.Label("Use the PROG/UART USB port.", DemoStyle.Small);

        if (Application.isEditor)
        {
            GUILayout.Label("Source (editor only)", DemoStyle.Section);
            int src = GUILayout.SelectionGrid((int)settings.fpgaSource, new[] { "Board", "RTL simulation" }, 2, DemoStyle.Option);
            if (src != (int)settings.fpgaSource) { settings.fpgaSource = (FpgaSource)src; ApplySettings(); }
        }

        GUILayout.Label("Image", DemoStyle.Section);
        float aspect = ImageAreaPixels().width / Mathf.Max(1f, ImageAreaPixels().height);
        FpgaResolution(FpgaProtocol.MaxSide, aspect, out _, out int maxRows);
        FpgaResolution(settings.fpgaHeight, aspect, out int w, out int h);
        RowLabel("Resolution", $"{w} x {h}");
        int rows = Mathf.RoundToInt(GUILayout.HorizontalSlider(Mathf.Min(settings.fpgaHeight, maxRows), 8, maxRows, DemoStyle.Slider, DemoStyle.Thumb));
        if (rows != settings.fpgaHeight && rows != Mathf.Min(settings.fpgaHeight, maxRows)) { settings.fpgaHeight = rows; ApplySettings(); }

        RowLabel("Samples per pixel", settings.fpgaSamples.ToString());
        settings.fpgaSamples = Choice(settings.fpgaSamples, SampleChoices, 5);
        RowLabel("Bounces", settings.fpgaBounces.ToString());
        settings.fpgaBounces = Choice(settings.fpgaBounces, new[] { 0, 1, 2, 3, 4, 5, 6, 7 }, 8);
        RowLabel("Shadow rays", settings.fpgaShadowRays ? "on" : "off");
        settings.fpgaShadowRays = OnOff(settings.fpgaShadowRays);
    }

    void FakeColumn()
    {
        ColumnHeader("FakePGA (CPU)");

        GUILayout.Label("Comparison", DemoStyle.Section);
        bool match = GUILayout.Toggle(settings.matchFpga, "Use the FPGA's settings", DemoStyle.Option);
        if (match != settings.matchFpga) { settings.matchFpga = match; ApplySettings(); }
        if (!settings.matchFpga) GUILayout.Label("Timings are not comparable with different settings.", DemoStyle.Small);

        if (!settings.matchFpga)
        {
            GUILayout.Label("Image", DemoStyle.Section);
            float aspect = ImageAreaPixels().width / Mathf.Max(1f, ImageAreaPixels().height);
            RowLabel("Resolution", $"{Mathf.RoundToInt(settings.height * aspect)} x {settings.height}");
            int rows = Mathf.RoundToInt(GUILayout.HorizontalSlider(settings.height, 16, 720, DemoStyle.Slider, DemoStyle.Thumb));
            if (rows != settings.height) { settings.height = rows; ApplySettings(); }
            RowLabel("Samples per pixel", settings.samples.ToString());
            settings.samples = Choice(settings.samples, FakeSampleChoices, 6);
            RowLabel("Bounces", settings.bounces.ToString());
            settings.bounces = Choice(settings.bounces, new[] { 0, 1, 2, 3, 4, 5, 6, 7 }, 8);
            RowLabel("Shadow rays", settings.shadowRays ? "on" : "off");
            settings.shadowRays = OnOff(settings.shadowRays);
        }

        GUILayout.Label("CPU", DemoStyle.Section);
        RowLabel("Threads", FakeThreads.ToString());
        int threads = GUILayout.SelectionGrid(settings.multithreaded ? 0 : 1,
                                              new[] { $"All ({SystemInfo.processorCount})", "Single" }, 2, DemoStyle.Option);
        if (threads != (settings.multithreaded ? 0 : 1)) { settings.multithreaded = threads == 0; ApplySettings(); }

        GUILayout.Label("Display", DemoStyle.Section);
        RowLabel("Progressive", "");
        settings.progressive = OnOff(settings.progressive);
        RowLabel("View", "");
        int view = GUILayout.SelectionGrid((int)settings.viewMode, ViewNames, 2, DemoStyle.Option);
        if (view != (int)settings.viewMode) { settings.viewMode = (ViewMode)view; ApplySettings(); }
        GUILayout.Space(6);
        GUILayout.Label($"{SystemInfo.processorCount} threads, {SystemInfo.processorType}", DemoStyle.Small);
    }

    void AcceleratorColumn()
    {
        ColumnHeader("Accelerator");
        for (int i = 0; i < AcceleratorInfo.GetLength(0); i++)
        {
            string value = AcceleratorInfo[i, 1];
            if (AcceleratorInfo[i, 0] == "Core clock")
                value = board.Connected ? $"{board.ClockHz / 1e6:0} MHz" : "75 or 96 MHz (by bitstream)";
            else if (AcceleratorInfo[i, 0] == "Host link")
                value = board.Connected ? $"USB-UART, {board.Baud / 1e6:0} Mbaud" : "USB-UART, 3 or 12 Mbaud";
            Row(AcceleratorInfo[i, 0], value);
        }
    }

    // ---------------------------------------------------------------- small widgets

    void Row(string key, string value)
    {
        GUILayout.BeginHorizontal();
        GUILayout.Label(key, DemoStyle.Small, GUILayout.Width(110));
        GUILayout.Label(value, DemoStyle.Body);
        GUILayout.EndHorizontal();
    }

    void RowLabel(string key, string value)
    {
        GUILayout.Space(4);
        GUILayout.BeginHorizontal();
        GUILayout.Label(key, NoWrap(DemoStyle.Body));
        GUILayout.FlexibleSpace();
        GUILayout.Label(value, NoWrap(DemoStyle.Value));
        GUILayout.EndHorizontal();
    }

    static GUIStyle NoWrap(GUIStyle s) => new GUIStyle(s) { wordWrap = false };

    int Choice(int value, int[] choices, int perRow)
    {
        int index = System.Array.IndexOf(choices, value);
        var labels = new string[choices.Length];
        for (int i = 0; i < choices.Length; i++) labels[i] = choices[i].ToString();
        int picked = GUILayout.SelectionGrid(index, labels, perRow, DemoStyle.Option);
        if (picked != index && picked >= 0)
        {
            ApplySettings();
            return choices[picked];
        }
        return value;
    }

    bool OnOff(bool value)
    {
        int picked = GUILayout.SelectionGrid(value ? 0 : 1, new[] { "On", "Off" }, 2, DemoStyle.Option);
        if (picked != (value ? 0 : 1)) ApplySettings();
        return picked == 0;
    }
}
