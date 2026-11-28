// Runs an FPGA render in the background (RTL simulation through FPGA/testcases/run_raytrace.ps1,
// or the board through FPGA/host/fpga_render.py) and collects its output, so the Unity demo stays
// responsive. Keep this file free of UnityEngine.
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

public sealed class FpgaJob
{
    readonly Process process;
    readonly StringBuilder output = new StringBuilder();
    public DateTime Started { get; }

    FpgaJob(Process process)
    {
        this.process = process;
        Started = DateTime.Now;
    }

    public bool Finished => process.HasExited;
    public int ExitCode => process.HasExited ? process.ExitCode : -1;
    public string Output { get { lock (output) return output.ToString(); } }

    // RTL simulation of <exportDir>/scene.bin; the result is copied back as <exportDir>/fpga_rgb.hex.
    // The Verilator build is cached under FPGA/testcases/build/unity and reused while the RTL is unchanged.
    public static FpgaJob StartSimulation(string repoRoot, string exportDir)
    {
        string script = Path.Combine(repoRoot, "FPGA", "testcases", "run_raytrace.ps1");
        return Start("powershell.exe",
            $"-NoProfile -ExecutionPolicy Bypass -File \"{script}\" -ExportDir \"{exportDir}\" -ResultDir \"{exportDir}\" -ReuseBuild",
            repoRoot);
    }

    // Render on the board: needs a programmed board and Python with pyserial
    public static FpgaJob StartBoard(string repoRoot, string exportDir, string python, string port)
    {
        string script = Path.Combine(repoRoot, "FPGA", "host", "fpga_render.py");
        return Start(python, $"\"{script}\" \"{Path.Combine(exportDir, "scene.bin")}\" --port {port}", repoRoot);
    }

    static FpgaJob Start(string fileName, string arguments, string workingDirectory)
    {
        var info = new ProcessStartInfo(fileName, arguments)
        {
            WorkingDirectory = workingDirectory,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        var process = new Process { StartInfo = info, EnableRaisingEvents = true };
        var job = new FpgaJob(process);
        process.OutputDataReceived += (_, e) => { if (e.Data != null) lock (job.output) job.output.AppendLine(e.Data); };
        process.ErrorDataReceived += (_, e) => { if (e.Data != null) lock (job.output) job.output.AppendLine(e.Data); };
        process.Start();
        process.BeginOutputReadLine();
        process.BeginErrorReadLine();
        return job;
    }

    public void Cancel()
    {
        try
        {
            if (!process.HasExited) process.Kill();
        }
        catch (InvalidOperationException) { }
    }

    // Hardware render time reported by the testbench ("Render: N cycles") or fpga_render.py ("in N cycles")
    public long? RenderCycles()
    {
        Match m = Regex.Match(Output, @"(\d+) cycles");
        return m.Success ? long.Parse(m.Groups[1].Value) : (long?)null;
    }

    public string LastLines(int count)
    {
        string[] lines = Output.Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries);
        int start = Math.Max(0, lines.Length - count);
        return string.Join("\n", lines, start, lines.Length - start).Trim();
    }
}
