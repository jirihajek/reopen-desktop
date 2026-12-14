// Win32 + virtual-desktop helpers for reopen-desktop.ps1 (Windows 10 2004-22H2, Windows 11 24H2 and later).
// Reading a window's desktop uses the documented IVirtualDesktopManager.
// Listing desktops and moving other processes' windows uses the undocumented
// IVirtualDesktopManagerInternal, whose GUID and methods differ between Windows 10 and 11.
// On other builds everything but the desktops works: windows report desktop -1 and stay where they open.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace ReopenDesktop
{
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("6D5140C1-7436-11CE-8034-00AA006009FA")]
    interface IServiceProvider10
    {
        [return: MarshalAs(UnmanagedType.IUnknown)]
        object QueryService(ref Guid service, ref Guid riid);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("92CA9DCD-5622-4BBA-A805-5E9F541BD8C9")]
    interface IObjectArray
    {
        void GetCount(out int count);
        void GetAt(int index, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object obj);
    }

    // Only passed around as a pointer, never called: no methods needed.
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIInspectable), Guid("372E1D3B-38D3-42E4-A15B-8AB2B178F513")]
    interface IApplicationView { }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("1841C6D7-4F9D-42C0-AF41-8747538F10E5")]
    interface IApplicationViewCollection
    {
        int GetViews(out IObjectArray array);
        int GetViewsByZOrder(out IObjectArray array);
        int GetViewsByAppUserModelId(string id, out IObjectArray array);
        int GetViewForHwnd(IntPtr hwnd, out IApplicationView view);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("FF72FFDD-BE7E-43FC-9C03-AD81681E88E4")]
    interface IVirtualDesktop
    {
        bool IsViewVisible(IApplicationView view);
        Guid GetId();
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("F31574D6-B682-4CDC-BD56-1827860ABEC6")]
    interface IVirtualDesktopManagerInternal
    {
        int GetCount();
        void MoveViewToDesktop(IApplicationView view, IVirtualDesktop desktop);
        bool CanViewMoveDesktops(IApplicationView view);
        IVirtualDesktop GetCurrentDesktop();
        void GetDesktops(out IObjectArray desktops);
        [PreserveSig] int GetAdjacentDesktop(IVirtualDesktop from, int direction, out IVirtualDesktop desktop);
        void SwitchDesktop(IVirtualDesktop desktop);
        IVirtualDesktop CreateDesktop();
    }

    // The same two for Windows 11 24H2 and later (build 26100+). Only the methods up to the last one used are listed.
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("3F07F4BE-B107-441A-AF0F-39D82529072C")]
    interface IVirtualDesktop11
    {
        bool IsViewVisible(IApplicationView view);
        Guid GetId();
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("53F5CA0B-158F-4124-900C-057158060B27")]
    interface IVirtualDesktopManagerInternal11
    {
        int GetCount();
        void MoveViewToDesktop(IApplicationView view, IVirtualDesktop11 desktop);
        bool CanViewMoveDesktops(IApplicationView view);
        IVirtualDesktop11 GetCurrentDesktop();
        void GetDesktops(out IObjectArray desktops);
        [PreserveSig] int GetAdjacentDesktop(IVirtualDesktop11 from, int direction, out IVirtualDesktop11 desktop);
        void SwitchDesktop(IVirtualDesktop11 desktop);
        void SwitchDesktopAndMoveForegroundView(IVirtualDesktop11 desktop);
        IVirtualDesktop11 CreateDesktop();
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("A5CD92FF-29BE-454C-8D04-D82879FB3F1B")]
    interface IVirtualDesktopManager
    {
        bool IsWindowOnCurrentVirtualDesktop(IntPtr topLevelWindow);
        Guid GetWindowDesktopId(IntPtr topLevelWindow);
        void MoveWindowToDesktop(IntPtr topLevelWindow, ref Guid desktopId);
    }

    public class WinInfo
    {
        public long Hwnd; public int Pid; public string Title; public string Class;
        public int Left, Top, Right, Bottom; public int ShowCmd; public int Desktop;
        public bool RestoreMax;   // minimized, and opens maximized
    }

    // A hidden top-level window that calls Save when Windows asks to end the session
    // (restart, shutdown, sign-out, Windows Update restart), while all other apps are still open.
    // COM calls are not allowed on this thread while handling WM_QUERYENDSESSION, so Save must do its
    // work on another thread. It must not start a process: during a real shutdown that fails.
    public class ShutdownWatcher : System.Windows.Forms.NativeWindow
    {
        [DllImport("kernel32.dll")] static extern bool SetProcessShutdownParameters(uint level, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool ShutdownBlockReasonCreate(IntPtr h, string reason);
        [DllImport("user32.dll")] static extern bool ShutdownBlockReasonDestroy(IntPtr h);

        bool _done;
        public Action Save = delegate { };
        public Action<string> Log = delegate { };

        public ShutdownWatcher()
        {
            SetProcessShutdownParameters(0x3FF, 0);   // be asked as early as possible
            var cp = new System.Windows.Forms.CreateParams();
            cp.Caption = "ReopenDesktop shutdown watcher";
            CreateHandle(cp);                         // top-level but never shown
        }

        protected override void WndProc(ref System.Windows.Forms.Message m)
        {
            if (m.Msg == 0x11 /*WM_QUERYENDSESSION*/ && !_done)
            {
                _done = true;
                ShutdownBlockReasonCreate(Handle, "Saving open windows and Claude sessions");
                Log("watch: Windows is ending the session, saving");
                try { Save(); }
                catch (Exception e) { Log("watch: save failed: " + e.Message); }
                ShutdownBlockReasonDestroy(Handle);
                m.Result = new IntPtr(1);             // never block the shutdown
                return;
            }
            if (m.Msg == 0x16 /*WM_ENDSESSION*/ && m.WParam == IntPtr.Zero) _done = false;   // shutdown was cancelled
            base.WndProc(ref m);
        }
    }

    public static class VD
    {
        static readonly Guid CLSID_ImmersiveShell = new Guid("C2F03A33-21F5-47FA-B4BB-156362A2F239");
        static readonly Guid CLSID_VDMInternal = new Guid("C5E0CDCA-7B6E-41B2-9FC4-D93975CC467B");
        static readonly Guid CLSID_VDM = new Guid("AA509086-5CA9-4C25-8F95-589D3C07B48A");

        // Decided by build, not by trying: a call can also fail just because Explorer isn't ready yet.
        // Windows 11 updates can change the GUIDs, so there they must also be registered. If they ever change,
        // only the desktops stop working, not the whole save.
        static readonly int Build = Environment.OSVersion.Version.Build;
        static readonly bool Win11 = Build >= 26100;
        public static readonly bool DesktopsSupported = Win11
            ? IsRegistered(typeof(IVirtualDesktopManagerInternal11)) && IsRegistered(typeof(IVirtualDesktop11))
            : Build >= 19041 && Build <= 19045;

        static bool IsRegistered(Type t)
        {
            using (var k = Microsoft.Win32.Registry.ClassesRoot.OpenSubKey("Interface\\" + t.GUID.ToString("B"))) return k != null;
        }

        static IVirtualDesktopManagerInternal _internal;       // Windows 10
        static IVirtualDesktopManagerInternal11 _internal11;   // Windows 11
        static IApplicationViewCollection _views;
        static IVirtualDesktopManager _public;

        // Explorer hosts the virtual desktops. When it restarts (Windows can do that right after sign-in) every
        // cached COM object is dead, so connect again and repeat the call, waiting up to waitSec for Explorer.
        static T WithExplorer<T>(int waitSec, Func<T> call)
        {
            var until = DateTime.UtcNow.AddSeconds(waitSec);
            for (int attempt = 0; ; attempt++)
            {
                try { return call(); }
                catch (Exception e)
                {
                    if (!IsExplorerGone(e) || (attempt > 0 && DateTime.UtcNow >= until)) throw;
                    Reset();
                    if (attempt > 0) System.Threading.Thread.Sleep(500);
                }
            }
        }

        static bool IsExplorerGone(Exception e)
        {
            switch ((uint)Marshal.GetHRForException(e))
            {
                case 0x800706BA:    // RPC server unavailable
                case 0x800706BE:    // RPC call failed
                case 0x80010007:    // RPC_E_SERVER_DIED
                case 0x80010012:    // RPC_E_SERVER_DIED_DNE
                case 0x80010108:    // RPC_E_DISCONNECTED
                case 0x800401FD:    // CO_E_OBJNOTCONNECTED
                case 0x80040154:    // class not registered: Explorer is still starting
                case 0x80080005:    // server execution failed: the same
                    return true;
            }
            return false;
        }

        // Drop cached COM objects; they stop working when Explorer restarts.
        public static void Reset() { _internal = null; _internal11 = null; _views = null; _public = null; }

        static void Init()
        {
            if (_public != null) return;       // set last, so a failed Init is tried again
            var shell = (IServiceProvider10)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_ImmersiveShell));
            Guid s = CLSID_VDMInternal;
            Guid i = Win11 ? typeof(IVirtualDesktopManagerInternal11).GUID : typeof(IVirtualDesktopManagerInternal).GUID;
            object m = shell.QueryService(ref s, ref i);
            if (Win11) _internal11 = (IVirtualDesktopManagerInternal11)m; else _internal = (IVirtualDesktopManagerInternal)m;
            Guid v = typeof(IApplicationViewCollection).GUID;
            _views = (IApplicationViewCollection)shell.QueryService(ref v, ref v);
            _public = (IVirtualDesktopManager)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_VDM));
        }

        // Each is an IVirtualDesktop on Windows 10, an IVirtualDesktop11 on Windows 11.
        static List<object> Desktops()
        {
            Init();
            IObjectArray arr;
            if (Win11) _internal11.GetDesktops(out arr); else _internal.GetDesktops(out arr);
            int n; arr.GetCount(out n);
            var list = new List<object>();
            Guid iid = Win11 ? typeof(IVirtualDesktop11).GUID : typeof(IVirtualDesktop).GUID;
            for (int k = 0; k < n; k++) { object o; arr.GetAt(k, ref iid, out o); list.Add(o); }
            return list;
        }

        static Guid IdOf(object desktop)
        {
            return Win11 ? ((IVirtualDesktop11)desktop).GetId() : ((IVirtualDesktop)desktop).GetId();
        }

        public static int DesktopCount() { return DesktopsSupported ? WithExplorer(10, () => Desktops().Count) : 1; }

        public static int CurrentDesktop()
        {
            if (!DesktopsSupported) return -1;
            Init();
            Guid cur = Win11 ? _internal11.GetCurrentDesktop().GetId() : _internal.GetCurrentDesktop().GetId();
            var d = Desktops();
            for (int k = 0; k < d.Count; k++) if (IdOf(d[k]) == cur) return k;
            return -1;
        }

        public static void EnsureDesktops(int count)
        {
            if (!DesktopsSupported) return;
            WithExplorer(60, () =>
            {
                while (Desktops().Count < count) { if (Win11) _internal11.CreateDesktop(); else _internal.CreateDesktop(); }
                return true;
            });
        }

        // 0-based desktop index of a window, or -1 if unknown (e.g. pinned or not a desktop window).
        public static int DesktopOf(IntPtr hwnd)
        {
            if (!DesktopsSupported) return -1;
            try { return WithExplorer(0, () => FindDesktopOf(hwnd)); }
            catch (Exception e) { if (IsExplorerGone(e)) return -1; throw; }   // listing windows works without Explorer
        }

        static int FindDesktopOf(IntPtr hwnd)
        {
            Init();
            Guid id;
            try { id = _public.GetWindowDesktopId(hwnd); }
            catch (Exception e) { if (IsExplorerGone(e)) throw; return -1; }
            var d = Desktops();
            for (int k = 0; k < d.Count; k++) if (IdOf(d[k]) == id) return k;
            return -1;
        }

        public static bool MoveToDesktop(IntPtr hwnd, int index)
        {
            if (!DesktopsSupported) return false;
            return WithExplorer(30, () => TryMoveToDesktop(hwnd, index));
        }

        static bool TryMoveToDesktop(IntPtr hwnd, int index)
        {
            Init();
            var d = Desktops();
            if (index < 0 || index >= d.Count) return false;
            IApplicationView view;
            if (_views.GetViewForHwnd(hwnd, out view) != 0 || view == null) return false;
            if (Win11) _internal11.MoveViewToDesktop(view, (IVirtualDesktop11)d[index]);
            else _internal.MoveViewToDesktop(view, (IVirtualDesktop)d[index]);
            return true;
        }

        // ---- Win32 ----
        delegate bool EnumProc(IntPtr hwnd, IntPtr lp);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lp);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern int GetWindowThreadProcessId(IntPtr h, out int pid);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder sb, int n);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder sb, int n);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
        [DllImport("user32.dll")] static extern bool GetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT wp);
        [DllImport("user32.dll")] static extern bool SetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT wp);
        [DllImport("kernel32.dll")] static extern bool FreeConsole();
        [DllImport("kernel32.dll")] static extern bool AttachConsole(int pid);
        [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();

        [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
        [StructLayout(LayoutKind.Sequential)]
        struct WINDOWPLACEMENT { public int length, flags, showCmd; public POINT minPos, maxPos; public RECT normal; }

        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);

        // In a process started hidden, Windows also hides the first window it shows.
        // Showing that window a second time works.
        public static void ForceShow(IntPtr hwnd) { ShowWindow(hwnd, 5 /*SW_SHOW*/); }

        [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int index);
        [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int value, int size);

        // False for tool windows (widgets, overlays) and windows an app keeps hidden from the user.
        public static bool IsAppWindow(long hwnd)
        {
            var h = new IntPtr(hwnd);
            int cloaked;
            if (DwmGetWindowAttribute(h, 14 /*DWMWA_CLOAKED*/, out cloaked, 4) != 0) cloaked = 0;
            return (GetWindowLong(h, -20 /*GWL_EXSTYLE*/) & 0x80 /*WS_EX_TOOLWINDOW*/) == 0
                && (cloaked & 1 /*DWM_CLOAKED_APP; 2 only means another virtual desktop*/) == 0;
        }

        // Visible, unowned top-level windows of the given process ids (PowerShell passes none as null).
        public static List<WinInfo> Windows(int[] pids)
        {
            var want = new HashSet<int>(pids ?? new int[0]);
            var result = new List<WinInfo>();
            EnumWindows((h, lp) =>
            {
                int pid; GetWindowThreadProcessId(h, out pid);
                if (!want.Contains(pid) || !IsWindowVisible(h) || GetWindow(h, 4 /*GW_OWNER*/) != IntPtr.Zero) return true;
                var t = new StringBuilder(512); GetWindowText(h, t, 512);
                if (t.Length == 0) return true;
                var c = new StringBuilder(256); GetClassName(h, c, 256);
                var wp = new WINDOWPLACEMENT(); wp.length = Marshal.SizeOf(wp); GetWindowPlacement(h, ref wp);
                result.Add(new WinInfo {
                    Hwnd = h.ToInt64(), Pid = pid, Title = t.ToString(), Class = c.ToString(),
                    Left = wp.normal.L, Top = wp.normal.T, Right = wp.normal.R, Bottom = wp.normal.B,
                    ShowCmd = wp.showCmd, Desktop = DesktopOf(h),
                    RestoreMax = wp.showCmd == 2 && (wp.flags & 2 /*WPF_RESTORETOMAXIMIZED*/) != 0 });
                return true;
            }, IntPtr.Zero);
            return result;
        }

        // The Windows Terminal window hosting a console process: its ConPTY pseudo-console
        // window is owned by the terminal window. Detaches this process from its own console.
        public static long TerminalWindowOf(int pid)
        {
            FreeConsole();
            if (!AttachConsole(pid)) return 0;
            IntPtr con = GetConsoleWindow();
            IntPtr owner = con == IntPtr.Zero ? IntPtr.Zero : GetWindow(con, 4 /*GW_OWNER*/);
            FreeConsole();
            return owner.ToInt64();
        }

        // showCmd: 1 normal, 2 minimized, 3 maximized.
        public static void Place(IntPtr hwnd, int l, int t, int r, int b, int showCmd, bool restoreMax)
        {
            var wp = new WINDOWPLACEMENT(); wp.length = Marshal.SizeOf(wp); GetWindowPlacement(hwnd, ref wp);
            wp.normal.L = l; wp.normal.T = t; wp.normal.R = r; wp.normal.B = b;
            wp.showCmd = showCmd == 2 ? 7 /*SW_SHOWMINNOACTIVE*/ : showCmd == 3 ? 3 : 4 /*SW_SHOWNOACTIVATE*/;
            SetWindowPlacement(hwnd, ref wp);
            if (showCmd != 2) return;
            GetWindowPlacement(hwnd, ref wp);
            wp.flags = restoreMax ? wp.flags | 2 : wp.flags & ~2;
            wp.showCmd = 2;   // the flag only counts together with SW_SHOWMINIMIZED
            SetWindowPlacement(hwnd, ref wp);
        }

        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool WTSQuerySessionInformation(IntPtr server, int session, int infoClass, out IntPtr buffer, out int bytes);
        [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct WTSINFO
        {
            public int State, SessionId, InBytes, OutBytes, InFrames, OutFrames, InCompressed, OutCompressed;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string WinStation;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 17)] public string Domain;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 21)] public string User;
            public long Connect, Disconnect, LastInput, Logon, Current;
        }

        // When the user signed in to this session. Unlike the boot time, it also changes after a sign-out
        // and after a shutdown with Fast Startup.
        public static DateTime SignInTime()
        {
            IntPtr buf; int n;
            if (!WTSQuerySessionInformation(IntPtr.Zero, -1, 24 /*WTSSessionInfo*/, out buf, out n))
                throw new System.ComponentModel.Win32Exception();
            try { return DateTime.FromFileTime(((WTSINFO)Marshal.PtrToStructure(buf, typeof(WTSINFO))).Logon); }
            finally { WTSFreeMemory(buf); }
        }
    }
}
