// Minimal Windows serial port (kernel32), so the demo can talk to the board without Python or
// System.IO.Ports (which Unity's .NET Standard profile does not ship). 8N1, no flow control.
// Windows only; keep this file free of UnityEngine.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public sealed class WinSerialPort : IBoardLink
{
    const uint GenericRead = 0x80000000, GenericWrite = 0x40000000, OpenExisting = 3;
    const uint PurgeTxClear = 0x0004, PurgeRxClear = 0x0008;
    static readonly IntPtr InvalidHandle = new IntPtr(-1);

    [StructLayout(LayoutKind.Sequential)]
    struct Dcb
    {
        public uint DCBlength, BaudRate, Flags;
        public ushort wReserved, XonLim, XoffLim;
        public byte ByteSize, Parity, StopBits;
        public sbyte XonChar, XoffChar, ErrorChar, EofChar, EvtChar;
        public ushort wReserved1;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct CommTimeouts
    {
        public uint ReadIntervalTimeout, ReadTotalTimeoutMultiplier, ReadTotalTimeoutConstant,
                    WriteTotalTimeoutMultiplier, WriteTotalTimeoutConstant;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security, uint creation,
                                     uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetCommState(IntPtr handle, ref Dcb dcb);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetCommState(IntPtr handle, ref Dcb dcb);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetCommTimeouts(IntPtr handle, ref CommTimeouts t);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetupComm(IntPtr handle, uint inQueue, uint outQueue);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool PurgeComm(IntPtr handle, uint flags);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr handle, byte[] buffer, uint count, out uint read, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(IntPtr handle, byte[] buffer, uint count, out uint written, IntPtr overlapped);

    IntPtr handle = InvalidHandle;
    int readTimeoutMs = -1;
    public string Name { get; }
    public string Kind => "COM port (16 ms USB latency; install the FTDI driver for D2XX)";

    public WinSerialPort(string name, int baud)
    {
        Name = name;
        handle = CreateFileW(@"\\.\" + name, GenericRead | GenericWrite, 0, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero);
        if (handle == InvalidHandle) throw Error($"Could not open {name}");
        try
        {
            SetupComm(handle, 1 << 16, 1 << 16);
            var dcb = new Dcb { DCBlength = (uint)Marshal.SizeOf(typeof(Dcb)) };
            if (!GetCommState(handle, ref dcb)) throw Error("GetCommState");
            dcb.BaudRate = (uint)baud;
            dcb.Flags = 0x0001 | 0x0010 | 0x1000;   // fBinary, DTR on, RTS on; no flow control or parity
            dcb.ByteSize = 8;
            dcb.Parity = 0;
            dcb.StopBits = 0;                       // one stop bit
            if (!SetCommState(handle, ref dcb)) throw Error($"Could not configure {name}");
            SetReadTimeout(1000);
            Purge();
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    void SetReadTimeout(int ms)
    {
        if (ms == readTimeoutMs) return;
        var t = new CommTimeouts { ReadTotalTimeoutConstant = (uint)ms, WriteTotalTimeoutConstant = 5000 };
        if (!SetCommTimeouts(handle, ref t)) throw Error("SetCommTimeouts");
        readTimeoutMs = ms;
    }

    public void Purge() => PurgeComm(handle, PurgeRxClear | PurgeTxClear);

    public void Write(byte[] data)
    {
        int done = 0;
        while (done < data.Length)
        {
            byte[] chunk = done == 0 ? data : Slice(data, done);
            if (!WriteFile(handle, chunk, (uint)chunk.Length, out uint written, IntPtr.Zero))
                throw Error($"Write to {Name} failed");
            if (written == 0) throw new TimeoutException($"Write to {Name} timed out");
            done += (int)written;
        }
    }

    // Reads exactly count bytes, or throws TimeoutException after timeoutMs
    public byte[] Read(int count, int timeoutMs)
    {
        var result = new byte[count];
        int got = 0;
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        var buffer = new byte[count];
        while (got < count)
        {
            int left = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
            if (left <= 0) throw new TimeoutException($"{Name}: got {got} of {count} bytes");
            SetReadTimeout(Math.Min(left, 1000));
            if (!ReadFile(handle, buffer, (uint)(count - got), out uint read, IntPtr.Zero))
                throw Error($"Read from {Name} failed");
            Buffer.BlockCopy(buffer, 0, result, got, (int)read);
            got += (int)read;
        }
        return result;
    }

    static byte[] Slice(byte[] data, int start)
    {
        var s = new byte[data.Length - start];
        Buffer.BlockCopy(data, start, s, 0, s.Length);
        return s;
    }

    static Exception Error(string what) => new Win32Exception(Marshal.GetLastWin32Error(), what);

    public void Dispose()
    {
        if (handle != InvalidHandle) CloseHandle(handle);
        handle = InvalidHandle;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegOpenKeyExW(UIntPtr key, string subKey, uint options, uint access, out UIntPtr result);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegEnumValueW(UIntPtr key, uint index, char[] name, ref uint nameLength, IntPtr reserved,
                                    out uint type, byte[] data, ref uint dataLength);
    [DllImport("advapi32.dll")] static extern int RegCloseKey(UIntPtr key);
    static readonly UIntPtr HkeyLocalMachine = new UIntPtr(0x80000002u);
    const uint KeyRead = 0x20019;

    // Serial ports present now, e.g. ("COM8", @"\Device\VCP1"), from HKLM\HARDWARE\DEVICEMAP\SERIALCOMM
    // (only devices that are plugged in). USB-serial adapters come first (the board's FTDI chip shows
    // up as \Device\VCPn); Bluetooth links are listed last.
    public static List<KeyValuePair<string, string>> ListPorts()
    {
        var ports = new List<KeyValuePair<string, string>>();
        try
        {
            if (RegOpenKeyExW(HkeyLocalMachine, @"HARDWARE\DEVICEMAP\SERIALCOMM", 0, KeyRead, out UIntPtr key) != 0)
                return ports;   // no serial ports at all: the key only exists while one is present
            try
            {
                var name = new char[512];
                var data = new byte[512];
                for (uint i = 0; ; i++)
                {
                    uint nameLength = (uint)name.Length, dataLength = (uint)data.Length;
                    if (RegEnumValueW(key, i, name, ref nameLength, IntPtr.Zero, out _, data, ref dataLength) != 0) break;
                    string device = new string(name, 0, (int)nameLength);
                    string com = Encoding.Unicode.GetString(data, 0, (int)dataLength).TrimEnd('\0');
                    if (com.StartsWith("COM", StringComparison.OrdinalIgnoreCase) && int.TryParse(com.Substring(3), out _))
                        ports.Add(new KeyValuePair<string, string>(com, device));
                }
            }
            finally
            {
                RegCloseKey(key);
            }
        }
        catch (Exception) { }   // not on Windows: no ports
        ports.Sort((a, b) =>
        {
            int ra = IsBluetooth(a.Value) ? 1 : 0, rb = IsBluetooth(b.Value) ? 1 : 0;
            if (ra != rb) return ra - rb;
            return int.Parse(a.Key.Substring(3)).CompareTo(int.Parse(b.Key.Substring(3)));
        });
        return ports;
    }

    public static bool IsBluetooth(string device) => device.IndexOf("Bth", StringComparison.OrdinalIgnoreCase) >= 0;
    public static bool IsUsbSerial(string device) =>
        device.IndexOf("VCP", StringComparison.OrdinalIgnoreCase) >= 0 ||
        device.IndexOf("USBSER", StringComparison.OrdinalIgnoreCase) >= 0 ||
        device.IndexOf("Silabser", StringComparison.OrdinalIgnoreCase) >= 0;
}
