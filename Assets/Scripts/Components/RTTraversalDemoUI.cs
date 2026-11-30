using System.Collections.Generic;
using UnityEngine;

// The demo's on-screen UI (IMGUI, no assets): a main menu with the scene, FPGA, and FakePGA
// settings and the accelerator's configuration; a top bar with both renderers' timings and the
// speedup; buttons to switch between FPGA, FakePGA, side by side, and their difference.
// Laid out in a 1080-pixel-tall virtual screen and scaled to the window.
public partial class RTTraversalDemo
{
    enum DisplayMode { Fpga, FakePGA, SideBySide, Difference }

    DisplayMode display = DisplayMode.Fpga;
    bool menuOpen = true;
    bool startedOnce;
    readonly Vector2[] columnScroll = new Vector2[4];
    List<KeyValuePair<string, string>> ports = new List<KeyValuePair<string, string>>();
    float portsListedAt = -100f;

    const float TopBarHeight = 112f;
    const float BottomBarHeight = 40f;
    float vw, vh;   // virtual screen size

    static readonly int[] SampleChoices = { 1, 2, 4, 8, 16, 32, 64, 128, 256 };
    static readonly int[] FakeSampleChoices = { 1, 4, 16, 64, 256, 1024 };
    static readonly string[] ViewNames = { "Path traced", "Materials", "Normals", "Depth", "BVH cost" };

    // What the accelerator in FPGA/bitstream/top.bit is (see BUILD_INFO.txt and top.v)
    static readonly string[,] AcceleratorInfo =
    {
        { "Board", "Digilent Nexys A7-100T" },
        { "FPGA", "Xilinx Artix-7 XC7A100T" },
        { "Core clock", "75 MHz" },
        { "Host link", "USB-UART, 3 Mbaud" },
        { "Rays in flight", "32 (one per ray slot)" },
        { "BVH traversal", "2 box tests + 1 triangle test per clock" },
        { "Traversal stack", "32 entries per ray, on chip" },
        { "Intersection", "Slab test, Möller–Trumbore" },
        { "Shading", "Diffuse + glossy, shadow rays to lights" },
        { "Random numbers", "Hash of pixel, seed, bounce" },
        { "Arithmetic", "Q16.16 fixed point" },
        { "Frame buffer", "16,384 px (max 256 per side)" },
        { "Samples / pixel", "1–256, averaged on chip" },
        { "Bounces", "0–7" },
        { "Scene capacity", "2,047 triangles, 4,095 BVH nodes, 16 materials" },
        { "Logic used", "41.0k LUTs (65%), 29.3k FFs (23%)" },
        { "Memory / DSP", "121.5 BRAM (90%), 237 DSP (99%)" },
        { "On-chip power", "1.46 W" },
    };

    // ---------------------------------------------------------------- layout helpers

    static float UiScale() => Mathf.Clamp(Mathf.Min(Screen.height / 1080f, Screen.width / 1600f), 0.5f, 3f);

    // Where the image is drawn, in screen pixels (the renderers match its aspect ratio)
    Rect ImageAreaPixels()
    {
        float s = UiScale();
        return new Rect(0f, TopBarHeight * s, Screen.width, Mathf.Max(1f, Screen.height - (TopBarHeight + BottomBarHeight) * s));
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
        if (ms < 0) return "—";
        if (ms >= 1000) return $"{ms / 1000:0.00} s";
        if (ms >= 100) return $"{ms:0} ms";
        if (ms >= 10) return $"{ms:0.0} ms";
        return $"{ms:0.00} ms";
    }

    double FpgaChipMs => lastFpga != null && lastFpga.cycles > 0 ? lastFpga.cycles * 1e3 / FpgaProtocol.ClockHz : -1;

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

    void DrawFrame(Rect area, bool fpga)
    {
        Texture2D tex = fpga ? (fpgaHasFrame ? fpgaTex : null) : fakeTex;
        Color accent = fpga ? DemoStyle.Fpga : DemoStyle.Fake;
        string name = fpga
            ? (settings.fpgaSource == FpgaSource.Board ? "FPGA HARDWARE" : "FPGA · RTL SIMULATION")
            : "FAKEPGA SOFTWARE";

        float aspect = tex != null ? (float)tex.width / tex.height : area.width / Mathf.Max(1f, area.height);
        Rect r = Fit(area, aspect);
        if (tex != null)
        {
            DemoStyle.FillRounded(new Rect(r.x - 2, r.y - 2, r.width + 4, r.height + 4), new Color(accent.r, accent.g, accent.b, 0.55f), 4f);
            GUI.DrawTexture(r, tex, ScaleMode.StretchToFill, false);
        }
        else
        {
            DemoStyle.FillRounded(r, DemoStyle.Card, 8f);
            DrawPlaceholder(r, fpga);
        }

        // Name chip (top left) and status chip (top right)
        float cw = DemoStyle.ChipWidth(name);
        DemoStyle.DrawChip(new Rect(r.x + 10, r.y + 10, cw, 24), name, accent, new Color32(14, 16, 22, 255));
        string status = FrameStatus(fpga);
        if (status != null)
        {
            float sw = DemoStyle.ChipWidth(status);
            DemoStyle.DrawChip(new Rect(r.xMax - sw - 10, r.y + 10, sw, 24), status, new Color(0f, 0f, 0f, 0.7f), Color.white);
        }

        // A frame is on screen but the board has a problem: say so at the bottom
        if (fpga && tex != null && fpgaProblem != null)
        {
            string text = "Board problem: " + fpgaProblem;
            Rect b = new Rect(r.x + 10, r.yMax - 34, r.width - 20, 24);
            DemoStyle.FillRounded(b, new Color(0.35f, 0.08f, 0.08f, 0.9f), 6f);
            GUI.Label(new Rect(b.x + 10, b.y + 3, b.width - 20, 20), text, DemoStyle.Small);
        }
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
        if (settings.viewMode != ViewMode.PathTraced) return ViewNames[(int)settings.viewMode];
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
            title = SimulationRunning ? "Simulating the accelerator's Verilog..." : "RTL simulation";
            detail = fpgaProblem ?? (SimulationRunning
                ? "Verilator runs the RTL cycle by cycle. The first run compiles it (1-3 min)."
                : "Press R to simulate this view (takes minutes; Editor only).");
        }
        else if (fpgaProblem != null)
        {
            title = board.Connected ? "The FPGA cannot render this" : "FPGA board not connected";
            detail = fpgaProblem;
        }
        else if (!board.Connected)
        {
            title = "Connecting to the FPGA board...";
            detail = board.Message;
        }
        else
        {
            title = "Rendering the first frame on the FPGA...";
            detail = "The scene is uploaded once over USB; after that only camera moves are sent.";
        }
        float w = Mathf.Min(r.width - 40, 560);
        GUI.Label(new Rect(r.center.x - w / 2, r.center.y - 50, w, 30), title, DemoStyle.Centered);
        GUI.Label(new Rect(r.center.x - w / 2, r.center.y - 14, w, 60), detail, DemoStyle.CenteredSmall);
        if (fpga && settings.fpgaSource == FpgaSource.Board && !board.Connected)
        {
            if (GUI.Button(new Rect(r.center.x - 160, r.center.y + 50, 150, 38), "Reconnect", DemoStyle.ButtonFpga))
                ReconnectBoard(settings.boardPort);
            if (GUI.Button(new Rect(r.center.x + 10, r.center.y + 50, 150, 38), "Settings", DemoStyle.Button))
                menuOpen = true;
        }
    }

    void DrawDifference(Rect area)
    {
        if (!differenceValid || difference.Heatmap == null)
        {
            Rect r = Fit(area, area.width / Mathf.Max(1f, area.height));
            DemoStyle.FillRounded(r, DemoStyle.Card, 8f);
            GUI.Label(new Rect(r.center.x - 300, r.center.y - 40, 600, 30), "Difference: FPGA vs FakePGA", DemoStyle.Centered);
            GUI.Label(new Rect(r.center.x - 300, r.center.y, 600, 60), differenceNote, DemoStyle.CenteredSmall);
            return;
        }
        Texture2D heat = difference.Heatmap;
        Rect img = Fit(area, (float)heat.width / heat.height);
        GUI.DrawTexture(img, heat, ScaleMode.StretchToFill, false);
        DemoStyle.DrawChip(new Rect(img.x + 10, img.y + 10, DemoStyle.ChipWidth("DIFFERENCE"), 24), "DIFFERENCE",
                           DemoStyle.Warn, new Color32(14, 16, 22, 255));

        // Legend and numbers
        Rect box = new Rect(img.x + 10, img.yMax - 132, 420, 122);
        DemoStyle.FillRounded(box, new Color(0.06f, 0.07f, 0.1f, 0.92f), 8f);
        GUILayout.BeginArea(new Rect(box.x + 14, box.y + 10, box.width - 28, box.height - 16));
        string verdict = difference.Mse == 0f ? "Identical images"
            : difference.BadFraction < 0.01f ? "Matches the software reference" : "The images differ";
        GUILayout.Label(verdict, DemoStyle.Value);
        GUILayout.Label($"PSNR {(float.IsInfinity(difference.Psnr) ? "∞" : difference.Psnr.ToString("0.0"))} dB    " +
                        $"RMS error {100f * Mathf.Sqrt(difference.Mse):0.00}%    " +
                        $"pixels off by > 10%: {100f * difference.BadFraction:0.00}%", DemoStyle.Small);
        GUILayout.Label("Black: identical   Yellow: 12% off   Red: 25% or more. The remaining differences come " +
                        "from the FPGA's fixed-point arithmetic.", DemoStyle.Small);
        GUILayout.EndArea();
    }

    // ---------------------------------------------------------------- top bar

    void DrawTopBar()
    {
        DemoStyle.Fill(new Rect(0, 0, vw, TopBarHeight), DemoStyle.Panel);
        DemoStyle.Fill(new Rect(0, TopBarHeight - 1, vw, 1), DemoStyle.Line);

        const float pad = 16f, brandW = 210f, badgeW = 150f, buttonsW = 316f;
        GUI.Label(new Rect(pad + 4, 22, brandW, 40), "CRAYON", DemoStyle.Title);
        GUI.Label(new Rect(pad + 6, 64, brandW, 24), "FPGA ray tracing", DemoStyle.Subtitle);

        float x0 = pad + brandW + pad, x1 = vw - pad - buttonsW - pad;
        float cardW = Mathf.Max(260f, (x1 - x0 - badgeW - 2 * 12f) / 2f);
        Rect fpgaCard = new Rect(x0, 10, cardW, TopBarHeight - 20);
        Rect badge = new Rect(fpgaCard.xMax + 12, 10, badgeW, TopBarHeight - 20);
        Rect fakeCard = new Rect(badge.xMax + 12, 10, cardW, TopBarHeight - 20);

        DrawFpgaCard(fpgaCard);
        DrawSpeedup(badge);
        DrawFakeCard(fakeCard);

        // View buttons, 2 x 2
        float bx = vw - pad - buttonsW, bw = (buttonsW - 8) / 2f;
        bool onFpga = display == DisplayMode.Fpga;
        string toggleLabel = onFpga ? "Show FakePGA  ↔" : "Show FPGA  ↔";
        if (GUI.Button(new Rect(bx, 12, bw, 42), toggleLabel, onFpga ? DemoStyle.ButtonFake : DemoStyle.ButtonFpga))
            display = onFpga ? DisplayMode.FakePGA : DisplayMode.Fpga;
        if (GUI.Button(new Rect(bx + bw + 8, 12, bw, 42), "Menu", DemoStyle.Button)) menuOpen = true;
        bool side = display == DisplayMode.SideBySide, diff = display == DisplayMode.Difference;
        if (GUI.Toggle(new Rect(bx, 60, bw, 40), side, "Side by side", DemoStyle.OptionNeutral) != side)
            display = side ? DisplayMode.Fpga : DisplayMode.SideBySide;
        if (GUI.Toggle(new Rect(bx + bw + 8, 60, bw, 40), diff, "Difference", DemoStyle.OptionNeutral) != diff)
            display = diff ? DisplayMode.Fpga : DisplayMode.Difference;
    }

    void DrawCardFrame(Rect r, bool fpga, string title, string tag, Color tagColor, string big, string unit, string detail)
    {
        bool active = fpga ? display == DisplayMode.Fpga : display == DisplayMode.FakePGA;
        bool both = display == DisplayMode.SideBySide || display == DisplayMode.Difference;
        GUIStyle style = active || both ? (fpga ? DemoStyle.CardActiveFpga : DemoStyle.CardActiveFake) : DemoStyle.Card_;
        GUI.Box(r, GUIContent.none, style);
        Color accent = fpga ? DemoStyle.Fpga : DemoStyle.Fake;
        DemoStyle.FillRounded(new Rect(r.x + 6, r.y + 10, 4, r.height - 20), accent, 2f);

        var titleStyle = new GUIStyle(DemoStyle.Section) { margin = new RectOffset(), wordWrap = false };
        titleStyle.normal.textColor = accent;
        GUI.Label(new Rect(r.x + 20, r.y + 8, r.width - 30, 18), title, titleStyle);
        var tagStyle = new GUIStyle(DemoStyle.Small) { alignment = TextAnchor.UpperRight, wordWrap = false };
        tagStyle.normal.textColor = tagColor;
        GUI.Label(new Rect(r.x + 20, r.y + 8, r.width - 32, 18), tag, tagStyle);

        Vector2 bigSize = DemoStyle.Big.CalcSize(new GUIContent(big));
        GUI.Label(new Rect(r.x + 20, r.y + 26, bigSize.x + 4, 40), big, DemoStyle.Big);
        GUI.Label(new Rect(r.x + 26 + bigSize.x, r.y + 42, r.width - bigSize.x - 40, 20), unit, DemoStyle.BigUnit);
        var detailStyle = new GUIStyle(DemoStyle.Small) { wordWrap = false, clipping = TextClipping.Clip };
        GUI.Label(new Rect(r.x + 20, r.y + 68, r.width - 32, 18), detail, detailStyle);

        // The whole card is a button that shows this renderer
        if (GUI.Button(r, GUIContent.none, GUIStyle.none))
            display = fpga ? DisplayMode.Fpga : DisplayMode.FakePGA;
    }

    void DrawFpgaCard(Rect r)
    {
        string tag, big = "—", unit = "", detail;
        Color tagColor = DemoStyle.Muted;
        if (settings.fpgaSource == FpgaSource.RtlSimulation)
        {
            tag = "Verilator · cycle-accurate";
            if (lastFpga != null && lastFpga.cycles > 0)
            {
                big = Ms(FpgaChipMs);
                unit = $"at {FpgaProtocol.ClockHz / 1e6:0} MHz";
                detail = $"{lastFpga.cycles:N0} cycles · {lastFpga.width}×{lastFpga.height} · {lastFpga.samples} spp";
            }
            else detail = SimulationRunning ? $"simulating... {SimulationSeconds:0} s" : "press R to simulate this view";
        }
        else
        {
            if (board.Connected)
            {
                tag = $"Nexys A7 · {FpgaProtocol.ClockHz / 1e6:0} MHz · {board.PortName}";
                tagColor = DemoStyle.Good;
            }
            else
            {
                tag = board.CurrentPhase == FpgaBoardClient.Phase.Searching ? "searching..." : "not connected";
                tagColor = DemoStyle.Bad;
            }
            if (lastFpga != null && lastFpga.cycles > 0)
            {
                big = Ms(FpgaChipMs);
                unit = "per frame, on chip";
                detail = $"{lastFpga.cycles:N0} cycles · {lastFpga.width}×{lastFpga.height} · {lastFpga.samples} spp · " +
                         $"{Ms(lastFpga.roundTripMs)} incl. USB";
            }
            else detail = fpgaProblem ?? board.Message;
        }
        DrawCardFrame(r, true, "FPGA HARDWARE", tag, tagColor, big, unit, detail);
    }

    void DrawFakeCard(Rect r)
    {
        string big = "—", unit = "", detail = sceneProblem ?? "";
        if (fakeFrameMs >= 0 && fakeSamples > 0)
        {
            big = (FakeComplete ? "" : "≈ ") + Ms(fakeFrameMs);
            unit = "per frame, CPU";
            if (settings.viewMode == ViewMode.PathTraced)
                detail = $"{fakeW}×{fakeH} · {fakeTarget} spp · {Ms(fakeComputeMs / fakeSamples)} per sample" +
                         (FakeComplete ? "" : $" · sample {fakeSamples}/{fakeTarget}");
            else
                detail = $"{fakeW}×{fakeH} · {ViewNames[(int)settings.viewMode]} view";
        }
        DrawCardFrame(r, false, "FAKEPGA SOFTWARE", $"C# · {SystemInfo.processorCount} CPU threads", DemoStyle.Muted,
                      big, unit, detail);
    }

    // FPGA vs CPU time for the same frame (only meaningful with matching settings)
    void DrawSpeedup(Rect r)
    {
        GUI.Box(r, GUIContent.none, DemoStyle.Card_);
        string big, small;
        Color color = DemoStyle.Text;
        double fpgaMs = FpgaChipMs;
        bool sameWork = lastFpga != null && settings.matchFpga && settings.viewMode == ViewMode.PathTraced &&
                        lastFpga.width == fakeW && lastFpga.height == fakeH && lastFpga.samples == fakeTarget;
        if (fpgaMs > 0 && fakeFrameMs > 0 && sameWork)
        {
            double ratio = fakeFrameMs / fpgaMs;
            if (ratio >= 1)
            {
                big = ratio >= 10 ? $"{ratio:0}×" : $"{ratio:0.0}×";
                small = "faster on FPGA";
                color = DemoStyle.Fpga;
            }
            else
            {
                big = 1 / ratio >= 10 ? $"{1 / ratio:0}×" : $"{1 / ratio:0.0}×";
                small = "faster on CPU";
                color = DemoStyle.Fake;
            }
        }
        else
        {
            big = "vs";
            small = !settings.matchFpga ? "different settings" : "waiting for both";
            color = DemoStyle.Muted;
        }
        var bigStyle = new GUIStyle(DemoStyle.Big) { alignment = TextAnchor.MiddleCenter, fontSize = 36 };
        bigStyle.normal.textColor = color;
        GUI.Label(new Rect(r.x, r.y + 10, r.width, 46), big, bigStyle);
        var smallStyle = new GUIStyle(DemoStyle.Small) { alignment = TextAnchor.UpperCenter };
        GUI.Label(new Rect(r.x, r.y + 58, r.width, 20), small, smallStyle);
    }

    void DrawBottomBar()
    {
        float y = vh - BottomBarHeight;
        DemoStyle.Fill(new Rect(0, y, vw, BottomBarHeight), DemoStyle.Panel);
        DemoStyle.Fill(new Rect(0, y, vw, 1), DemoStyle.Line);
        var hint = new GUIStyle(DemoStyle.Small) { alignment = TextAnchor.MiddleLeft, wordWrap = false, richText = true };
        GUI.Label(new Rect(16, y, vw - 400, BottomBarHeight),
                  "<b>Right mouse</b> look   <b>WASD</b> walk   <b>Q/E</b> down/up   <b>Shift</b> faster      " +
                  "<b>Space</b> FPGA ↔ FakePGA   <b>Tab</b> side by side   <b>H</b> difference   <b>R</b> re-render   <b>Esc</b> menu",
                  hint);
        var right = new GUIStyle(hint) { alignment = TextAnchor.MiddleRight };
        string sceneInfo = scene != null
            ? $"{SceneTitle(settings.scene)} · {scene.triangles.Length:N0} triangles · seed {settings.seed}"
            : SceneTitle(settings.scene);
        GUI.Label(new Rect(vw - 416, y, 400, BottomBarHeight), sceneInfo, right);
    }

    // ---------------------------------------------------------------- menu

    void DrawMenu()
    {
        GUI.DrawTexture(new Rect(0, 0, vw, vh), DemoStyle.OverlayTex);
        float margin = 36f;
        Rect panel = new Rect(margin, margin, vw - 2 * margin, vh - 2 * margin);
        GUI.Box(panel, GUIContent.none, DemoStyle.Panel_);

        // Header
        GUI.Label(new Rect(panel.x + 30, panel.y + 22, 900, 44), "Crayon  ·  FPGA ray tracing accelerator", DemoStyle.Title);
        GUI.Label(new Rect(panel.x + 32, panel.y + 68, 1100, 24),
                  "A path tracer running on an FPGA, side by side with the same renderer in software. Pick a scene and settings, then start.",
                  DemoStyle.Subtitle);

        // Footer
        float footerY = panel.yMax - 76;
        DemoStyle.Fill(new Rect(panel.x + 20, footerY - 10, panel.width - 40, 1), DemoStyle.Line);
        string start = startedOnce ? "Back to the demo  ►" : "Start demo  ►";
        if (GUI.Button(new Rect(panel.xMax - 300, footerY + 6, 270, 54), start, DemoStyle.ButtonFpga)) CloseMenu();
        GUI.Label(new Rect(panel.xMax - 560, footerY + 22, 250, 24), "Enter to start · Esc to toggle this menu",
                  new GUIStyle(DemoStyle.Small) { alignment = TextAnchor.UpperRight });
        if (!Application.isEditor && GUI.Button(new Rect(panel.x + 30, footerY + 10, 120, 46), "Quit", DemoStyle.Button))
            Application.Quit();

        // Four columns
        float top = panel.y + 110, bottom = footerY - 22, gap = 18f;
        float colW = (panel.width - 60 - 3 * gap) / 4f;
        for (int i = 0; i < 4; i++)
        {
            Rect col = new Rect(panel.x + 30 + i * (colW + gap), top, colW, bottom - top);
            GUI.Box(col, GUIContent.none, DemoStyle.Card_);
            GUILayout.BeginArea(new Rect(col.x + 16, col.y + 12, col.width - 32, col.height - 20));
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

    void ColumnHeader(string title, string subtitle, Color accent)
    {
        GUILayout.Label(title, Colored(new GUIStyle(DemoStyle.Body) { fontSize = 21, fontStyle = FontStyle.Bold }, accent));
        GUILayout.Label(subtitle, DemoStyle.Small);
        GUILayout.Space(6);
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

    static string SceneBlurb(DemoScenes.Preset p)
    {
        switch (p)
        {
            case DemoScenes.Preset.CornellBox: return "Closed room, red and green walls, ceiling light, mirror sphere, tall box.";
            case DemoScenes.Preset.SmoothnessSpheres: return "Four spheres from rough to mirror under one light.";
            case DemoScenes.Preset.Simple: return "Floor, light, and one box. The fastest to render.";
            default: return "This Unity scene: box, sphere, and cylinder under a light panel.";
        }
    }

    void SceneColumn()
    {
        ColumnHeader("Scene", "What both renderers draw", DemoStyle.Text);
        foreach (DemoScenes.Preset p in System.Enum.GetValues(typeof(DemoScenes.Preset)))
        {
            bool on = settings.scene == p;
            string label = $"<b>{SceneTitle(p)}</b>\n<size=12>{SceneBlurb(p)}</size>";
            var style = new GUIStyle(DemoStyle.OptionNeutral) { alignment = TextAnchor.MiddleLeft, wordWrap = true, richText = true, padding = new RectOffset(14, 14, 10, 10) };
            if (GUILayout.Toggle(on, label, style) && !on)
            {
                settings.scene = p;
                ApplyScenePreset();
                EnsureScene();
                ApplySettings();
            }
        }

        GUILayout.Label("SCENE SIZE ON THE FPGA", DemoStyle.Section);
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
            if (limits == null) GUILayout.Label("Fits on the FPGA", Colored(DemoStyle.Value, DemoStyle.Good));
            else GUILayout.Label("Too large for the FPGA: " + limits, Colored(DemoStyle.Small, DemoStyle.Bad));
        }

        GUILayout.Label("RANDOM SEED", DemoStyle.Section);
        GUILayout.BeginHorizontal();
        if (GUILayout.Button("−", DemoStyle.Button, GUILayout.Width(44)) && settings.seed > 0) { settings.seed--; ApplySettings(); }
        GUILayout.Label(settings.seed.ToString(), new GUIStyle(DemoStyle.Value) { alignment = TextAnchor.MiddleCenter }, GUILayout.Height(36));
        if (GUILayout.Button("+", DemoStyle.Button, GUILayout.Width(44))) { settings.seed++; ApplySettings(); }
        GUILayout.EndHorizontal();
        GUILayout.Label("Both renderers use the same random numbers, so their noise is identical.", DemoStyle.Small);
    }

    void FpgaColumn()
    {
        ColumnHeader("FPGA hardware", "The accelerator on the Nexys A7 board", DemoStyle.Fpga);

        // Connection
        GUILayout.Label("CONNECTION", DemoStyle.Section);
        Color dot = board.Connected ? DemoStyle.Good
            : board.CurrentPhase == FpgaBoardClient.Phase.Searching ? DemoStyle.Warn : DemoStyle.Bad;
        GUILayout.BeginHorizontal();
        GUILayout.Label("●", Colored(DemoStyle.Value, dot), GUILayout.Width(18));
        GUILayout.Label(board.Connected ? $"Connected on {board.PortName}" : board.Message, DemoStyle.Body);
        GUILayout.EndHorizontal();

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
        int picked = GUILayout.SelectionGrid(current, names.ToArray(), Mathf.Min(4, names.Count), DemoStyle.OptionFpga);
        if (picked != current) ReconnectBoard(picked == 0 ? "" : names[picked]);
        if (GUILayout.Button("Reconnect", DemoStyle.Button)) ReconnectBoard(settings.boardPort);
        GUILayout.Label("The board must be on, programmed with FPGA/bitstream/top.bit, and connected by its PROG/UART USB port.",
                        DemoStyle.Small);

        if (Application.isEditor)
        {
            GUILayout.Label("SOURCE (EDITOR ONLY)", DemoStyle.Section);
            int src = GUILayout.SelectionGrid((int)settings.fpgaSource, new[] { "Board", "RTL simulation" }, 2, DemoStyle.OptionFpga);
            if (src != (int)settings.fpgaSource) { settings.fpgaSource = (FpgaSource)src; ApplySettings(); }
        }

        // Render settings
        GUILayout.Label("IMAGE", DemoStyle.Section);
        float aspect = ImageAreaPixels().width / Mathf.Max(1f, ImageAreaPixels().height);
        FpgaResolution(FpgaProtocol.MaxSide, aspect, out _, out int maxRows);
        FpgaResolution(settings.fpgaHeight, aspect, out int w, out int h);
        RowLabel("Resolution", $"{w} × {h} px");
        int rows = Mathf.RoundToInt(GUILayout.HorizontalSlider(Mathf.Min(settings.fpgaHeight, maxRows), 8, maxRows, DemoStyle.Slider, DemoStyle.ThumbFpga));
        if (rows != settings.fpgaHeight && rows != Mathf.Min(settings.fpgaHeight, maxRows)) { settings.fpgaHeight = rows; ApplySettings(); }
        GUILayout.Label($"The frame buffer holds {FpgaProtocol.MaxPixels:N0} pixels.", DemoStyle.Small);

        RowLabel("Samples per pixel", settings.fpgaSamples.ToString());
        settings.fpgaSamples = Choice(settings.fpgaSamples, SampleChoices, 5, DemoStyle.OptionFpga);
        RowLabel("Bounces", settings.fpgaBounces.ToString());
        settings.fpgaBounces = Choice(settings.fpgaBounces, new[] { 0, 1, 2, 3, 4, 5, 6, 7 }, 8, DemoStyle.OptionFpga);
        RowLabel("Shadow rays", settings.fpgaShadowRays ? "on" : "off");
        settings.fpgaShadowRays = OnOff(settings.fpgaShadowRays, DemoStyle.OptionFpga);
        GUILayout.Label("All samples are rendered and averaged on the chip; only the finished frame is sent back.", DemoStyle.Small);
    }

    void FakeColumn()
    {
        ColumnHeader("FakePGA software", "The same path tracer in C#, on the CPU", DemoStyle.Fake);

        GUILayout.Label("COMPARISON", DemoStyle.Section);
        bool match = GUILayout.Toggle(settings.matchFpga, settings.matchFpga ? "●  Use the FPGA's settings" : "Use the FPGA's settings",
                                      DemoStyle.OptionFake);
        if (match != settings.matchFpga) { settings.matchFpga = match; ApplySettings(); }
        GUILayout.Label(settings.matchFpga
            ? "Same resolution, samples, bounces, shadow rays, and random numbers as the FPGA: a like-for-like timing, " +
              "and the two images should match almost pixel for pixel."
            : "FakePGA uses its own settings below. Timings are no longer comparable.", DemoStyle.Small);

        if (!settings.matchFpga)
        {
            GUILayout.Label("IMAGE", DemoStyle.Section);
            float aspect = ImageAreaPixels().width / Mathf.Max(1f, ImageAreaPixels().height);
            RowLabel("Resolution", $"{Mathf.RoundToInt(settings.height * aspect)} × {settings.height} px");
            int rows = Mathf.RoundToInt(GUILayout.HorizontalSlider(settings.height, 16, 720, DemoStyle.Slider, DemoStyle.ThumbFake));
            if (rows != settings.height) { settings.height = rows; ApplySettings(); }
            RowLabel("Samples per pixel", settings.samples.ToString());
            settings.samples = Choice(settings.samples, FakeSampleChoices, 6, DemoStyle.OptionFake);
            RowLabel("Bounces", settings.bounces.ToString());
            settings.bounces = Choice(settings.bounces, new[] { 0, 1, 2, 3, 4, 5, 6, 7 }, 8, DemoStyle.OptionFake);
            RowLabel("Shadow rays", settings.shadowRays ? "on" : "off");
            settings.shadowRays = OnOff(settings.shadowRays, DemoStyle.OptionFake);
        }

        GUILayout.Label("DISPLAY", DemoStyle.Section);
        RowLabel("Show samples as they add up", "");
        settings.progressive = OnOff(settings.progressive, DemoStyle.OptionFake);
        RowLabel("View", "");
        int view = GUILayout.SelectionGrid((int)settings.viewMode, ViewNames, 3, DemoStyle.OptionFake);
        if (view != (int)settings.viewMode) { settings.viewMode = (ViewMode)view; ApplySettings(); }
        GUILayout.Label("The other views show FakePGA's primary rays: material colors, surface normals, depth, " +
                        "and how many BVH tests each ray needed.", DemoStyle.Small);
        GUILayout.Space(6);
        GUILayout.Label($"Runs on {SystemInfo.processorCount} CPU threads ({SystemInfo.processorType}).", DemoStyle.Small);
    }

    void AcceleratorColumn()
    {
        ColumnHeader("The accelerator", "What is on the FPGA", DemoStyle.Text);
        for (int i = 0; i < AcceleratorInfo.GetLength(0); i++)
            Row(AcceleratorInfo[i, 0], AcceleratorInfo[i, 1]);
        GUILayout.Space(8);
        GUILayout.Label("Each frame: the host sends the camera; the FPGA traces every path through the BVH, shades it, " +
                        "accumulates the samples, and sends back the averaged image.", DemoStyle.Small);
    }

    // ---------------------------------------------------------------- small widgets

    void Row(string key, string value)
    {
        GUILayout.BeginHorizontal();
        GUILayout.Label(key, DemoStyle.Small, GUILayout.Width(130));
        GUILayout.Label(value, new GUIStyle(DemoStyle.Body) { fontSize = 14 });
        GUILayout.EndHorizontal();
    }

    void RowLabel(string key, string value)
    {
        GUILayout.Space(4);
        GUILayout.BeginHorizontal();
        GUILayout.Label(key, DemoStyle.Body);
        GUILayout.FlexibleSpace();
        GUILayout.Label(value, DemoStyle.Value);
        GUILayout.EndHorizontal();
    }

    int Choice(int value, int[] choices, int perRow, GUIStyle style)
    {
        int index = System.Array.IndexOf(choices, value);
        var labels = new string[choices.Length];
        for (int i = 0; i < choices.Length; i++) labels[i] = choices[i].ToString();
        int picked = GUILayout.SelectionGrid(index, labels, perRow, style);
        if (picked != index && picked >= 0)
        {
            ApplySettings();
            return choices[picked];
        }
        return value;
    }

    bool OnOff(bool value, GUIStyle style)
    {
        int picked = GUILayout.SelectionGrid(value ? 0 : 1, new[] { "On", "Off" }, 2, style);
        if (picked != (value ? 0 : 1)) ApplySettings();
        return picked == 0;
    }
}
