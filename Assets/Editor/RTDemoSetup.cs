using UnityEditor;
using UnityEditor.SceneManagement;
using UnityEngine;

// Builds Assets/Scenes/TI_Shading_Demo.unity from scratch for RTTraversalDemo, which renders with
// FakePGA's path tracer: RTObject meshes, a MaterialBox (index 0 = background), an emissive light
// panel (FakePGA is lit only by emissive triangles and the background), an RTcam camera, and the
// demo component. Building it in code keeps the demo independent of other scenes.
public static class RTDemoSetup
{
    const string ScenePath = "Assets/Scenes/TI_Shading_Demo.unity";

    [MenuItem("RTCore/Prepare Traversal Demo")]
    public static void Prepare()
    {
        var scene = EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);

        Material sky = Load("sky"), gray = Load("gray_mat"), red = Load("Red_mat"),
                 cyan = Load("cyan_mat"), yellow = Load("yellow_mat"), lamp = LightMaterial();
        var box = new GameObject("MaterialBox").AddComponent<MaterialBox>();
        // Index order = RTObject.materialIndex; 0 is the background (black, dim emission)
        box.unityMaterials = new[] { sky, gray, red, cyan, yellow, lamp };

        var lightObject = new GameObject("Directional Light");
        lightObject.transform.rotation = Quaternion.Euler(50f, -30f, 0f);
        var light = lightObject.AddComponent<Light>();
        light.type = LightType.Directional;
        light.intensity = 1.2f;   // only for Unity's own view; FakePGA ignores Unity lights
        light.shadows = LightShadows.Soft;

        var camObject = new GameObject("RTCam");
        camObject.tag = "RTcam";
        camObject.transform.position = new Vector3(0f, 2.2f, -6.5f);
        camObject.transform.LookAt(new Vector3(0f, 0.4f, 0f));
        var cam = camObject.AddComponent<Camera>();
        camObject.AddComponent<CamControl>();   // right mouse to look, WASD/QE to move
        cam.fieldOfView = 45f;
        cam.clearFlags = CameraClearFlags.SolidColor;
        cam.backgroundColor = new Color(0.15f, 0.20f, 0.30f);

        // Smoothness (from the Unity materials): gray 0 = rough, yellow 0.8 = glossy,
        // red 0.99 = near mirror, cyan 1 = mirror
        Shape(PrimitiveType.Cube, "Floor", new Vector3(0f, -0.05f, 0.5f), Vector3.zero, new Vector3(8f, 0.1f, 7f), gray, 1);
        Shape(PrimitiveType.Cube, "Back Wall", new Vector3(0f, 1.5f, 3.5f), Vector3.zero, new Vector3(8f, 3f, 0.1f), gray, 1);
        Shape(PrimitiveType.Cube, "Box", new Vector3(-1.4f, 0.5f, 0.2f), new Vector3(0f, 30f, 0f), Vector3.one, red, 2);
        Shape(PrimitiveType.Sphere, "Sphere", new Vector3(0.2f, 0.7f, 1.2f), Vector3.zero, Vector3.one * 1.4f, cyan, 3);
        Shape(PrimitiveType.Cylinder, "Cylinder", new Vector3(1.7f, 0.6f, -0.3f), Vector3.zero, new Vector3(0.8f, 0.6f, 0.8f), yellow, 4);
        Shape(PrimitiveType.Cube, "Light Panel", new Vector3(0f, 3.2f, 0.6f), Vector3.zero, new Vector3(2.4f, 0.05f, 1.6f), lamp, 5);

        var demo = new GameObject("TI_Shading_Demo").AddComponent<RTTraversalDemo>();
        demo.rtCam = camObject;

        EditorSceneManager.SaveScene(scene, ScenePath);
        Debug.Log("Traversal demo scene written to " + ScenePath);
    }

    const string LightMaterialPath = "Assets/Materials/demo_light.mat";

    // Emissive panel material for FakePGA's lights (created once from sun.mat, brighter)
    static Material LightMaterial()
    {
        var existing = AssetDatabase.LoadAssetAtPath<Material>(LightMaterialPath);
        if (existing != null) return existing;
        var m = new Material(Load("sun"));
        m.SetColor("_BaseColor", Color.black);
        m.EnableKeyword("_EMISSION");
        m.SetColor("_EmissionColor", new Color(2.5f, 2.4f, 2.2f));
        AssetDatabase.CreateAsset(m, LightMaterialPath);
        return m;
    }

    static Material Load(string name)
    {
        var m = AssetDatabase.LoadAssetAtPath<Material>("Assets/Materials/" + name + ".mat");
        if (m == null) throw new System.IO.FileNotFoundException("Missing material Assets/Materials/" + name + ".mat");
        return m;
    }

    static void Shape(PrimitiveType type, string name, Vector3 position, Vector3 euler, Vector3 scale,
                      Material material, int materialIndex)
    {
        GameObject go = GameObject.CreatePrimitive(type);
        go.name = name;
        Object.DestroyImmediate(go.GetComponent<Collider>());
        go.transform.SetPositionAndRotation(position, Quaternion.Euler(euler));
        go.transform.localScale = scale;
        go.GetComponent<MeshRenderer>().sharedMaterial = material;
        go.AddComponent<RTObject>().materialIndex = materialIndex;
    }

    const string ValidationKey = "RTDemoSetup.ValidationPending";

    [MenuItem("RTCore/Run Traversal Validation")]
    public static void Test()
    {
        Prepare();
        // Entering play mode reloads the script domain, which drops update callbacks; the flag
        // lets the InitializeOnLoad hook below re-register Finish afterwards
        SessionState.SetBool(ValidationKey, true);
        EditorApplication.update += Finish;
        EditorApplication.isPlaying = true;
    }

    [InitializeOnLoadMethod]
    static void ResumeValidation()
    {
        if (SessionState.GetBool(ValidationKey, false))
            EditorApplication.update += Finish;
    }

    static void Finish()
    {
        if (!EditorApplication.isPlaying) return;
        var demo = Object.FindFirstObjectByType<RTTraversalDemo>();
        if (demo == null || !demo.SceneReady) return;
        EditorApplication.update -= Finish;
        SessionState.EraseBool(ValidationKey);
        int mismatches = demo.VerifyTraversal();
        Debug.Log("Traversal validation finished: " + mismatches + " mismatches (BVH vs brute force, 100 rays)");
        if (Application.isBatchMode) EditorApplication.Exit(mismatches == 0 ? 0 : 1);
    }
}
