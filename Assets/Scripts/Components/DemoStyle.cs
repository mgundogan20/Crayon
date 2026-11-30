using UnityEngine;

// Colors and IMGUI styles for the demo UI (RTTraversalDemoUI.cs). Built on the first OnGUI call
// from 1x1 / 3x3 textures, so no assets are needed. Flat gray UI with a single accent color.
public static class DemoStyle
{
    public static readonly Color Bg = new Color32(18, 18, 20, 255);
    public static readonly Color Panel = new Color32(28, 28, 31, 255);
    public static readonly Color Card = new Color32(38, 38, 42, 255);
    public static readonly Color CardHover = new Color32(50, 50, 55, 255);
    public static readonly Color Line = new Color32(70, 70, 76, 255);
    public static readonly Color Text = new Color32(225, 225, 228, 255);
    public static readonly Color Muted = new Color32(150, 150, 158, 255);
    public static readonly Color Accent = new Color32(86, 140, 200, 255);
    public static readonly Color Good = new Color32(130, 185, 130, 255);
    public static readonly Color Bad = new Color32(215, 110, 100, 255);

    public static GUIStyle Title, Section, Body, Small, Value, Centered, CenteredSmall, Caption, Tag,
                           Panel_, Card_, Button, ButtonAccent, Option, Slider, Thumb;
    public static Texture2D White, BgTex, OverlayTex;
    static bool built;

    public static void Ensure()
    {
        if (built) return;
        built = true;

        White = Solid(Color.white);
        BgTex = Solid(Bg);
        OverlayTex = Solid(new Color(0f, 0f, 0f, 0.6f));

        Title = Label(22, Text, FontStyle.Bold);
        Section = Label(14, Muted, FontStyle.Bold);
        Section.margin = new RectOffset(0, 0, 14, 4);
        Body = Label(14, Text, FontStyle.Normal);
        Small = Label(13, Muted, FontStyle.Normal);
        Value = Label(14, Text, FontStyle.Bold);
        Value.alignment = TextAnchor.UpperRight;
        Centered = Label(16, Text, FontStyle.Bold);
        Centered.alignment = TextAnchor.MiddleCenter;
        CenteredSmall = Label(13, Muted, FontStyle.Normal);
        CenteredSmall.alignment = TextAnchor.UpperCenter;
        Caption = Label(13, Muted, FontStyle.Normal);
        Caption.alignment = TextAnchor.UpperCenter;
        Tag = Label(12, Text, FontStyle.Normal);
        Tag.wordWrap = false;
        Tag.padding = new RectOffset(6, 6, 2, 2);
        Tag.normal.background = Solid(new Color(0f, 0f, 0f, 0.7f));

        Panel_ = Box(Square(Panel, Line), new RectOffset(22, 22, 18, 18));
        Card_ = Box(Square(Card, null), new RectOffset(14, 14, 12, 12));

        Button = MakeButton(Card, CardHover, Line, Text);
        ButtonAccent = MakeButton(Accent, Color.Lerp(Accent, Color.white, 0.12f), Color.Lerp(Accent, Color.black, 0.15f), Color.white);

        // Selectable option (SelectionGrid / Toggle): gray when off, accent when on
        Option = MakeButton(Card, CardHover, Line, Text);
        Option.fontStyle = FontStyle.Normal;
        Option.padding = new RectOffset(8, 8, 6, 6);
        Option.onNormal.background = Square(Accent, null);
        Option.onHover.background = Square(Color.Lerp(Accent, Color.white, 0.1f), null);
        Option.onActive.background = Option.onFocused.background = Option.onNormal.background;
        Option.onNormal.textColor = Option.onHover.textColor = Option.onActive.textColor = Option.onFocused.textColor = Color.white;

        Slider = new GUIStyle
        {
            normal = { background = SliderTrack() }, border = new RectOffset(1, 1, 8, 8),
            fixedHeight = 18, margin = new RectOffset(4, 4, 6, 6), padding = new RectOffset(0, 0, 0, 0),
        };
        Thumb = new GUIStyle { fixedWidth = 10, fixedHeight = 18 };
        Thumb.normal.background = Solid(Text);
        Thumb.hover.background = Thumb.active.background = Solid(Color.white);
    }

    static GUIStyle Label(int size, Color color, FontStyle style)
    {
        var s = new GUIStyle(GUI.skin.label) { fontSize = size, fontStyle = style, wordWrap = true, richText = true };
        s.normal.textColor = color;
        s.padding = new RectOffset(0, 0, 0, 0);
        s.margin = new RectOffset(0, 0, 2, 2);
        return s;
    }

    static GUIStyle Box(Texture2D background, RectOffset padding)
    {
        var s = new GUIStyle { border = new RectOffset(1, 1, 1, 1), padding = padding };
        s.normal.background = background;
        return s;
    }

    static GUIStyle MakeButton(Color fill, Color hover, Color pressed, Color text)
    {
        var s = new GUIStyle(GUI.skin.button)
        {
            fontSize = 14, fontStyle = FontStyle.Normal, alignment = TextAnchor.MiddleCenter,
            border = new RectOffset(1, 1, 1, 1), padding = new RectOffset(12, 12, 6, 6), margin = new RectOffset(2, 2, 2, 2),
        };
        s.normal.background = Square(fill, Line);
        s.hover.background = Square(hover, Line);
        s.active.background = Square(pressed, Line);
        s.focused.background = s.normal.background;
        s.normal.textColor = s.hover.textColor = s.active.textColor = s.focused.textColor = text;
        return s;
    }

    public static Texture2D Solid(Color c)
    {
        var t = new Texture2D(1, 1, TextureFormat.RGBA32, false) { hideFlags = HideFlags.HideAndDontSave };
        t.SetPixel(0, 0, c);
        t.Apply();
        return t;
    }

    // 3x3 texture for 9-slicing: fill with an optional 1 px outline, square corners
    static Texture2D Square(Color fill, Color? outline)
    {
        var t = new Texture2D(3, 3, TextureFormat.RGBA32, false)
        {
            hideFlags = HideFlags.HideAndDontSave, filterMode = FilterMode.Point, wrapMode = TextureWrapMode.Clamp,
        };
        for (int y = 0; y < 3; y++)
            for (int x = 0; x < 3; x++)
                t.SetPixel(x, y, outline.HasValue && (x != 1 || y != 1) ? outline.Value : fill);
        t.Apply();
        return t;
    }

    static Texture2D SliderTrack()
    {
        const int w = 3, h = 18;
        var t = new Texture2D(w, h, TextureFormat.RGBA32, false) { hideFlags = HideFlags.HideAndDontSave };
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                t.SetPixel(x, y, y >= 8 && y <= 9 ? Line : Color.clear);
        t.Apply();
        return t;
    }

    // Small text on a dark box, for status notes drawn over an image
    public static void DrawTag(float x, float y, string text)
    {
        Vector2 size = Tag.CalcSize(new GUIContent(text));
        GUI.Label(new Rect(x, y, size.x, size.y), text, Tag);
    }

    public static void Fill(Rect r, Color c)
    {
        GUI.DrawTexture(r, White, ScaleMode.StretchToFill, true, 0, c, 0, 0);
    }

    // 1 px outline around r
    public static void Outline(Rect r, Color c)
    {
        Fill(new Rect(r.x - 1, r.y - 1, r.width + 2, 1), c);
        Fill(new Rect(r.x - 1, r.yMax, r.width + 2, 1), c);
        Fill(new Rect(r.x - 1, r.y, 1, r.height), c);
        Fill(new Rect(r.xMax, r.y, 1, r.height), c);
    }
}
