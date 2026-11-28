public static class MollerTrumboreMath
{
    private const float Epsilon = 1e-7f;

    public static bool Intersect(RayVector3 v0, RayVector3 e1, RayVector3 e2,
                                 RayVector3 origin, RayVector3 direction,
                                 out float t, out float u, out float v)
    {
        t = -1f;
        u = 0f;
        v = 0f;

        RayVector3 p = Cross(direction, e2);
        float det = Dot(e1, p);
        if (det > -Epsilon && det < Epsilon) return false;

        float invDet = 1.0f / det;
        RayVector3 translatedOrigin = Subtract(origin, v0);

        u = Dot(translatedOrigin, p) * invDet;
        if (u < 0.0f || u > 1.0f) return false;

        RayVector3 q = Cross(translatedOrigin, e1);
        v = Dot(direction, q) * invDet;
        if (v < 0.0f || u + v > 1.0f) return false;

        t = Dot(e2, q) * invDet;
        return true;
    }

    private static RayVector3 Cross(RayVector3 left, RayVector3 right)
    {
        return new RayVector3(
            left.y * right.z - left.z * right.y,
            left.z * right.x - left.x * right.z,
            left.x * right.y - left.y * right.x);
    }

    private static float Dot(RayVector3 left, RayVector3 right)
    {
        return left.x * right.x + left.y * right.y + left.z * right.z;
    }

    private static RayVector3 Subtract(RayVector3 left, RayVector3 right)
    {
        return new RayVector3(left.x - right.x, left.y - right.y, left.z - right.z);
    }
}
