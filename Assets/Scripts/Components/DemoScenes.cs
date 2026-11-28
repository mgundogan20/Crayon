using System.Collections.Generic;
using UnityEngine;

// Scene presets for the demo, built at runtime so they can be switched in Play mode. Each preset
// creates RTObjects under its own root, sets the shared material table (RTObject.materials,
// index 0 = background), and places the camera. Every preset fits the FPGA's limits
// (FpgaProtocol.CheckLimits), so it can be rendered by the FPGA renderer too.
public static class DemoScenes
{
    public enum Preset
    {
        SceneObjects,       // the RTObjects already in the Unity scene (with its MaterialBox)
        CornellBox,         // closed room, red/green walls, ceiling light, mirror sphere, tall box
        SmoothnessSpheres,  // four spheres from rough (smoothness 0) to mirror (255) under a light
        Simple              // floor, light, one box: the quickest to render, also on the FPGA
    }

    public static string Describe(Preset preset)
    {
        switch (preset)
        {
            case Preset.CornellBox: return "Cornell box";
            case Preset.SmoothnessSpheres: return "smoothness spheres";
            case Preset.Simple: return "simple scene";
            default: return "scene objects";
        }
    }

    static Mat M(float r, float g, float b, float er, float eg, float eb, byte smoothness) => new Mat
    {
        diffuseColor = new Vector3(r, g, b),
        emissionColor = new Vector3(er, eg, eb),
        smoothness = smoothness
    };

    // Builds the preset under a new root (inactive presets are not built). Returns the root.
    public static GameObject Build(Preset preset, GameObject camera)
    {
        var root = new GameObject("Preset: " + Describe(preset));
        var materials = new List<Mat>();
        Mesh cube = Resources.GetBuiltinResource<Mesh>("Cube.fbx");
        Mesh sphere = Resources.GetBuiltinResource<Mesh>("Sphere.fbx");
        Camera cam = camera.GetComponent<Camera>();

        switch (preset)
        {
            case Preset.CornellBox:
            {
                materials.Add(M(0, 0, 0, 0, 0, 0, 0));                         // 0 background
                materials.Add(M(0.75f, 0.75f, 0.75f, 0, 0, 0, 0));             // 1 white walls
                materials.Add(M(0.75f, 0.15f, 0.12f, 0, 0, 0, 0));             // 2 red wall
                materials.Add(M(0.15f, 0.70f, 0.15f, 0, 0, 0, 0));             // 3 green wall
                materials.Add(M(0, 0, 0, 2.2f, 2.1f, 1.9f, 0));                // 4 light
                materials.Add(M(0.95f, 0.95f, 0.95f, 0, 0, 0, 255));           // 5 mirror
                materials.Add(M(0.75f, 0.75f, 0.75f, 0, 0, 0, 40));            // 6 box
                Add(root, "Floor", cube, new Vector3(0, -2.05f, 0), Vector3.zero, new Vector3(4.2f, 0.1f, 4.2f), 1);
                Add(root, "Ceiling", cube, new Vector3(0, 2.05f, 0), Vector3.zero, new Vector3(4.2f, 0.1f, 4.2f), 1);
                Add(root, "Back", cube, new Vector3(0, 0, 2.05f), Vector3.zero, new Vector3(4.2f, 4.2f, 0.1f), 1);
                Add(root, "Left", cube, new Vector3(-2.05f, 0, 0), Vector3.zero, new Vector3(0.1f, 4.2f, 4.2f), 2);
                Add(root, "Right", cube, new Vector3(2.05f, 0, 0), Vector3.zero, new Vector3(0.1f, 4.2f, 4.2f), 3);
                Add(root, "Light", cube, new Vector3(0, 1.97f, 0), Vector3.zero, new Vector3(1.2f, 0.04f, 1.2f), 4);
                Add(root, "Mirror sphere", sphere, new Vector3(-0.8f, -1.35f, -0.3f), Vector3.zero, Vector3.one * 1.3f, 5);
                Add(root, "Tall box", cube, new Vector3(0.75f, -0.8f, 0.6f), new Vector3(0, 20, 0), new Vector3(1.1f, 2.4f, 1.1f), 6);
                Place(camera, cam, new Vector3(0, 0, -6.8f), Vector3.zero, 40f);
                break;
            }
            case Preset.SmoothnessSpheres:
            {
                Mesh lowSphere = UvSphere(16, 10);
                materials.Add(M(0, 0, 0, 0.08f, 0.09f, 0.12f, 0));             // 0 background (dim sky)
                materials.Add(M(0.6f, 0.6f, 0.6f, 0, 0, 0, 0));                // 1 floor
                materials.Add(M(0, 0, 0, 2.4f, 2.3f, 2.1f, 0));                // 2 light
                materials.Add(M(0.85f, 0.35f, 0.3f, 0, 0, 0, 0));              // 3 rough
                materials.Add(M(0.85f, 0.35f, 0.3f, 0, 0, 0, 160));            // 4 satin
                materials.Add(M(0.85f, 0.35f, 0.3f, 0, 0, 0, 230));            // 5 glossy
                materials.Add(M(0.9f, 0.9f, 0.9f, 0, 0, 0, 255));              // 6 mirror
                Add(root, "Floor", cube, new Vector3(0, -0.05f, 0.5f), Vector3.zero, new Vector3(8, 0.1f, 5), 1);
                Add(root, "Light", cube, new Vector3(0, 3, 0.2f), Vector3.zero, new Vector3(4, 0.05f, 1.5f), 2);
                Add(root, "Rough (0)", lowSphere, new Vector3(-2.1f, 0.5f, 0.5f), Vector3.zero, Vector3.one, 3);
                Add(root, "Satin (160)", lowSphere, new Vector3(-0.7f, 0.5f, 0.5f), Vector3.zero, Vector3.one, 4);
                Add(root, "Glossy (230)", lowSphere, new Vector3(0.7f, 0.5f, 0.5f), Vector3.zero, Vector3.one, 5);
                Add(root, "Mirror (255)", lowSphere, new Vector3(2.1f, 0.5f, 0.5f), Vector3.zero, Vector3.one, 6);
                Place(camera, cam, new Vector3(0, 1.6f, -5.5f), new Vector3(0, 0.5f, 0.5f), 40f);
                break;
            }
            default: // Simple
            {
                materials.Add(M(0, 0, 0, 0.05f, 0.05f, 0.1f, 0));              // 0 background
                materials.Add(M(0.8f, 0.8f, 0.8f, 0, 0, 0, 0));                // 1 floor
                materials.Add(M(0, 0, 0, 1.5f, 1.5f, 1.5f, 0));                // 2 light
                materials.Add(M(0.8f, 0.3f, 0.2f, 0, 0, 0, 200));              // 3 box
                Add(root, "Floor", cube, new Vector3(0, -1.05f, 0), Vector3.zero, new Vector3(6, 0.1f, 6), 1);
                Add(root, "Light", cube, new Vector3(0, 2, 0), Vector3.zero, new Vector3(1, 0.04f, 1), 2);
                Add(root, "Box", cube, new Vector3(0, -0.4f, 0.5f), new Vector3(0, 30, 0), Vector3.one * 1.2f, 3);
                Place(camera, cam, new Vector3(0, 0.6f, -6), new Vector3(0, -0.3f, 0.5f), 40f);
                break;
            }
        }

        RTObject.materials.Clear();
        RTObject.materials.AddRange(materials);
        return root;
    }

    // RTObject bakes its triangles (with the material index) in Awake, so the object is configured
    // while inactive and then activated. No renderer: the demo draws its own image.
    static void Add(GameObject root, string name, Mesh mesh, Vector3 position, Vector3 euler, Vector3 scale, int material)
    {
        var go = new GameObject(name);
        go.SetActive(false);
        go.transform.SetParent(root.transform, false);
        go.transform.SetPositionAndRotation(position, Quaternion.Euler(euler));
        go.transform.localScale = scale;
        go.AddComponent<MeshFilter>().sharedMesh = mesh;
        var rt = go.AddComponent<RTObject>();
        rt.materialIndex = material;
        rt.drawNormals = false;
        go.SetActive(true);
    }

    static void Place(GameObject camera, Camera cam, Vector3 position, Vector3 lookAt, float fov)
    {
        camera.transform.position = position;
        camera.transform.LookAt(lookAt);
        if (cam != null) cam.fieldOfView = fov;
    }

    // Smooth UV sphere of radius 0.5 (like Unity's sphere) with fewer triangles than Unity's 768
    public static Mesh UvSphere(int segments, int rings)
    {
        var vertices = new List<Vector3>();
        var normals = new List<Vector3>();
        var triangles = new List<int>();
        for (int i = 0; i <= rings; i++)
        {
            float theta = Mathf.PI * i / rings;
            for (int j = 0; j <= segments; j++)
            {
                float phi = 2f * Mathf.PI * j / segments;
                var n = new Vector3(Mathf.Sin(theta) * Mathf.Cos(phi), Mathf.Cos(theta), Mathf.Sin(theta) * Mathf.Sin(phi));
                vertices.Add(n * 0.5f);
                normals.Add(n);
            }
        }
        int stride = segments + 1;
        for (int i = 0; i < rings; i++)
            for (int j = 0; j < segments; j++)
            {
                int a = i * stride + j, b = a + stride, c = b + 1, d = a + 1;
                if (i != 0) triangles.AddRange(new[] { a, d, b });
                if (i != rings - 1) triangles.AddRange(new[] { d, c, b });
            }
        var mesh = new Mesh { name = $"UvSphere{segments}x{rings}" };
        mesh.SetVertices(vertices);
        mesh.SetNormals(normals);
        mesh.SetTriangles(triangles, 0);
        return mesh;
    }
}
