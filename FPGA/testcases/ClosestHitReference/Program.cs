using System.Globalization;
using System.Text;

if (args.Length != 1)
{
    Console.Error.WriteLine("Usage: ClosestHitReference <output-vector-file>");
    return 2;
}

var cases = CreateCases();
var outputPath = Path.GetFullPath(args[0]);
Directory.CreateDirectory(Path.GetDirectoryName(outputPath)!);

using (var writer = new StreamWriter(outputPath, false, Encoding.ASCII))
{
    foreach (var testCase in cases)
    {
        WriteVector(writer, testCase);
    }
}

Console.WriteLine($"Generated {cases.Count} C# closest-hit reference vectors: {outputPath}");
return 0;

static List<ClosestHitCase> CreateCases()
{
    var cases = new List<ClosestHitCase>();
    AddCase(cases, true, 2, 0.25f, 0.5f, 7, 100, 0.1f, 0.2f, 1);
    AddCase(cases, false, 1, 0.25f, 0.5f, 8, 100, 0.1f, 0.2f, 1);
    AddCase(cases, true, 0, 0.25f, 0.5f, 9, 100, 0.1f, 0.2f, 1);
    AddCase(cases, true, -1, 0.25f, 0.5f, 10, 100, 0.1f, 0.2f, 1);
    AddCase(cases, true, 2, 0.25f, 0.5f, 11, 2, 0.1f, 0.2f, 1);
    AddCase(cases, true, 3, 0.25f, 0.5f, 12, 2, 0.1f, 0.2f, 1);
    AddCase(cases, true, 1, 0.75f, 0.125f, 13, 2, 0.1f, 0.2f, 1);
    AddCase(cases, true, 1f / 65536f, 0.5f, 0.25f, 14, 2, 0.1f, 0.2f, 1);
    AddCase(cases, true, 1e-8f, 0.5f, 0.25f, 15, 2, 0.1f, 0.2f, 1);

    var random = new Random(0x434C4F53);
    for (var i = 0; i < 256; i++)
    {
        var bestT = random.Next(1, 4097) / 256f;
        var candidateT = random.Next(-512, 8193) / 256f;
        var candidateU = random.Next(-128, 385) / 256f;
        var candidateV = random.Next(-128, 385) / 256f;
        var candidateHit = random.Next(0, 2) == 1;
        var bestU = random.Next(-128, 385) / 256f;
        var bestV = random.Next(-128, 385) / 256f;
        var bestTriangle = random.Next(-1, 4096);
        AddCase(cases, candidateHit, candidateT, candidateU, candidateV, random.Next(0, 4096),
                bestT, bestU, bestV, bestTriangle);
    }

    return cases;
}

static void AddCase(List<ClosestHitCase> cases, bool candidateHit, float candidateT,
                    float candidateU, float candidateV, int candidateTriangle,
                    float bestT, float bestU, float bestV, int bestTriangle)
{
    var initialBestT = bestT;
    var initialBestU = bestU;
    var initialBestV = bestV;
    var initialBestTriangle = bestTriangle;
    var updated = ClosestHitMath.TryUpdate(candidateHit, candidateT, candidateU, candidateV,
        candidateTriangle, ref bestT, ref bestU, ref bestV, ref bestTriangle);
    cases.Add(new ClosestHitCase(
        candidateHit, candidateT, candidateU, candidateV, candidateTriangle,
        initialBestT, initialBestU, initialBestV, initialBestTriangle,
        updated, bestT, bestU, bestV, bestTriangle));
}

static void WriteVector(StreamWriter writer, ClosestHitCase testCase)
{
    var values = new[]
    {
        testCase.CandidateHit ? 1 : 0,
        ToQ16(testCase.CandidateT),
        ToQ16(testCase.CandidateU),
        ToQ16(testCase.CandidateV),
        testCase.CandidateTriangle,
        ToQ16(testCase.InitialBestT),
        ToQ16(testCase.InitialBestU),
        ToQ16(testCase.InitialBestV),
        testCase.InitialBestTriangle,
        testCase.Updated ? 1 : 0,
        ToQ16(testCase.BestT),
        ToQ16(testCase.BestU),
        ToQ16(testCase.BestV),
        testCase.BestTriangle
    };

    writer.WriteLine(string.Join(" ", values.Select(value => unchecked((uint)value).ToString("X8", CultureInfo.InvariantCulture))));
}

static int ToQ16(float value)
{
    return checked((int)Math.Round(value * 65536.0, MidpointRounding.ToEven));
}

readonly record struct ClosestHitCase(
    bool CandidateHit,
    float CandidateT,
    float CandidateU,
    float CandidateV,
    int CandidateTriangle,
    float InitialBestT,
    float InitialBestU,
    float InitialBestV,
    int InitialBestTriangle,
    bool Updated,
    float BestT,
    float BestU,
    float BestV,
    int BestTriangle);
