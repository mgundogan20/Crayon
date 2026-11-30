// Talks to the accelerator on a programmed board over the USB-UART, on a background thread, so the
// demo stays responsive. Same protocol as FPGA/host/fpga_render.py (see FpgaProtocol / uart_parser.v):
// load the scene, wait for the light list, send a render command, poll the status until the frame is
// valid, then read the averaged frame back with READ_FRAME.
//
// The scene is uploaded only when it changes (or the board was reset), so moving the camera costs
// one render command plus the frame readback. Requests are "latest wins": if several arrive while
// the board is busy, only the newest is rendered.
// Keep this file free of UnityEngine.
using System;
using System.Diagnostics;
using System.Threading;

public sealed class FpgaBoardClient : IDisposable
{
    volatile int baud = FpgaProtocol.Builds[0].baud;
    double clockHz = FpgaProtocol.Builds[0].clockHz;

    public sealed class Request
    {
        public int tag;              // caller's id for the view this frame belongs to
        public long sceneVersion;    // changes whenever load changes
        public byte[] load;          // FpgaProtocol.EncodeLoad
        public byte[] render;        // FpgaProtocol.EncodeRender
        public int width, height, samples;
    }

    public sealed class Result
    {
        public int tag;
        public byte[] rgb;           // width * height * {R, G, B}, pixel index y * width + x; null on error
        public int width, height, samples;
        public long cycles;          // accelerator clock cycles of the render (all samples)
        public double roundTripMs;   // render command to last frame byte, including USB transfers
        public double uploadMs;      // scene upload and light-list build, 0 when the scene was already loaded
        public bool stackOverflow;
        public string error;
    }

    public enum Phase { Idle, Searching, Uploading, Rendering, Reading }

    readonly object gate = new object();
    readonly AutoResetEvent wake = new AutoResetEvent(false);
    readonly Thread thread;
    volatile bool quit;

    Request pending;
    Result finished;
    bool connectRequested = true;
    string wantedPort;               // null: auto-detect

    WinSerialPort port;
    long loadedSceneVersion = -1;

    volatile int phase;
    volatile string portName;
    volatile string message = "Looking for the board...";

    public Phase CurrentPhase => (Phase)phase;
    public string PortName => portName;              // null while not connected
    public bool Connected => portName != null;
    public int Baud => baud;                          // of the connected board
    public double ClockHz => Volatile.Read(ref clockHz); // core clock of the build on the connected board
    public string Message => message;                 // human-readable connection state
    public bool Busy { get { lock (gate) return pending != null || phase != (int)Phase.Idle; } }

    public FpgaBoardClient(string port = null)
    {
        wantedPort = string.IsNullOrEmpty(port) ? null : port;
        thread = new Thread(Run) { IsBackground = true, Name = "FPGA board" };
        thread.Start();
    }

    // Reconnect, to a given port or (null) the first one where a board answers
    public void Connect(string port)
    {
        lock (gate)
        {
            wantedPort = string.IsNullOrEmpty(port) ? null : port;
            connectRequested = true;
        }
        wake.Set();
    }

    public void Submit(Request request)
    {
        lock (gate) pending = request;
        wake.Set();
    }

    public bool TryTakeResult(out Result result)
    {
        lock (gate)
        {
            result = finished;
            finished = null;
        }
        return result != null;
    }

    public void Dispose()
    {
        quit = true;
        wake.Set();
        thread.Join(3000);
        ClosePort();
    }

    void Run()
    {
        while (!quit)
        {
            wake.WaitOne(1000);
            if (quit) break;

            bool reconnect;
            string wanted;
            lock (gate)
            {
                reconnect = connectRequested;
                connectRequested = false;
                wanted = wantedPort;
            }
            if (reconnect)
            {
                ClosePort();
                TryConnect(wanted);
            }

            Request request;
            lock (gate)
            {
                request = pending;
                pending = null;
            }
            if (request == null) continue;

            if (port == null) TryConnect(wanted);
            Result result;
            if (port == null)
            {
                result = new Result { tag = request.tag, error = message };
            }
            else
            {
                try
                {
                    result = Render(request);
                }
                catch (Exception ex)
                {
                    ClosePort();
                    message = $"Lost the board: {ex.Message}. Check the USB cable, then press Reconnect.";
                    result = new Result { tag = request.tag, error = message };
                }
            }
            phase = (int)Phase.Idle;
            lock (gate) finished = result;
        }
        phase = (int)Phase.Idle;
    }

    void TryConnect(string wanted)
    {
        phase = (int)Phase.Searching;
        try
        {
            if (wanted != null)
            {
                if (!Probe(wanted, out string why))
                    message = $"No answer on {wanted}: {why}";
                return;
            }
            message = "Looking for the board...";
            var ports = WinSerialPort.ListPorts();
            foreach (var p in ports)
            {
                if (quit) return;
                // Bluetooth links can take seconds to time out and are never the board
                if (WinSerialPort.IsBluetooth(p.Value)) continue;
                if (Probe(p.Key, out _)) return;
            }
            message = ports.Count == 0
                ? "No serial ports. Plug in the board's USB cable (PROG/UART port) and switch it on."
                : "No board answered. Is it on and programmed? Try pressing BTNC (reset), then Reconnect.";
        }
        finally
        {
            phase = (int)Phase.Idle;
        }
    }

    // Opens a port and asks for the status at each build's baud, fastest first; keeps the port if
    // the board answers. Fastest first is deliberate: a fast probe reaches a slower UART as at most
    // a byte or two of noise, which cannot form a command, while the reverse can.
    bool Probe(string name, out string why)
    {
        why = null;
        foreach (var build in FpgaProtocol.Builds)
        {
            WinSerialPort candidate = null;
            try
            {
                candidate = new WinSerialPort(name, build.baud);
                candidate.Write(new[] { FpgaProtocol.Sync, FpgaProtocol.CmdStatus });
                candidate.Read(5, 400);
                port = candidate;
                portName = name;
                baud = build.baud;
                Volatile.Write(ref clockHz, build.clockHz);
                loadedSceneVersion = -1;   // unknown scene on the board: upload before the first render
                message = $"Connected on {name}";
                return true;
            }
            catch (Exception ex)
            {
                candidate?.Dispose();
                if (!(ex is TimeoutException))
                {
                    why = ex.Message;      // the port itself failed: no point trying other bauds
                    return false;
                }
                why = "the port opened but nothing answered";
            }
        }
        return false;
    }

    void ClosePort()
    {
        port?.Dispose();
        port = null;
        portName = null;
    }

    byte ReadStatus(out long cycles)
    {
        port.Write(new[] { FpgaProtocol.Sync, FpgaProtocol.CmdStatus });
        byte[] r = port.Read(5, 1000);
        cycles = BitConverter.ToUInt32(r, 1);
        return r[0];
    }

    byte WaitFor(byte mask, int timeoutMs, string what, out long cycles)
    {
        var sw = Stopwatch.StartNew();
        while (true)
        {
            byte st = ReadStatus(out cycles);
            if ((st & FpgaProtocol.StatusBadRender) != 0)
                throw new InvalidOperationException("the board rejected the render (settings outside its limits?)");
            if ((st & mask) != 0) return st;
            if (sw.ElapsedMilliseconds > timeoutMs) throw new TimeoutException($"timed out waiting for {what}");
        }
    }

    Result Render(Request request)
    {
        var result = new Result { tag = request.tag, width = request.width, height = request.height, samples = request.samples };
        port.Purge();

        byte status = ReadStatus(out _);
        if (loadedSceneVersion != request.sceneVersion || (status & FpgaProtocol.StatusSceneReady) == 0)
        {
            phase = (int)Phase.Uploading;
            var upload = Stopwatch.StartNew();
            port.Write(request.load);
            WaitFor(FpgaProtocol.StatusSceneReady, 30000, "the scene upload", out _);
            loadedSceneVersion = request.sceneVersion;
            result.uploadMs = upload.Elapsed.TotalMilliseconds;
        }

        phase = (int)Phase.Rendering;
        var roundTrip = Stopwatch.StartNew();
        port.Write(request.render);
        byte st = WaitFor(FpgaProtocol.StatusFrameValid, 60000, "the render", out long cycles);
        result.cycles = cycles;
        result.stackOverflow = (st & FpgaProtocol.StatusStackOverflow) != 0;

        phase = (int)Phase.Reading;
        int bytes = request.width * request.height * 3;
        port.Write(new[] { FpgaProtocol.Sync, FpgaProtocol.CmdReadFrame });
        result.rgb = port.Read(bytes, 2000 + bytes * 10 / (Baud / 1000));
        result.roundTripMs = roundTrip.Elapsed.TotalMilliseconds;
        message = $"Connected on {portName}";
        return result;
    }
}
