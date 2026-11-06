# PeakPagefileUsage is the process lifetime peak private commit, not disk I/O.
# https://learn.microsoft.com/en-us/windows/win32/api/psapi/ns-psapi-process_memory_counters_ex
if (-not ('BanduComicMemoryCounters' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BanduComicMemoryCounters {
  [StructLayout(LayoutKind.Sequential)]
  public struct Counters {
    public uint cb, PageFaultCount;
    public UIntPtr PeakWorkingSetSize, WorkingSetSize;
    public UIntPtr QuotaPeakPagedPoolUsage, QuotaPagedPoolUsage;
    public UIntPtr QuotaPeakNonPagedPoolUsage, QuotaNonPagedPoolUsage;
    public UIntPtr PagefileUsage, PeakPagefileUsage, PrivateUsage;
  }
  [DllImport("psapi.dll", SetLastError=true)]
  private static extern bool GetProcessMemoryInfo(IntPtr process, out Counters value, uint size);
  public static Counters Read(IntPtr process) {
    Counters value;
    if (!GetProcessMemoryInfo(process, out value, (uint)Marshal.SizeOf(typeof(Counters))))
      throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    return value;
  }
}
'@
}
