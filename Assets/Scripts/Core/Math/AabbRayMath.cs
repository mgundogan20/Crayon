public static class AabbRayMath
{
    public static float SafeInverse(float direction)
    {
        if (direction > -1e-8f && direction < 1e-8f)
        {
            return direction < 0f ? -1e30f : 1e30f;
        }

        return 1f / direction;
    }

    public static bool Intersect(RayVector3 min, RayVector3 max, RayVector3 origin,
                                 RayVector3 inverseDirection, float tMax, out float tEntry)
    {
        float xn = float.NegativeInfinity, xf = float.PositiveInfinity;
        float yn = float.NegativeInfinity, yf = float.PositiveInfinity;
        float zn = float.NegativeInfinity, zf = float.PositiveInfinity;

        if (IsParallel(inverseDirection.x))
        {
            if (origin.x < min.x || origin.x > max.x)
            {
                tEntry = 0f;
                return false;
            }
        }
        else
        {
            float tx0 = (min.x - origin.x) * inverseDirection.x;
            float tx1 = (max.x - origin.x) * inverseDirection.x;
            xn = tx0 < tx1 ? tx0 : tx1;
            xf = tx0 < tx1 ? tx1 : tx0;
        }

        if (IsParallel(inverseDirection.y))
        {
            if (origin.y < min.y || origin.y > max.y)
            {
                tEntry = 0f;
                return false;
            }
        }
        else
        {
            float ty0 = (min.y - origin.y) * inverseDirection.y;
            float ty1 = (max.y - origin.y) * inverseDirection.y;
            yn = ty0 < ty1 ? ty0 : ty1;
            yf = ty0 < ty1 ? ty1 : ty0;
        }

        if (IsParallel(inverseDirection.z))
        {
            if (origin.z < min.z || origin.z > max.z)
            {
                tEntry = 0f;
                return false;
            }
        }
        else
        {
            float tz0 = (min.z - origin.z) * inverseDirection.z;
            float tz1 = (max.z - origin.z) * inverseDirection.z;
            zn = tz0 < tz1 ? tz0 : tz1;
            zf = tz0 < tz1 ? tz1 : tz0;
        }

        float tNear = xn > yn ? xn : yn;
        tNear = tNear > zn ? tNear : zn;
        tNear = tNear > 0f ? tNear : 0f;
        float tFar = xf < yf ? xf : yf;
        tFar = tFar < zf ? tFar : zf;
        tFar = tFar < tMax ? tFar : tMax;

        tEntry = tNear;
        return tNear <= tFar;
    }

    private static bool IsParallel(float inverseDirection)
    {
        return inverseDirection >= 1e30f || inverseDirection <= -1e30f;
    }
}
