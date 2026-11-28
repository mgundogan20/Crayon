using System.Globalization;
using System.Text;

if (args.Length != 1)
{
    Console.Error.WriteLine("Usage: AabbReference <output-vector-file>");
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

Console.WriteLine($"Generated {cases.Count} C# AABB reference vectors: {outputPath}");
return 0;

static List<AabbCase> CreateCases()
{
    var cases = new List<AabbCase>();
    var min = new RayVector3(-1, -1, -1);
    var max = new RayVector3(1, 1, 1);

    AddCase(cases, min, max, new RayVector3(-3, 0, 0), new RayVector3(1, 0, 0), 10);
    AddCase(cases, min, max, new RayVector3(0, 0, 0), new RayVector3(1, 0, 0), 1);
    AddCase(cases, min, max, new RayVector3(-3, 2, 0), new RayVector3(1, 0, 0), 10);
    AddCase(cases, min, max, new RayVector3(-3, 1, 0), new RayVector3(1, 0, 0), 10);
    AddCase(cases, min, max, new RayVector3(-3, 2, 0), new RayVector3(1, -0.5f, 0), 10);
    AddCase(cases, min, max, new RayVector3(-3, 2, 0), new RayVector3(1, -0.5f, 0), 1.99f);
    AddCase(cases, min, max, new RayVector3(-3, 2, 0), new RayVector3(1, -0.5f, 0), 2);
    AddCase(cases, min, max, new RayVector3(3, 0, 0), new RayVector3(-1, 0, 0), 10);
    AddCase(cases, min, max, new RayVector3(0, 0, 0), new RayVector3(0, 0, 0), 10);
    AddCase(cases, min, max, new RayVector3(3, 0, 0), new RayVector3(0, 0, 0), 10);
    AddCase(cases, min, max, new RayVector3(0, 0, 0), new RayVector3(1, 0, 0), -1);
    AddCase(cases, min, max, new RayVector3(-3, 0, 0), new RayVector3(0.00000001f, 0, 0), 10);

    var random = new Random(0x41414242);
    for (var i = 0; i < 128; i++)
    {
        var boxMin = new RayVector3(RandomCoord(random), RandomCoord(random), RandomCoord(random));
        var size = new RayVector3(RandomSize(random), RandomSize(random), RandomSize(random));
        var boxMax = AddVector3(boxMin, size);
        var target = new RayVector3(
            boxMin.x + size.x * RandomFraction(random),
            boxMin.y + size.y * RandomFraction(random),
            boxMin.z + size.z * RandomFraction(random));
        var direction = new RayVector3(RandomDirection(random), RandomDirection(random), RandomDirection(random));
        var distance = random.Next(256, 2049) / 256f;
        AddCase(cases, boxMin, boxMax, Subtract(target, Scale(direction, distance)), direction, 16);
        AddCase(cases, boxMin, boxMax, AddVector3(target, Scale(direction, 16)), direction, 16);
    }

    return cases;
}

static void AddCase(List<AabbCase> cases, RayVector3 min, RayVector3 max, RayVector3 origin,
                    RayVector3 direction, float tMax)
{
    var inverseDirection = new RayVector3(
        AabbRayMath.SafeInverse(direction.x),
        AabbRayMath.SafeInverse(direction.y),
        AabbRayMath.SafeInverse(direction.z));
    var hit = AabbRayMath.Intersect(min, max, origin, inverseDirection, tMax, out var tEntry);
    cases.Add(new AabbCase(min, max, origin, direction, tMax, hit, tEntry));
}

static void WriteVector(StreamWriter writer, AabbCase testCase)
{
    var values = new List<int>(15);
    AddVector(values, testCase.Min);
    AddVector(values, testCase.Max);
    AddVector(values, testCase.Origin);
    AddVector(values, testCase.Direction);
    values.Add(ToQ16(testCase.TMax));
    values.Add(testCase.Hit ? 1 : 0);
    values.Add(ToQ16(testCase.Hit ? testCase.TEntry : 0f));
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

static float RandomSize(Random random)
{
    return random.Next(256, 769) / 256f;
}

static float RandomFraction(Random random)
{
    return random.Next(32, 225) / 256f;
}

static float RandomDirection(Random random)
{
    var value = random.Next(-192, 193);
    if (value >= -4 && value <= 4) value = value < 0 ? -32 : 32;
    return value / 256f;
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

readonly record struct AabbCase(
    RayVector3 Min,
    RayVector3 Max,
    RayVector3 Origin,
    RayVector3 Direction,
    float TMax,
    bool Hit,
    float TEntry);
