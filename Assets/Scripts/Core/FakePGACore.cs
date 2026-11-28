// FakePGA's per-ray algorithm without UnityEngine: primary-ray generation and one bounce of
// closest-hit tracing, shading, and shadow rays. FakePGA (Unity) calls these for every ray, and the
// dotnet reference tool under FPGA/testcases calls the same code to produce reference images for
// the FPGA accelerator.
using System;

public static class FakePGACore
{
    // The ray restarts this far above the surface, along the geometric normal
    public const float SurfaceOffset = 1e-4f;
    // Initial closest-hit distance; a ray "hit" when the result is below MissDistance
    public const float FarDistance = 1e10f;
    public const float MissDistance = 1e9f;
    // Slack on the shadow-ray length so the light's own triangle is still found
    public const float ShadowSlack = 1.001f;

    public static RtRayState GeneratePrimary(in RtCamera cam, int x, int y, uint seed)
    {
        float delta = cam.Delta;
        float deltax = (x - cam.xRes / 2) * delta;
        float deltay = (y - cam.yRes / 2) * delta;
        RayVector3 direction = RtVec.Add(RtVec.Add(RtVec.Scale(cam.right, deltax), RtVec.Scale(cam.up, deltay)),
                                         cam.forward);
        direction = RtVec.Scale(direction, 1f / RtVec.Length(direction));

        int pixel = PixelIndex(cam, x, y);
        RtRayState ray;
        ray.origin = cam.origin;
        ray.direction = RtSampling.PerturbDirection(direction, RtSampling.PrimaryOneMinusCos,
            RtSampling.Random(pixel, seed, 0, RtSampling.StreamCos),
            RtSampling.Random(pixel, seed, 0, RtSampling.StreamPhi));
        ray.rayColor = RtVec.One;
        ray.accumColor = RtVec.Zero;
        return ray;
    }

    public static int PixelIndex(in RtCamera cam, int x, int y) => y * cam.xRes + x;

    // One bounce of FakePGA.BounceBVH for a single ray
    public static void Bounce(ref RtRayState ray, RtScene scene, bool shadowRays, int pixel, uint seed, int bounce)
    {
        if (RtVec.IsZero(ray.rayColor)) return;
        int pass = bounce + 1;

        RtHit first;
        first.surfaceNormal = RtVec.Zero;
        first.shadingNormal = RtVec.Zero;
        first.material = 0; // material 0 is the background
        first.position = RtVec.Zero;
        first.distance = FarDistance;

        float bestT = first.distance;
        int tri = BvhCore.ClosestHit(scene.nodes, scene.triangles, ray.origin, ray.direction,
                                     ref bestT, out float u, out float v);
        if (tri >= 0)
            first = BvhCore.MakeHit(in scene.triangles[tri], ray.origin, ray.direction, bestT, u, v);

        RtMaterial material = scene.materials[first.material];
        ray.accumColor = RtVec.Add(ray.accumColor, RtVec.Mul(ray.rayColor, material.emission));
        ray.rayColor = RtVec.Mul(ray.rayColor, material.diffuse);

        if (first.distance >= MissDistance) return;

        ray.origin = RtVec.Add(first.position, RtVec.Scale(first.surfaceNormal, SurfaceOffset));

        // Shadow ray to a random light
        if (shadowRays && scene.lights.Length > 0)
        {
            int lightIndex = RtSampling.PickIndex(RtSampling.Random(pixel, seed, pass, RtSampling.StreamLight),
                                                  scene.lights.Length);
            ref readonly RtTriangle light = ref scene.triangles[scene.lights[lightIndex]];
            RayVector3 centroid = LightCentroid(light);
            RayVector3 toLight = RtVec.Sub(centroid, ray.origin);

            float lightDistance = RtVec.Length(toLight);
            RayVector3 lightDirection = RtVec.Scale(toLight, 1f / lightDistance);
            float cosineToLight = RtVec.Dot(first.shadingNormal, lightDirection);
            if (cosineToLight > 0f)
            {
                // Lit unless the first thing on the way is a non-emissive surface
                float shadowT = lightDistance * ShadowSlack;
                int blocker = BvhCore.ClosestHit(scene.nodes, scene.triangles, ray.origin, lightDirection,
                                                 ref shadowT, out _, out _);
                int blockerMaterial = blocker >= 0 ? scene.triangles[blocker].material : light.material;
                if (scene.materials[blockerMaterial].IsEmissive)
                    ray.accumColor = RtVec.Add(ray.accumColor,
                        RtVec.Scale(RtVec.Mul(ray.rayColor, scene.materials[light.material].emission), cosineToLight));
            }
        }

        // Mirror around the shading normal, then jitter inside a cone set by the smoothness
        float dn = RtVec.Dot(ray.direction, first.shadingNormal);
        ray.direction = RtVec.Sub(ray.direction, RtVec.Scale(first.shadingNormal, 2f * dn));
        ray.direction = RtSampling.PerturbDirection(ray.direction,
            RtSampling.OneMinusCosForSmoothness(material.smoothness),
            RtSampling.Random(pixel, seed, pass, RtSampling.StreamCos),
            RtSampling.Random(pixel, seed, pass, RtSampling.StreamPhi));
    }

    public static RayVector3 LightCentroid(in RtTriangle light)
    {
        RayVector3 sum = RtVec.Add(light.e1, light.e2);
        return RtVec.Add(light.v0, new RayVector3(sum.x / 3f, sum.y / 3f, sum.z / 3f));
    }

    // Full path for one pixel: primary ray plus `bounces` bounces
    public static RayVector3 TracePixel(in RtCamera cam, RtScene scene, int bounces, bool shadowRays,
                                        int x, int y, uint seed)
    {
        RtRayState ray = GeneratePrimary(cam, x, y, seed);
        int pixel = PixelIndex(cam, x, y);
        for (int b = 0; b < bounces; b++)
            Bounce(ref ray, scene, shadowRays, pixel, seed, b);
        return ray.accumColor;
    }

    // Display quantization used by Texture2D RGBA32 and by the FPGA frame buffer
    public static byte ToByte(float c)
    {
        if (!(c > 0f)) return 0;
        if (c >= 1f) return 255;
        return (byte)Math.Round(c * 255f, MidpointRounding.AwayFromZero);
    }
}
