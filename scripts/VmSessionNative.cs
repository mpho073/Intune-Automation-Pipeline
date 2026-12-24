using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace IntunePipeline
{
    public sealed class VmSessionInfo
    {
        public int SessionId { get; set; }
        public string Station { get; set; }
        public int State { get; set; }
        public string User { get; set; }
        public string Domain { get; set; }
    }

    public sealed class VmProcessTokenInfo
    {
        public string Sid { get; set; }
        public int SessionId { get; set; }
        public bool Elevated { get; set; }
    }

    public static class VmSessionNative
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct SessionEntry
        {
            public int SessionId;
            public IntPtr Station;
            public int State;
        }

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr sessions, out int count);
        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSQuerySessionInformationW(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);
        [DllImport("wtsapi32.dll")]
        private static extern void WTSFreeMemory(IntPtr memory);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(int access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr process, int access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr token, int infoClass, out int value, int size, out int length);

        private static string Query(int id, int field)
        {
            IntPtr buffer;
            int bytes;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, id, field, out buffer, out bytes))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            try { return bytes == 0 ? "" : Marshal.PtrToStringUni(buffer); }
            finally { if (buffer != IntPtr.Zero) WTSFreeMemory(buffer); }
        }

        public static VmSessionInfo[] GetSessions()
        {
            IntPtr buffer;
            int count;
            if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out buffer, out count))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            try
            {
                var sessions = new VmSessionInfo[count];
                int size = Marshal.SizeOf(typeof(SessionEntry));
                for (int i = 0; i < count; i++)
                {
                    var entry = (SessionEntry)Marshal.PtrToStructure(IntPtr.Add(buffer, i * size), typeof(SessionEntry));
                    sessions[i] = new VmSessionInfo {
                        SessionId = entry.SessionId,
                        Station = Marshal.PtrToStringUni(entry.Station),
                        State = entry.State,
                        User = Query(entry.SessionId, 5),
                        Domain = Query(entry.SessionId, 7)
                    };
                }
                return sessions;
            }
            finally { if (buffer != IntPtr.Zero) WTSFreeMemory(buffer); }
        }

        public static VmProcessTokenInfo GetProcessToken(int processId)
        {
            IntPtr process = OpenProcess(0x1000, false, processId);
            if (process == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
            try
            {
                IntPtr token;
                if (!OpenProcessToken(process, 0x0008, out token)) throw new Win32Exception(Marshal.GetLastWin32Error());
                try
                {
                    int elevation, session, length;
                    if (!GetTokenInformation(token, 20, out elevation, 4, out length)) throw new Win32Exception(Marshal.GetLastWin32Error());
                    if (!GetTokenInformation(token, 12, out session, 4, out length)) throw new Win32Exception(Marshal.GetLastWin32Error());
                    using (var identity = new WindowsIdentity(token))
                        return new VmProcessTokenInfo { Sid = identity.User.Value, SessionId = session, Elevated = elevation != 0 };
                }
                finally { CloseHandle(token); }
            }
            finally { CloseHandle(process); }
        }
    }
}
