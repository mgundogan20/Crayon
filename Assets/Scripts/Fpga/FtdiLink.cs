// Byte link to the board, and the fast way to get one: FTDI's D2XX library (ftd2xx.dll, installed with
// the FTDI driver) with the USB latency timer at 1 ms. Through a COM port the FTDI chip holds every
// short reply (a 5-byte status, the tail of a frame) for its default 16 ms latency timer, which
// roughly doubled the demo's frame time and made it uneven; D2XX can lower it without admin rights.
// FpgaBoardClient falls back to WinSerialPort when the library or an FTDI device is missing.
// Windows only; keep this file free of UnityEngine.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public interface IBoardLink : IDisposable
{
    string Name { get; }        // COM port name, for display and for choosing a port
    string Kind { get; }        // how the link talks to the board, for display
    void Purge();
    void Write(byte[] data);
    byte[] Read(int count, int timeoutMs);   // exactly count bytes, or TimeoutException
}

public sealed class FtdiLink : IBoardLink
{
    const string Dll = "ftd2xx.dll";
    const uint OpenBySerialNumber = 1;
    const uint FlagOpened = 1;
    const uint PurgeRx = 1, PurgeTx = 2;
    const byte LatencyMs = 1;

    [DllImport(Dll)] static extern int FT_CreateDeviceInfoList(out uint count);
    [DllImport(Dll)]
    static extern int FT_GetDeviceInfoDetail(uint index, out uint flags, out uint type, out uint id, out uint location,
                                             byte[] serial, byte[] description, out IntPtr handle);
    [DllImport(Dll, CharSet = CharSet.Ansi)] static extern int FT_OpenEx(string serial, uint flags, out IntPtr handle);
    [DllImport(Dll)] static extern int FT_Close(IntPtr handle);
    [DllImport(Dll)] static extern int FT_SetBaudRate(IntPtr handle, uint baud);
    [DllImport(Dll)] static extern int FT_SetDataCharacteristics(IntPtr handle, byte bits, byte stopBits, byte parity);
    [DllImport(Dll)] static extern int FT_SetFlowControl(IntPtr handle, ushort flow, byte xon, byte xoff);
    [DllImport(Dll)] static extern int FT_SetLatencyTimer(IntPtr handle, byte ms);
    [DllImport(Dll)] static extern int FT_SetUSBParameters(IntPtr handle, uint inSize, uint outSize);
    [DllImport(Dll)] static extern int FT_SetTimeouts(IntPtr handle, uint readMs, uint writeMs);
    [DllImport(Dll)] static extern int FT_Purge(IntPtr handle, uint mask);
    [DllImport(Dll)] static extern int FT_Read(IntPtr handle, byte[] buffer, uint count, out uint read);
    [DllImport(Dll)] static extern int FT_Write(IntPtr handle, byte[] buffer, uint count, out uint written);
    [DllImport(Dll)] static extern int FT_GetComPortNumber(IntPtr handle, out int port);

    IntPtr handle;
    int readTimeoutMs = -1;
    public string Name { get; }
    public string Kind => "FTDI D2XX, 1 ms USB latency";
    public string Serial { get; }

    public FtdiLink(string serial, int baud)
    {
        Serial = serial;
        Check(FT_OpenEx(serial, OpenBySerialNumber, out handle), $"open FTDI device {serial}");
        try
        {
            Check(FT_SetBaudRate(handle, (uint)baud), "set the baud rate");
            Check(FT_SetDataCharacteristics(handle, 8, 0, 0), "set 8N1");
            Check(FT_SetFlowControl(handle, 0, 0, 0), "turn off flow control");
            Check(FT_SetLatencyTimer(handle, LatencyMs), "set the latency timer");
            FT_SetUSBParameters(handle, 65536, 65536);
            SetReadTimeout(1000);
            Purge();
            Name = FT_GetComPortNumber(handle, out int com) == 0 && com > 0 ? "COM" + com : serial;
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    // Serial numbers of the FTDI devices nobody else has open. A Digilent board exposes JTAG as
    // channel A and the UART as channel B, so B channels come first.
    public static List<string> ListDevices()
    {
        var found = new List<KeyValuePair<string, string>>();
        try
        {
            if (FT_CreateDeviceInfoList(out uint count) != 0) return new List<string>();
            for (uint i = 0; i < count; i++)
            {
                var serial = new byte[64];
                var description = new byte[128];
                if (FT_GetDeviceInfoDetail(i, out uint flags, out _, out _, out _, serial, description, out _) != 0) continue;
                if ((flags & FlagOpened) != 0) continue;
                found.Add(new KeyValuePair<string, string>(CString(serial), CString(description)));
            }
        }
        catch (DllNotFoundException) { }        // no FTDI D2XX library: use COM ports
        catch (EntryPointNotFoundException) { }
        catch (BadImageFormatException) { }     // library for another CPU architecture
        found.Sort((a, b) => ChannelRank(a).CompareTo(ChannelRank(b)));
        var serials = new List<string>();
        foreach (var f in found)
            if (f.Key.Length > 0) serials.Add(f.Key);
        return serials;
    }

    static int ChannelRank(KeyValuePair<string, string> d) =>
        d.Value.EndsWith(" B", StringComparison.Ordinal) || d.Key.EndsWith("B", StringComparison.Ordinal) ? 0 : 1;

    static string CString(byte[] b)
    {
        int n = Array.IndexOf(b, (byte)0);
        return Encoding.ASCII.GetString(b, 0, n < 0 ? b.Length : n);
    }

    static void Check(int status, string what)
    {
        if (status != 0) throw new InvalidOperationException($"FTDI: could not {what} (FT_STATUS {status})");
    }

    void SetReadTimeout(int ms)
    {
        if (ms == readTimeoutMs) return;
        Check(FT_SetTimeouts(handle, (uint)ms, 5000), "set timeouts");
        readTimeoutMs = ms;
    }

    public void Purge() => FT_Purge(handle, PurgeRx | PurgeTx);

    public void Write(byte[] data)
    {
        int done = 0;
        var chunk = data;
        while (done < data.Length)
        {
            if (done > 0)
            {
                chunk = new byte[data.Length - done];
                Buffer.BlockCopy(data, done, chunk, 0, chunk.Length);
            }
            Check(FT_Write(handle, chunk, (uint)chunk.Length, out uint written), "write");
            if (written == 0) throw new TimeoutException($"{Name}: write timed out");
            done += (int)written;
        }
    }

    public byte[] Read(int count, int timeoutMs)
    {
        var result = new byte[count];
        var buffer = new byte[count];
        int got = 0;
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (got < count)
        {
            int left = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
            if (left <= 0) throw new TimeoutException($"{Name}: got {got} of {count} bytes");
            SetReadTimeout(Math.Min(left, 1000));
            Check(FT_Read(handle, buffer, (uint)(count - got), out uint read), "read");
            Buffer.BlockCopy(buffer, 0, result, got, (int)read);
            got += (int)read;
        }
        return result;
    }

    public void Dispose()
    {
        if (handle != IntPtr.Zero) FT_Close(handle);
        handle = IntPtr.Zero;
    }
}
