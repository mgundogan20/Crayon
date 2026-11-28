public static class ClosestHitMath
{
    private const float Epsilon = 1e-7f;

    public static bool TryUpdate(bool candidateHit, float candidateT, float candidateU, float candidateV,
                                 int candidateTriangle, ref float bestT, ref float bestU,
                                 ref float bestV, ref int bestTriangle)
    {
        if (!candidateHit || candidateT <= Epsilon || candidateT >= bestT)
        {
            return false;
        }

        bestT = candidateT;
        bestU = candidateU;
        bestV = candidateV;
        bestTriangle = candidateTriangle;
        return true;
    }
}
