using UnityEngine;

// Colors, textures, and IMGUI styles for the demo's UI (RTTraversalDemoUI.cs). Built once, on the
// first OnGUI call, from generated textures, so the UI needs no assets.
public static class DemoStyle
{
    public static readonly Color Bg = new Color32(10, 12, 17, 255);
    public static readonly Color Panel = new Color32(17, 20, 27, 250);
    public static readonly Color Card = new Color32(27, 31, 41, 255);
    public static readonly Color CardHover = new Color32(36, 41, 54, 255);
    public static readonly Color Line = new Color32(52, 58, 74, 255);
    public static readonly Color Text = new Color32(236, 239, 245, 255);
    public static readonly Color Muted = new Color32(148, 156, 174, 255);
    public static readonly Color Fpga = new Color32(255, 140, 64, 255);
    public static readonly Color Fake = new Color32(82, 166, 255, 255);
    public static readonly Color Good = new Color32(72, 200, 122, 255);
    public static readonly Color Warn = new Color32(242, 190, 64, 255);
    public static readonly Color Bad = new Color32(236, 88, 88, 255);

    public static GUIStyle Title, Subtitle, Section, Body, Small, Big, BigUnit, Value, Centered, CenteredSmall,
                           Panel_, Card_, CardActiveFpga, CardActiveFake, Button, ButtonFpga, ButtonFake,
                           OptionFpga, OptionFake, OptionNeutral, Chip, Slider, ThumbFpga, ThumbFake, Overlay;
    public static Texture2D White, BgTex, OverlayTex;
    static bool built;

    public static void Ensure()
    {
        if (built) return;
        built = true;

        White = Solid(Color.white);
        BgTex = Solid(Bg);
        OverlayTex = Solid(new Color(0f, 0f, 0f, 0.62f));

        Title = Label(34, Text, FontStyle.Bold);
        Subtitle = Label(16, Muted, FontStyle.Normal);
        Section = Label(13, Muted, FontStyle.Bold);
        Section.margin = new RectOffset(0, 0, 14, 6);
        Body = Label(15, Text, FontStyle.Normal);
        Small = Label(13, Muted, FontStyle.Normal);
        Big = Label(32, Text, FontStyle.Bold);
        BigUnit = Label(15, Muted, FontStyle.Normal);
        Value = Label(15, Text, FontStyle.Bold);
        Value.alignment = TextAnchor.UpperRight;
        Centered = Label(18, Text, FontStyle.Bold);
        Centered.alignment = TextAnchor.MiddleCenter;
        CenteredSmall = Label(14, Muted, FontStyle.Normal);
        CenteredSmall.alignment = TextAnchor.UpperCenter;

        Panel_ = Box(Rounded(Panel, 10, Line), 10, new RectOffset(22, 22, 18, 18));
        Card_ = Box(Rounded(Card, 8, null), 8, new RectOffset(16, 16, 12, 12));
        CardActiveFpga = Box(Rounded(Card, 8, Fpga), 8, new RectOffset(16, 16, 12, 12));
        CardActiveFake = Box(Rounded(Card, 8, Fake), 8, new RectOffset(16, 16, 12, 12));
        Overlay = new GUIStyle { normal = { background = OverlayTex } };

        Button = MakeButton(Card, CardHover, Line, Text, 15);
        ButtonFpga = MakeButton(Fpga, Color.Lerp(Fpga, Color.white, 0.15f), Color.Lerp(Fpga, Color.black, 0.15f), new Color32(20, 12, 6, 255), 17);
        ButtonFake = MakeButton(Fake, Color.Lerp(Fake, Color.white, 0.15f), Color.Lerp(Fake, Color.black, 0.15f), new Color32(6, 14, 24, 255), 15);

        OptionFpga = MakeOption(Fpga);
        OptionFake = MakeOption(Fake);
        OptionNeutral = MakeOption(new Color32(120, 130, 150, 255));

        Chip = new GUIStyle(GUI.skin.label)
        {
            fontSize = 12, fontStyle = FontStyle.Bold, alignment = TextAnchor.MiddleCenter,
            padding = new RectOffset(10, 10, 4, 4), border = new RectOffset(6, 6, 6, 6),
        };
        Chip.normal.textColor = Color.white;

        // Slider: a thin line in an 18 px tall track, and a round thumb
        Slider = new GUIStyle
        {
            normal = { background = SliderTrack() }, border = new RectOffset(4, 4, 8, 8),
            fixedHeight = 18, margin = new RectOffset(4, 4, 6, 6), padding = new RectOffset(0, 0, 0, 0),
        };
        ThumbFpga = Thumb(Fpga);
        ThumbFake = Thumb(Fake);
    }

    static GUIStyle Label(int size, Color color, FontStyle style)
    {
        var s = new GUIStyle(GUI.skin.label) { fontSize = size, fontStyle = style, wordWrap = true, richText = true };
        s.normal.textColor = color;
        s.padding = new RectOffset(0, 0, 0, 0);
        s.margin = new RectOffset(0, 0, 2, 2);
        return s;
    }

    static GUIStyle Box(Texture2D background, int border, RectOffset padding)
    {
        var s = new GUIStyle { border = new RectOffset(border, border, border, border), padding = padding };
        s.normal.background = background;
        return s;
    }

    static GUIStyle MakeButton(Color fill, Color hover, Color pressed, Color text, int fontSize)
    {
        var s = new GUIStyle(GUI.skin.button)
        {
            fontSize = fontSize, fontStyle = FontStyle.Bold, alignment = TextAnchor.MiddleCenter,
            border = new RectOffset(7, 7, 7, 7), padding = new RectOffset(14, 14, 8, 8), margin = new RectOffset(3, 3, 3, 3),
        };
        s.normal.background = Rounded(fill, 7, null);
        s.hover.background = Rounded(hover, 7, null);
        s.active.background = Rounded(pressed, 7, null);
        s.focused.background = s.normal.background;
        s.normal.textColor = s.hover.textColor = s.active.textColor = s.focused.textColor = text;
        return s;
    }

    // Selectable option (SelectionGrid / Toggle): neutral when off, accent-filled when on
    static GUIStyle MakeOption(Color accent)
    {
        var s = MakeButton(Card, CardHover, Line, Text, 14);
        s.fontStyle = FontStyle.Normal;
        s.padding = new RectOffset(8, 8, 7, 7);
        s.onNormal.background = Rounded(accent, 7, null);
        s.onHover.background = Rounded(Color.Lerp(accent, Color.white, 0.12f), 7, null);
        s.onActive.background = s.onNormal.background;
        s.onFocused.background = s.onNormal.background;
        Color dark = new Color32(14, 16, 22, 255);
        s.onNormal.textColor = s.onHover.textColor = s.onActive.textColor = s.onFocused.textColor = dark;
        return s;
    }

    static GUIStyle Thumb(Color color)
    {
        var s = new GUIStyle { fixedWidth = 18, fixedHeight = 18 };
        s.normal.background = Circle(color, 18);
        s.hover.background = Circle(Color.Lerp(color, Color.white, 0.2f), 18);
        s.active.background = s.hover.background;
        return s;
    }

    public static Texture2D Solid(Color c)
    {
        var t = new Texture2D(1, 1, TextureFormat.RGBA32, false) { hideFlags = HideFlags.HideAndDontSave };
        t.SetPixel(0, 0, c);
        t.Apply();
        return t;
    }

    // Rounded rectangle for 9-slicing (border = radius), with an optional 2 px outline
    public static Texture2D Rounded(Color fill, int radius, Color? outline)
    {
        int size = radius * 2 + 2;
        var t = new Texture2D(size, size, TextureFormat.RGBA32, false)
        {
            hideFlags = HideFlags.HideAndDontSave, filterMode = FilterMode.Bilinear, wrapMode = TextureWrapMode.Clamp,
        };
        var px = new Color[size * size];
        for (int y = 0; y < size; y++)
            for (int x = 0; x < size; x++)
            {
                // Distance outside the rounded shape (negative inside)
                float cx = Mathf.Clamp(x + 0.5f, radius, size - radius), cy = Mathf.Clamp(y + 0.5f, radius, size - radius);
                float d = Vector2.Distance(new Vector2(x + 0.5f, y + 0.5f), new Vector2(cx, cy)) - radius;
                float alpha = Mathf.Clamp01(0.5f - d);
                Color c = fill;
                if (outline.HasValue) c = Color.Lerp(fill, outline.Value, Mathf.Clamp01(d + 2.5f));
                c.a *= alpha;
                px[y * size + x] = c;
            }
        t.SetPixels(px);
        t.Apply();
        return t;
    }

    static Texture2D Circle(Color color, int size) => Rounded(color, size / 2 - 1, null);

    static Texture2D SliderTrack()
    {
        const int w = 8, h = 18;
        var t = new Texture2D(w, h, TextureFormat.RGBA32, false) { hideFlags = HideFlags.HideAndDontSave };
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                t.SetPixel(x, y, y >= 7 && y <= 10 ? Line : Color.clear);
        t.Apply();
        return t;
    }

    // A filled rounded chip with text
    public static void DrawChip(Rect r, string text, Color fill, Color textColor)
    {
        GUI.DrawTexture(r, White, ScaleMode.StretchToFill, true, 0, fill, 0, 6f);
        Chip.normal.textColor = textColor;
        GUI.Label(r, text, Chip);
    }

    public static float ChipWidth(string text) => Chip.CalcSize(new GUIContent(text)).x;

    public static void Fill(Rect r, Color c)
    {
        GUI.DrawTexture(r, White, ScaleMode.StretchToFill, true, 0, c, 0, 0);
    }

    public static void FillRounded(Rect r, Color c, float radius)
    {
        GUI.DrawTexture(r, White, ScaleMode.StretchToFill, true, 0, c, 0, radius);
    }
}
