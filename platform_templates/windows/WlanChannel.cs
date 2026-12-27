using System;
using System.Runtime.InteropServices;

/// <summary>
/// Reads the active WLAN channel without parsing localized netsh output.
/// Only the channel number is returned; no SSID, BSSID or network name is exposed.
/// </summary>
public static class QuietVpnWlanApi
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct InterfaceInfo
    {
        public Guid InterfaceGuid;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string Description;
        public int State;
    }

    [DllImport("wlanapi.dll")]
    private static extern uint WlanOpenHandle(uint version, IntPtr reserved,
        out uint negotiated, out IntPtr handle);

    [DllImport("wlanapi.dll")]
    private static extern uint WlanEnumInterfaces(IntPtr handle, IntPtr reserved,
        out IntPtr list);

    [DllImport("wlanapi.dll")]
    private static extern uint WlanQueryInterface(IntPtr handle, ref Guid guid,
        int opcode, IntPtr reserved, out uint size, out IntPtr data,
        IntPtr valueType);

    [DllImport("wlanapi.dll")]
    private static extern void WlanFreeMemory(IntPtr memory);

    [DllImport("wlanapi.dll")]
    private static extern uint WlanCloseHandle(IntPtr handle, IntPtr reserved);

    public static uint? GetChannel(Guid target)
    {
        IntPtr handle = IntPtr.Zero;
        IntPtr list = IntPtr.Zero;
        IntPtr data = IntPtr.Zero;
        uint negotiated = 0;

        try
        {
            if (WlanOpenHandle(2, IntPtr.Zero, out negotiated, out handle) != 0)
                return null;

            if (WlanEnumInterfaces(handle, IntPtr.Zero, out list) != 0 ||
                list == IntPtr.Zero)
                return null;

            int count = Marshal.ReadInt32(list);
            int stride = Marshal.SizeOf(typeof(InterfaceInfo));

            for (int i = 0; i < count; i++)
            {
                IntPtr item = IntPtr.Add(list, 8 + i * stride);
                InterfaceInfo info = (InterfaceInfo)Marshal.PtrToStructure(
                    item, typeof(InterfaceInfo));

                if (info.InterfaceGuid != target)
                    continue;

                uint size;
                // wlan_intf_opcode_channel_number = 8; output is a ULONG.
                if (WlanQueryInterface(handle, ref target, 8, IntPtr.Zero,
                    out size, out data, IntPtr.Zero) != 0 || data == IntPtr.Zero)
                    return null;

                return unchecked((uint)Marshal.ReadInt32(data));
            }
        }
        catch
        {
            return null;
        }
        finally
        {
            if (data != IntPtr.Zero) WlanFreeMemory(data);
            if (list != IntPtr.Zero) WlanFreeMemory(list);
            if (handle != IntPtr.Zero) WlanCloseHandle(handle, IntPtr.Zero);
        }

        return null;
    }
}
