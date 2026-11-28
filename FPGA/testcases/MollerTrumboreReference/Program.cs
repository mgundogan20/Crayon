using System.Globalization;
using System.Text;

if (args.Length != 1)
{
    Console.Error.WriteLine("Usage: MollerTrumboreReference <output-vector-file>");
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

Console.WriteLine($"Generated {cases.Count} C# reference vectors: {outputPath}");
return 0;

static List<IntersectionCase> CreateCases()
{
    var cases = new List<IntersectionCase>();
    var unitTriangleV0 = new RayVector3(0, 0, 0);
    var unitTriangleE1 = new RayVector3(1, 0, 0);
    var unitTriangleE2 = new RayVector3(0, 1, 0);

    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.25f, 0.25f, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0, 0.5f, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.5f, 0, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.5f, 0.5f, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(1.25f, 0.25f, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.25f, 1.25f, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.25f, 0.25f, 2), new RayVector3(1, 0, 0));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.25f, 0.25f, -2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.25f, 0.25f, -2), new RayVector3(0, 0, 1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, new RayVector3(2, 0, 0),
        new RayVector3(0.25f, 0.25f, 2), new RayVector3(0, 0, -1));
    AddCase(cases, unitTriangleV0, unitTriangleE1, unitTriangleE2,
        new RayVector3(0.25f, 0.25f, 2), new RayVector3(1, 0, -0.00000001f));

    var random = new Random(0x43524159);
    for (var i = 0; i < 128; i++)
    {
        var v0 = new RayVector3(RandomCoord(random), RandomCoord(random), RandomCoord(random));
        var e1 = new RayVector3(1 + RandomSmall(random), RandomSmall(random), RandomSmall(random));
        var e2 = new RayVector3(RandomSmall(random), 1 + RandomSmall(random), RandomSmall(random));
        var direction = new RayVector3(RandomSmall(random), RandomSmall(random), -1);
        var alpha = random.Next(16, 97) / 256f;
        var beta = random.Next(16, 97) / 256f;
        if (alpha + beta > 0.9f)
        {
            beta = 0.25f;
        }

        var distance = random.Next(256, 1025) / 256f;
        var point = AddVector3(v0, AddVector3(Scale(e1, alpha), Scale(e2, beta)));
        AddCase(cases, v0, e1, e2, Subtract(point, Scale(direction, distance)), direction);

        var outsideAlpha = i % 2 == 0 ? -0.25f : 1.25f;
        var outsidePoint = AddVector3(v0, AddVector3(Scale(e1, outsideAlpha), Scale(e2, 0.25f)));
        AddCase(cases, v0, e1, e2, Subtract(outsidePoint, Scale(direction, distance)), direction);
    }

    return cases;
}

static void AddCase(List<IntersectionCase> cases, RayVector3 v0, RayVector3 e1, RayVector3 e2,
                    RayVector3 origin, RayVector3 direction)
{
    var hit = MollerTrumboreMath.Intersect(v0, e1, e2, origin, direction, out var t, out var u, out var v);
    cases.Add(new IntersectionCase(v0, e1, e2, origin, direction, hit, t, u, v));
}

static void WriteVector(StreamWriter writer, IntersectionCase testCase)
{
    var values = new List<int>(19);
    AddVector(values, testCase.V0);
    AddVector(values, testCase.E1);
    AddVector(values, testCase.E2);
    AddVector(values, testCase.Origin);
    AddVector(values, testCase.Direction);
    values.Add(testCase.Hit ? 1 : 0);
    values.Add(ToQ16(testCase.T));
    values.Add(ToQ16(testCase.U));
    values.Add(ToQ16(testCase.V));

    writer.WriteLine(string.Join(" ", values.Select(value => unchecked((uint)value).ToString("X8", CultureInfo.InvariantCulture))));
}

static void AddVector(List<int> values, RayVector3 vector)
{
    values.Add(ToQ16(vector.x));
    values.Add(ToQ16(vector.y));
    values.Add(ToQ16(vector.z));
}

static int ToQ16(float value)
{
    return checked((int)Math.Round(value * 65536.0, MidpointRounding.ToEven));
}

static float RandomCoord(Random random)
{
    return random.Next(-512, 513) / 256f;
}

static float RandomSmall(Random random)
{
    return random.Next(16, 97) / 256f;
}

static RayVector3 AddVector3(RayVector3 left, RayVector3 right)
{
    return new RayVector3(left.x + right.x, left.y + right.y, left.z + right.z);
}

static RayVector3 Subtract(RayVector3 left, RayVector3 right)
{
    return new RayVector3(left.x - right.x, left.y - right.y, left.z - right.z);
}

static RayVector3 Scale(RayVector3 vector, float scale)
{
    return new RayVector3(vector.x * scale, vector.y * scale, vector.z * scale);
}

readonly record struct IntersectionCase(
    RayVector3 V0,
    RayVector3 E1,
    RayVector3 E2,
    RayVector3 Origin,
    RayVector3 Direction,
    bool Hit,
    float T,
    float U,
    float V);
