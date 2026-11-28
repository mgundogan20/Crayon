using UnityEngine;

// Captures a rendered image as a reference and compares later renders against it with the same
// metrics as the FPGA test flow (FPGA/testcases, RtReference compare):
//   MSE = sum((reference - image)^2) / (3 * width * height), channels clamped to [0, 1]
// plus PSNR, the largest per-channel error, and the share of pixels off by more than 0.1.
// Also draws a small on-screen panel and an error heatmap. Used by RTTraversalDemo and FakePGA.
public class RenderComparison
{
    public const float BadPixelThreshold = 0.1f;

    Color[] reference;
    int refWidth, refHeight;
    string refLabel = "";
    Texture2D heatmap;
    Texture2D referenceTexture;

    public bool HasReference => reference != null;
    public bool Valid { get; private set; }       // last Compare matched the reference size
    public float Mse { get; private set; }
    public float Psnr { get; private set; }       // dB; infinity when identical
    public float MaxError { get; private set; }
    public float BadFraction { get; private set; }
    public Texture2D Heatmap => heatmap;
    // The captured reference (target) image, for display
    public Texture2D ReferenceTexture => reference != null ? referenceTexture : null;
    public string ReferenceLabel => refLabel;

    public void Capture(Texture2D image, string label)
    {
        if (image == null) return;
        reference = image.GetPixels();
        refWidth = image.width;
        refHeight = image.height;
        refLabel = label;
        if (referenceTexture != null) Object.Destroy(referenceTexture);
        referenceTexture = new Texture2D(refWidth, refHeight, TextureFormat.RGBA32, false) { filterMode = image.filterMode };
        referenceTexture.SetPixels(reference);
        referenceTexture.Apply();
        Compare(image);
    }

    public void Clear()
    {
        reference = null;
        Valid = false;
        refLabel = "";
    }

    // Returns false (and Valid = false) when there is no reference or the size differs
    public bool Compare(Texture2D image)
    {
        Valid = false;
        if (reference == null || image == null) return false;
        if (image.width != refWidth || image.height != refHeight) return false;

        Color[] pixels = image.GetPixels();
        if (heatmap == null || heatmap.width != refWidth || heatmap.height != refHeight)
        {
            if (heatmap != null) Object.Destroy(heatmap);
            heatmap = new Texture2D(refWidth, refHeight, TextureFormat.RGB24, false);
            heatmap.filterMode = FilterMode.Point;
        }

        var heat = new Color[pixels.Length];
        double sum = 0;
        float maxErr = 0f;
        int bad = 0;
        for (int i = 0; i < pixels.Length; i++)
        {
            float er = Mathf.Abs(Mathf.Clamp01(reference[i].r) - Mathf.Clamp01(pixels[i].r));
            float eg = Mathf.Abs(Mathf.Clamp01(reference[i].g) - Mathf.Clamp01(pixels[i].g));
            float eb = Mathf.Abs(Mathf.Clamp01(reference[i].b) - Mathf.Clamp01(pixels[i].b));
            sum += er * er + eg * eg + eb * eb;
            float e = Mathf.Max(er, Mathf.Max(eg, eb));
            maxErr = Mathf.Max(maxErr, e);
            if (e > BadPixelThreshold) bad++;
            // Black = identical, yellow = 0.125, red = 0.25 or more
            float h = Mathf.Clamp01(e * 4f);
            heat[i] = new Color(h, Mathf.Clamp01(h * 2f) * (1f - h), 0f);
        }
        heatmap.SetPixels(heat);
        heatmap.Apply();

        Mse = (float)(sum / (3.0 * pixels.Length));
        Psnr = Mse > 0f ? 10f * Mathf.Log10(1f / Mse) : float.PositiveInfinity;
        MaxError = maxErr;
        BadFraction = (float)bad / pixels.Length;
        Valid = true;
        return true;
    }

    public string Summary()
    {
        if (!HasReference) return "No target image: press C to capture the current image (7 in the demo runs the noise experiment)";
        if (!Valid) return $"Target ({refLabel}) is {refWidth}x{refHeight}: size differs, press C to recapture";
        if (Mse == 0f) return $"Target: {refLabel}\nIdentical to the target: you are comparing the image with itself";
        return $"Target: {refLabel}\n" +
               $"Error vs target:  RMS {100f * Mathf.Sqrt(Mse):F2}%   MSE {Mse:F6}   PSNR {Psnr:F1} dB   " +
               $"max {MaxError:F3}   pixels off > {BadPixelThreshold}: {100f * BadFraction:F2}%";
    }

    static GUIStyle panelStyle;

    // Small panel in the top-left corner of the Game view
    public void DrawPanel(string title, string timing)
    {
        if (panelStyle == null)
        {
            panelStyle = new GUIStyle(GUI.skin.box) { alignment = TextAnchor.UpperLeft, fontSize = 13, wordWrap = false };
            panelStyle.normal.textColor = Color.white;
            panelStyle.padding = new RectOffset(8, 8, 6, 6);
        }
        string text = title + "\n" + timing + "\n" + Summary();
        Vector2 size = panelStyle.CalcSize(new GUIContent(text));
        GUI.Box(new Rect(10, 10, Mathf.Min(size.x, Screen.width - 20), size.y), text, panelStyle);
    }
}
