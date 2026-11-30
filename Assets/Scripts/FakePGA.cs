using System.Collections.Generic;
using System.IO;
using System.IO.Ports;
using System.Threading.Tasks;
using UnityEngine;

public struct RTRay
{
    public Vector3 origin;
    public Vector3 direction;
    public Vector3 ray_col;
    public Vector3 accum_col;
}

public struct Hit
{
    public float distance;
    public Vector3 position;
    public Vector3 surface_normal;   // geometric (face) normal
    public Vector3 shading_normal;   // interpolated vertex normal
    public int material_id;
}

public class FakePGA : MonoBehaviour
{

    // Lists to hold objects and primitives
    public List<RTObject> loadedMeshes = new List<RTObject>();
    public Triangle[] all_tri = new Triangle[0];
    public int[] light_triangles = new int[0];
    public bool shadowRaysOn = true;
    public bool useOccluded = true; // false: shadow rays use ClosestHit, as before Occluded existed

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

    // FPGA mode: send the camera over UART and display the frame the FPGA sends back.
    // System.IO.Ports needs Player Settings > Api Compatibility Level = .NET Framework.
    public bool usingFPGA = false;
    // FPGA mode only: show frames on the board's VGA monitor (render command A5 5F). The FPGA then
    // sends no pixels, just one done byte per frame, so nothing is drawn here. Set X_res = Y_res = 250
    // (the FPGA's VGA frame buffer); larger frames are cropped on the monitor.
    public bool fpgaVgaOnly = false;
    public string fpgaPort = "COM4";
    public int fpgaBaud = 3_000_000;
    // Round trip of the last FPGA frame (send camera -> last pixel received), in milliseconds
    public float lastFpgaFrameMs;


    // Start is called once before the first execution of Update after the MonoBehaviour is created
    void Start()
    {
        // Find the tree in the scene
        bvh = Object.FindObjectsByType<BVH>(FindObjectsSortMode.None)[0];

        // Find all active instances of RTObject and populate the list
        RTObject[] foundScripts = Object.FindObjectsByType<RTObject>(FindObjectsSortMode.None);
        loadedMeshes.AddRange(foundScripts);

        // Hookup the camera with the tag "RTcam" to GeneratePrimaries
        rtCam = GameObject.FindWithTag("RTcam");
        if (rtCam == null)
        {
            Debug.LogError("FakePGA: no GameObject tagged RTcam found");
            return;
        }
        fov = rtCam.GetComponent<Camera>().fieldOfView;

        // Populate triangle array (BVH leaf ids index into it)
        List<Triangle> tris = new List<Triangle>();
        foreach(RTObject obj in loadedMeshes){
            tris.AddRange(obj.mesh.triangles);
        }
        all_tri = tris.ToArray();

        // Light sources = emissive triangles
        List<int> lights = new List<int>();
        for (int triangleIndex = 0; triangleIndex < all_tri.Length; triangleIndex++){
            int materialId = all_tri[triangleIndex].material_id;
            if (materialId != 0 && RTObject.materials[materialId].emissionColor != Vector3.zero) lights.Add(triangleIndex);
        }
        light_triangles = lights.ToArray();

        if (usingFPGA)
        {
            bvh.createTree();
            LoadScene();
        }
    }

    // Update is called once per frame: trace a frame as soon as the BVH is ready
    void Update()
    {
        if (rtCam == null || bvh == null || !bvh.IsBuilt) return;
        Frame();
    }

    void Frame(){
        CheckCameraMoved();
        if (usingFPGA != lastUsingFPGA)
        {
            // Don't average software and FPGA frames together
            lastUsingFPGA = usingFPGA;
            resetAccumulation = true;
            cameraGeneration++;
        }
        if (usingFPGA)
        {
            FpgaFrame();
            return;
        }
        if (AccumulationFull && !resetAccumulation) return; // image already converged to the cap

        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        RTRay[,] rays = GeneratePrimaries(rtCam, fov, X_res, Y_res);

        for (int i=0; i<num_bounces ;i++){
            // DrawDebugRays(rays);
            BounceBVH(rays);
        }

        RenderFrame(rays);

        lastFrameMs = (float)stopwatch.Elapsed.TotalMilliseconds;
    }


    void BounceBVH(RTRay[,] rays)
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        const float EPSILON = 1e-7f;
        int width = rays.GetLength(0);
        int height = rays.GetLength(1);

        // Every ray of the frame is a separate work item; each (x, y) only writes its own rays[x, y]
        System.Threading.Tasks.Parallel.For(0, width * height, i => {
            int x = i / height;
            int y = i % height;
            {
                ref RTRay ray = ref rays[x, y];
                if (ray.ray_col == Vector3.zero) return;

                Hit first_hit;
                first_hit.surface_normal = new Vector3(0,0,0);
                first_hit.shading_normal = new Vector3(0,0,0);
                first_hit.material_id = 0; //material[0] Should be the background material
                first_hit.position = new Vector3(0,0,0);
                first_hit.distance = 1e10f;

                // Traversal tests triangles at the leaves and culls boxes beyond the closest hit
                bvh.ClosestHit(ray, all_tri, ref first_hit);

                // Update color
                ray.accum_col += Vector3.Scale(ray.ray_col, RTObject.materials[first_hit.material_id].emissionColor);
                ray.ray_col = Vector3.Scale(ray.ray_col, RTObject.materials[first_hit.material_id].diffuseColor);
                
                // Update ray
                if (first_hit.distance < 1e9f){
                    ray.origin = first_hit.position + (first_hit.surface_normal*1e-4f);

                    // Shadow ray to a random light
                    // Skipped when the surface absorbs everything: nothing it receives would reach the camera
                    if (shadowRaysOn && ray.ray_col != Vector3.zero){
                        ref readonly Triangle light = ref all_tri[light_triangles[RandomIndex(light_triangles.Length)]];
                        Vector3 toLight = light.V0 - ray.origin;

                        float lightDistance = Mathf.Sqrt(Vector3.Dot(toLight, toLight));
                        Vector3 lightDirection = toLight * (1f / lightDistance);
                        float cosineToLight = Vector3.Dot(first_hit.shading_normal, lightDirection);

                        if (cosineToLight > 0f && LightVisible(ray.origin, lightDirection, lightDistance, light.material_id))
                            ray.accum_col += Vector3.Scale(ray.ray_col, RTObject.materials[light.material_id].emissionColor) * cosineToLight;
                    }
                    ray.direction -= first_hit.shading_normal * 2 * Vector3.Dot(ray.direction, first_hit.shading_normal);
                    ray.direction = PerturbDirection(ray.direction, (Mathf.PI/256f) * (0xFF - RTObject.materials[first_hit.material_id].smoothness));
                }
            }
        });

        lastBounceMs = (float)stopwatch.Elapsed.TotalMilliseconds;
    }

    // Shadow test: true if nothing blocks the way from origin to a light lightDistance away
    bool LightVisible(Vector3 origin, Vector3 direction, float lightDistance, int lightMaterialId)
    {
        // Any-hit: the ray stops just short of the light, so any hit on the way means it is blocked
        if (useOccluded)
            return !bvh.Occluded(origin, direction, all_tri, lightDistance * 0.999f);

        // Closest-hit: lit unless the first thing on the way is a non-emissive surface
        RTRay shadow;
        shadow.origin = origin;
        shadow.direction = direction;
        shadow.ray_col = Vector3.zero;
        shadow.accum_col = Vector3.zero;

        Hit blocker;
        blocker.surface_normal = Vector3.zero;
        blocker.shading_normal = Vector3.zero;
        blocker.material_id = lightMaterialId; // stays the light if nothing is hit
        blocker.position = Vector3.zero;
        blocker.distance = lightDistance * 1.001f; // slack so the light's own triangle is found
        bvh.ClosestHit(shadow, all_tri, ref blocker);

        return RTObject.materials[blocker.material_id].emissionColor != Vector3.zero;
    }

    // Möller–Trumbore, test only: returns true with distance t and barycentrics u, v when the
    // ray hits the triangle. Normals and position are left to MakeHit, which runs once per ray
    // for the closest hit instead of for every candidate. Called by BVH.ClosestHit at the leaves.
    public static bool IntersectTriangle(in Triangle tri, Vector3 origin, Vector3 direction,
                                         out float t, out float u, out float v)
    {
        const float EPSILON = 1e-7f;
        t = -1f; u = 0f; v = 0f;

        // Begin calculating determinant; also used for u
        Vector3 P = Vector3.Cross(direction, tri.E2);
        float det = Vector3.Dot(tri.E1, P);

        // Ray is parallel to the triangle plane
        if (det > -EPSILON && det < EPSILON) return false;

        float invDet = 1.0f / det;

        // Distance from V0 to ray origin
        Vector3 T = origin - tri.V0;

        // First barycentric coordinate
        u = Vector3.Dot(T, P) * invDet;
        if (u < 0.0f || u > 1.0f) return false;

        // Second barycentric coordinate
        Vector3 Q = Vector3.Cross(T, tri.E1);
        v = Vector3.Dot(direction, Q) * invDet;
        if (v < 0.0f || u + v > 1.0f) return false;

        // Distance along the ray to the hit point
        t = Vector3.Dot(tri.E2, Q) * invDet;
        return true;
    }

    // Builds the full Hit for the closest triangle from its t, u, v
    public static Hit MakeHit(in Triangle tri, in RTRay ray, float t, float u, float v)
    {
        Hit hit;
        hit.distance = t;
        hit.position = ray.origin + t * ray.direction;
        hit.surface_normal = Vector3.Cross(tri.E1, tri.E2);
        hit.surface_normal /= hit.surface_normal.magnitude;
        // Smooth shading: interpolate the vertex normals with the barycentrics
        hit.shading_normal = ((1f - u - v) * tri.N0 + u * tri.N1 + v * tri.N2).normalized;
        hit.material_id = tri.material_id;
        return hit;
    }

    //--------------------------------------------------------------
    // FPGA path
    //
    // Request: A5 5E + 60-byte camera record <HHI13f>:
    //   x_resolution, y_resolution, seed, origin.xyz, forward.xyz, right.xyz, up.xyz, angle_step
    // Reply: x_resolution * y_resolution pixel records <I3f> (16 bytes): pixel index, accumulated color.
    //   Pixel index i is at x = i % width, y = i / width; records may arrive in any order.
    // Scene load (LoadScene): light records are <i3f>, the light triangle's material_id and V0.
    // Sizes must match camera_bytes / pixel_index_bytes / color_bytes / pixel_bytes / light_bytes in top.v.

    const byte FpgaSync = 0xA5;
    const byte FpgaLoadCommand = 0x5A;
    const byte FpgaRenderCommand = 0x5E;
    const byte FpgaRenderVgaCommand = 0x5F;   // VGA only: the reply is FpgaDoneByte instead of the pixels
    const byte FpgaDoneByte = 0xD0;
    const int FpgaVgaFrameTimeoutMs = 60000;  // a VGA-only frame sends nothing until it is done
    const int CameraBytes = 2 + 2 + 4 + 4 * 3 * 4 + 4;
    const int PixelIndexBytes = 4;                    // u32 y * width + x
    const int ColorBytes = 3 * 4;                     // float3 accumulated color
    const int PixelBytes = PixelIndexBytes + ColorBytes;
    const int FpgaReadTimeoutMs = 2000; // longest silence allowed between received bytes

    SerialPort fpgaSerial;
    Task<byte[]> fpgaRequest;           // frame in flight, null when idle
    int fpgaRequestGeneration;          // cameraGeneration when the request was sent
    int fpgaRequestWidth, fpgaRequestHeight;
    bool fpgaRequestVgaOnly;            // the request was A5 5F: its reply is the done byte
    System.Diagnostics.Stopwatch fpgaStopwatch;
    bool fpgaErrorLogged;
    int cameraGeneration;               // bumped whenever accumulation resets, so stale frames are dropped
    bool lastUsingFPGA;

    void FpgaFrame()
    {
        // Collect a finished request
        if (fpgaRequest != null && fpgaRequest.IsCompleted)
        {
            if (fpgaRequest.IsFaulted)
            {
                LogFpgaError("FakePGA: FPGA frame failed: " + fpgaRequest.Exception.GetBaseException().Message);
                CloseFpga(); // reopened on the next request
            }
            else if (fpgaRequestGeneration == cameraGeneration)
            {
                fpgaErrorLogged = false;
                lastFpgaFrameMs = (float)fpgaStopwatch.Elapsed.TotalMilliseconds;
                lastFrameMs = lastFpgaFrameMs;
                if (!fpgaRequestVgaOnly)
                    RenderFrame(DecodeFpgaFrame(fpgaRequest.Result, fpgaRequestWidth, fpgaRequestHeight));
                else if (fpgaRequest.Result[0] != FpgaDoneByte)
                    LogFpgaError("FakePGA: expected the FPGA's done byte, got 0x" + fpgaRequest.Result[0].ToString("X2"));
            }
            // otherwise the camera moved while the frame was in flight: drop it
            fpgaRequest = null;
        }
        if (fpgaRequest != null) return;                    // still waiting for pixels
        if (AccumulationFull && !resetAccumulation) return; // image already converged to the cap

        if (X_res < 1 || X_res > ushort.MaxValue || Y_res < 1 || Y_res > ushort.MaxValue)
        {
            LogFpgaError("FakePGA: X_res and Y_res must be between 1 and 65535 in FPGA mode");
            return;
        }
        if (!OpenFpga()) return;

        // Everything that touches Unity objects happens here, on the main thread
        byte[] packet = BuildCameraPacket();
        SerialPort serial = fpgaSerial;
        bool vgaOnly = fpgaVgaOnly;
        int byteCount = vgaOnly ? 1 : X_res * Y_res * PixelBytes;
        int readTimeoutMs = vgaOnly ? FpgaVgaFrameTimeoutMs : FpgaReadTimeoutMs;
        fpgaRequestVgaOnly = vgaOnly;
        fpgaRequestWidth = X_res;
        fpgaRequestHeight = Y_res;
        fpgaRequestGeneration = cameraGeneration;
        fpgaStopwatch = System.Diagnostics.Stopwatch.StartNew();
        fpgaRequest = Task.Run(() => ExchangeFrame(serial, packet, byteCount, readTimeoutMs));
    }

    bool OpenFpga()
    {
        if (fpgaSerial != null && fpgaSerial.IsOpen) return true;
        try
        {
            fpgaSerial = new SerialPort(fpgaPort, fpgaBaud, Parity.None, 8, StopBits.One);
            fpgaSerial.ReadTimeout = FpgaReadTimeoutMs;
            fpgaSerial.WriteTimeout = FpgaReadTimeoutMs;
            fpgaSerial.Open();
            return true;
        }
        catch (System.Exception exception)
        {
            LogFpgaError("FakePGA: could not open " + fpgaPort + ": " + exception.Message);
            fpgaSerial = null;
            return false;
        }
    }

    void CloseFpga()
    {
        if (fpgaSerial != null)
        {
            try { fpgaSerial.Close(); } catch (System.Exception) { }
            fpgaSerial = null;
        }
    }

    void OnDestroy()
    {
        CloseFpga();
    }

    // Errors repeat every Update until something changes, so only the first one is logged
    void LogFpgaError(string message)
    {
        if (fpgaErrorLogged) return;
        fpgaErrorLogged = true;
        Debug.LogError(message);
    }

    byte[] BuildCameraPacket()
    {
        Transform cameraTransform = rtCam.transform;
        float angleStep = (Mathf.PI * fov / 180) / Y_res; // same as delta in GeneratePrimaries

        using (MemoryStream stream = new MemoryStream(2 + CameraBytes))
        using (BinaryWriter writer = new BinaryWriter(stream)) // BinaryWriter is always little-endian
        {
            writer.Write(FpgaSync);
            writer.Write(fpgaVgaOnly ? FpgaRenderVgaCommand : FpgaRenderCommand);
            writer.Write((ushort)X_res);
            writer.Write((ushort)Y_res);
            writer.Write((uint)Random.Range(int.MinValue, int.MaxValue)); // seed for the hardware's jitter
            WriteVector(writer, cameraTransform.position);
            WriteVector(writer, cameraTransform.forward);
            WriteVector(writer, cameraTransform.right);
            WriteVector(writer, cameraTransform.up);
            writer.Write(angleStep);
            writer.Flush();
            Debug.Assert(stream.Length == 2 + CameraBytes);
            return stream.ToArray();
        }
    }

    void LoadScene()
    {
        if (!OpenFpga()) return;

        BVH.Node[] nodes = bvh.Nodes;
        List<Mat> materials = RTObject.materials;
        byte[] packet;
        using (MemoryStream stream = new MemoryStream())
        using (BinaryWriter writer = new BinaryWriter(stream)) // little-endian
        {
            writer.Write(FpgaSync);
            writer.Write(FpgaLoadCommand);
            writer.Write((ushort)nodes.Length);
            writer.Write((ushort)all_tri.Length);
            writer.Write((byte)materials.Count);
            writer.Write((ushort)light_triangles.Length);

            foreach (BVH.Node node in nodes)
            {
                writer.Write(node.left);
                writer.Write(node.right);
                WriteVector(writer, node.aabbox.min);
                WriteVector(writer, node.aabbox.max);
            }
            foreach (Triangle triangle in all_tri)
            {
                writer.Write(triangle.material_id);
                WriteVector(writer, triangle.V0);
                WriteVector(writer, triangle.E1);
                WriteVector(writer, triangle.E2);
                WriteVector(writer, triangle.N0);
                WriteVector(writer, triangle.N1);
                WriteVector(writer, triangle.N2);
            }
            foreach (Mat material in materials)
            {
                WriteVector(writer, material.diffuseColor);
                WriteVector(writer, material.emissionColor);
                writer.Write(material.smoothness);
            }
            // Light: the emissive triangle's material_id and V0, so the hardware needn't look up the triangle
            foreach (int triangleIndex in light_triangles)
            {
                writer.Write(all_tri[triangleIndex].material_id);
                WriteVector(writer, all_tri[triangleIndex].V0);
            }

            writer.Flush();
            packet = stream.ToArray();
        }

        // A full scene takes about a second at 3 Mbaud, so don't time out while it goes out
        fpgaSerial.WriteTimeout = SerialPort.InfiniteTimeout;
        fpgaSerial.Write(packet, 0, packet.Length);
        fpgaSerial.WriteTimeout = FpgaReadTimeoutMs;

        Debug.Log("FakePGA: scene sent to the FPGA: " + nodes.Length + " nodes, " + all_tri.Length + " triangles, "
                  + materials.Count + " materials, " + light_triangles.Length + " lights (" + packet.Length + " bytes)");
    }

    static void WriteVector(BinaryWriter writer, Vector3 vector)
    {
        writer.Write(vector.x);
        writer.Write(vector.y);
        writer.Write(vector.z);
    }

    // Runs on a worker thread: must not touch Unity objects
    static byte[] ExchangeFrame(SerialPort serial, byte[] packet, int byteCount, int readTimeoutMs)
    {
        serial.ReadTimeout = readTimeoutMs;
        serial.DiscardInBuffer();
        serial.Write(packet, 0, packet.Length);

        byte[] frame = new byte[byteCount];
        int received = 0;
        while (received < byteCount)
            received += serial.Read(frame, received, byteCount - received); // throws TimeoutException
        return frame;
    }

    // Each record carries its pixel index i = y * width + x, so records may arrive in any order;
    // only accum_col is used by RenderFrame
    static RTRay[,] DecodeFpgaFrame(byte[] frame, int width, int height)
    {
        RTRay[,] rays = new RTRay[width, height];
        for (int record = 0; record < width * height; record++)
        {
            int offset = record * PixelBytes;
            uint receivedIndex = System.BitConverter.ToUInt32(frame, offset);
            if (receivedIndex >= (uint)(width * height)) continue; // corrupt record: leave the pixel black
            int pixelIndex = (int)receivedIndex;
            int colorOffset = offset + PixelIndexBytes;
            rays[pixelIndex % width, pixelIndex / width].accum_col = new Vector3(
                System.BitConverter.ToSingle(frame, colorOffset),
                System.BitConverter.ToSingle(frame, colorOffset + 4),
                System.BitConverter.ToSingle(frame, colorOffset + 8));
        }
        return rays;
    }

    //--------------------------------------------------------------

    private RTRay[,] GeneratePrimaries(GameObject camera, float fov, int X_res, int Y_res)
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        Vector3 camera_origin = camera.transform.position;
        Vector3 camera_direction = camera.transform.forward;
        Vector3 right = camera.transform.right;
        Vector3 up = camera.transform.up;

        RTRay[,] rays = new RTRay[X_res, Y_res];
        float delta = (Mathf.PI * fov/180)/ Y_res;

        // TODO: Should be done with matrices
        for(int cur_x=0; cur_x<X_res; cur_x++){
            for(int cur_y=0; cur_y<Y_res; cur_y++){
                float deltax = (cur_x-X_res/2)*delta;
                float deltay = (cur_y-Y_res/2)*delta;
                Vector3 direction = (deltax*right + deltay*up) + camera_direction;
                direction /= direction.magnitude;
            
                rays[cur_x, cur_y].origin = camera_origin;
                rays[cur_x, cur_y].direction = PerturbDirection(direction, delta*0.5f);

                
                rays[cur_x, cur_y].ray_col = new Vector3(1, 1, 1);
                rays[cur_x, cur_y].accum_col = new Vector3(0, 0, 0);            }
        }

        lastPrimariesMs = (float)stopwatch.Elapsed.TotalMilliseconds;
        return rays;
    }

    // Debug: one pixel per ray drawn over the Game view
    Texture2D debugTex;
    public int accumFrames = 0;
    Color[] accum;      // running sum since the last reset
    Color[] display;    // accum / accumCount, uploaded to debugTex
    int accumCount = 0;
    bool resetAccumulation = true;
    Vector3 lastCameraPosition;
    Quaternion lastCameraRotation;

    bool AccumulationFull => accumFrames > 0 && accumCount >= accumFrames;

    void CheckCameraMoved()
    {
        Transform cameraTransform = rtCam.transform;
        if (cameraTransform.position != lastCameraPosition || cameraTransform.rotation != lastCameraRotation)
        {
            lastCameraPosition = cameraTransform.position;
            lastCameraRotation = cameraTransform.rotation;
            resetAccumulation = true;
            cameraGeneration++;
        }
    }

    void RenderFrame(RTRay[,] rays)
    {
        int w = rays.GetLength(0), h = rays.GetLength(1);
        if (debugTex == null || debugTex.width != w || debugTex.height != h)
        {
            debugTex = new Texture2D(w, h, TextureFormat.RGBA32, false);
            debugTex.filterMode = FilterMode.Point;
            accum = new Color[w * h];   // zero-filled by default
            display = new Color[w * h];
            resetAccumulation = true;
        }
        if (resetAccumulation)
        {
            System.Array.Clear(accum, 0, accum.Length);
            accumCount = 0;
            resetAccumulation = false;
        }

        Vector3 c;
        for (int x = 0; x < w; x++)
        {
            for (int y = 0; y < h; y++)
            {
                c = rays[x, y].accum_col;
                accum[y * w + x] += new Color(c.x, c.y, c.z, 1.0f);
            }
        }
        accumCount++;

        // Show the running average
        float inverseCount = 1.0f / accumCount;
        for (int pixel = 0; pixel < accum.Length; pixel++)
            display[pixel] = accum[pixel] * inverseCount;
        debugTex.SetPixels(display);
        debugTex.Apply();
    }

    void OnGUI()
    {
        if (debugTex != null)
            GUI.DrawTexture(new Rect(0, 0, Screen.width, Screen.height), debugTex, ScaleMode.ScaleToFit);
    }

    // Debug: draw every stride-th ray in the Scene view, colored by ray_col
    void DrawDebugRays(RTRay[,] rays, int stride = 40, float length = 0.25f, float duration = 10.0f)
    {
        for (int x = 0; x < rays.GetLength(0); x += stride)
        {
            for (int y = 0; y < rays.GetLength(1); y += stride)
            {
                Vector3 c = rays[x, y].ray_col;
                Debug.DrawRay(rays[x, y].origin, rays[x, y].direction.normalized * length, new Color(c.x, c.y, c.z), duration);
            }
        }
    }

    // UnityEngine.Random only works on the main thread, so each thread gets its own System.Random
    [System.ThreadStatic] static System.Random threadRng;    static int rngSeed = System.Environment.TickCount;

    static float RandomRange(float min, float max)
    {
        if (threadRng == null)
            threadRng = new System.Random(System.Threading.Interlocked.Increment(ref rngSeed));
        return min + (float)threadRng.NextDouble() * (max - min);
    }

    static int RandomIndex(int count)
    {
        if (threadRng == null)
            threadRng = new System.Random(System.Threading.Interlocked.Increment(ref rngSeed));
        return threadRng.Next(count);
    }

    public static Vector3 PerturbDirection(Vector3 initial, float maxAngleRad)
    {
        // Get angle from z
        float cosTheta = RandomRange(Mathf.Cos(maxAngleRad), 1f);
        float sinTheta = Mathf.Sqrt(1f - cosTheta * cosTheta);

        // Get angle from x
        float phi = RandomRange(0f, 2*Mathf.PI);

        // Convert to cartesian
        Vector3 localDir = new Vector3(
            sinTheta * Mathf.Cos(phi),
            cosTheta,
            sinTheta * Mathf.Sin(phi)
        );

        // Rotation maps z axis to initial direction
        Quaternion rotationToNormal = Quaternion.FromToRotation(Vector3.up, initial);

        // Rotate to align
        return rotationToNormal * localDir;
    }

}
