<#
DWAgent Setup - automatic, fast, for Windows 10 / 11. Uses only what Windows already has
(Windows PowerShell 5.1 + .NET Framework); nothing to install.

What it does (needs Administrator; asks with the normal Windows UAC prompt):
  1. Removes any earlier DWAgent: stops/deletes the "DWAgent" service, ends its processes,
     deletes its folder, its Uninstall entry, its tray-icon startup entry and shortcuts.
  2. Downloads the official installer (https://www.dwservice.net/download/dwagent.exe)
     and checks it is signed by "DWSNET s.r.l.".
  3. Runs the installer hidden off-screen and clicks through it in the background
     (the mouse never moves):  Install -> Next -> Next -> Yes -> Next -> (download) ->
     [install mode: top option, if shown] -> Next
  4. Shows the installer only on the "Enter the installation code" page.
     You type the code, click Next, then Close.

It runs completely in the background: no console, no extra window. The only thing you see
is the DWAgent installer on the code page (or an error message if something fails).
Every run is logged to C:\ProgramData\DWAgentAutoStart\log.txt

Run:
    Double-click  Run_DWAgent_Setup.bat
or  powershell -ExecutionPolicy Bypass -File DWAgent_AutoStart.ps1
#>
param(
    [switch]$BackgroundRun    # internal: set on the hidden, elevated copy
)

$ErrorActionPreference = 'Stop'
$PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

# ============================================================================ engine (C#)
# Window automation needs Win32 calls, so this part is C#; PowerShell compiles it at start-up.
$EngineSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;

namespace DWAutoStart
{
    public static class Native
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct RECT { public int Left, Top, Right, Bottom; }
        public delegate bool EnumProc(IntPtr hwnd, IntPtr lparam);

        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lparam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
        [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
        [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
        [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
        [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr dc);
        [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleBitmap(IntPtr dc, int w, int h);
        [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
        [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
        [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr dc);
        [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll", EntryPoint = "SystemParametersInfoW")] public static extern bool SystemParametersInfo(uint action, uint param, ref RECT r, uint flags);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
        [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
        [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "MessageBoxW")] public static extern int MessageBox(IntPtr h, string text, string caption, uint type);
    }

    // Picture of the installer's content area (works while the window is off-screen).
    public class Snap
    {
        public int W, H;
        public double Sx, Sy;
        byte[] buf;
        int stride;

        public static Snap Capture(IntPtr hwnd)
        {
            Native.RECT r;
            Native.GetClientRect(hwnd, out r);
            int w = Math.Max(r.Right, 1), h = Math.Max(r.Bottom, 1);
            IntPtr hdc = Native.GetDC(hwnd);
            IntPtr mdc = Native.CreateCompatibleDC(hdc);
            IntPtr bmp = Native.CreateCompatibleBitmap(hdc, w, h);
            IntPtr old = Native.SelectObject(mdc, bmp);
            if (!Native.PrintWindow(hwnd, mdc, 3))      // client area + full content
                Native.PrintWindow(hwnd, mdc, 1);
            Native.SelectObject(mdc, old);
            Snap s = new Snap();
            using (Bitmap b = Image.FromHbitmap(bmp)) s.Load(b);
            Native.DeleteObject(bmp);
            Native.DeleteDC(mdc);
            Native.ReleaseDC(hwnd, hdc);
            return s;
        }

        public static Snap FromBitmap(Bitmap b) { Snap s = new Snap(); s.Load(b); return s; }

        void Load(Bitmap b)
        {
            W = b.Width; H = b.Height;
            Sx = W / Engine.BaseW; Sy = H / Engine.BaseH;
            BitmapData d = b.LockBits(new Rectangle(0, 0, W, H), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            stride = W * 4;
            buf = new byte[stride * H];
            for (int y = 0; y < H; y++)      // row by row: captured bitmaps can be stored bottom-up
                Marshal.Copy(new IntPtr(d.Scan0.ToInt64() + (long)y * d.Stride), buf, y * stride, stride);
            b.UnlockBits(d);
        }

        public int X(double v) { return (int)Math.Round(v * Sx); }
        public int Y(double v) { return (int)Math.Round(v * Sy); }

        public int Raw(int x, int y)
        {
            if (x < 0 || y < 0 || x >= W || y >= H) return 255;
            int i = y * stride + x * 4;
            return (buf[i] + buf[i + 1] + buf[i + 2]) / 3;
        }

        public bool Blank()
        {
            return Raw(W / 2, H / 3) == 0 && Raw(5, 5) == 0 && Raw(W - 5, 5) == 0;
        }

        static bool In(int v, int lo, int hi) { return v > lo && v < hi; }

        // null = no radio button there, true = selected, false = not selected
        public bool? Radio(int[] pos)
        {
            int x0 = X(pos[0]), y0 = Y(pos[1]);
            for (int y = y0 - X(8); y <= y0 + X(8); y++)
                for (int x = x0 - X(3); x <= x0 + X(3); x++)
                {
                    if (In(Raw(x - X(9), y), 100, 215) && In(Raw(x + X(8), y), 100, 215)       // ring left/right
                        && In(Raw(x, y - X(9)), 100, 235) && In(Raw(x, y + X(8)), 100, 235)     // ring top/bottom
                        && Raw(x - X(13), y) > 230 && Raw(x + X(12), y) > 230)                 // white outside
                    {
                        int c = Raw(x, y);
                        if (c < 60 && Raw(x - X(2), y) < 80 && Raw(x + X(2), y) < 80) return true;
                        if (c > 230 && Raw(x - X(6), y) > 230 && Raw(x + X(5), y) > 200) return false;
                    }
                }
            return null;
        }

        public bool ButtonEnabled(int[] xr)
        {
            int y = Y(Engine.ButtonTextY), min = 255;
            for (int x = X(xr[0]); x < X(xr[1]); x++)
                for (int yy = y - 1; yy <= y + 1; yy++)
                    min = Math.Min(min, Raw(x, yy));
            return min < 100;
        }

        public bool HasField()
        {
            for (int y = Y(Engine.FieldY[0]); y < Y(Engine.FieldY[1]); y++)
            {
                bool all = true;
                for (int x = X(Engine.FieldX[0]); x < X(Engine.FieldX[1]); x += 10)
                {
                    int v = Raw(x, y);
                    if (!(v > 110 && v < 225)) { all = false; break; }
                }
                if (all) return true;
            }
            return false;
        }

        public string Page()
        {
            if (Radio(Engine.InstallRadio).HasValue && !Radio(Engine.TopRadio).HasValue && !HasField())
                return "license";
            if (HasField())
            {
                if (!ButtonEnabled(Engine.NextTextX)) return "busy";
                return ButtonEnabled(Engine.BackTextX) ? "path" : "code";
            }
            if (Radio(Engine.TopRadio).HasValue) return "choice";   // Next may be greyed out until picked
            if (!ButtonEnabled(Engine.NextTextX)) return "busy";
            return "other";
        }
    }

    public class Status
    {
        public int Version;
        public string Kind;    // step | done | error
        public string Text;
        public int Pct;        // -1 = busy (moving bar)
    }

    public class Engine
    {
        public const string InstallerUrl = "https://www.dwservice.net/download/dwagent.exe";
        public const string ExpectedSigner = "DWSNET s.r.l.";
        public const string WindowTitle = "DWAgent";
        public const string Service = "DWAgent";
        public const int PollMs = 80;

        // Positions inside the installer's content area, measured on the real installer at its own
        // (unscaled, 96-DPI) size of 780 x 530; scaled if the content size differs.
        public const double BaseW = 780, BaseH = 530;
        public static readonly int[] InstallRadio = { 121, 375 };
        public static readonly int[] TopRadio = { 121, 135 };
        public static readonly int[] NextBtn = { 225, 503 };
        public static readonly int[] CodeField = { 519, 135 };
        public const int ButtonTextY = 503;
        public static readonly int[] BackTextX = { 62, 97 };
        public static readonly int[] NextTextX = { 210, 242 };
        public static readonly int[] FieldX = { 392, 692 };
        public static readonly int[] FieldY = { 112, 129 };

        const string UninstallKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DWAgent";
        const string RunKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Run";

        public static string WorkDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "DWAgentAutoStart");
        public static string Installer { get { return Path.Combine(WorkDir, "dwagent.exe"); } }
        public static string LogFile { get { return Path.Combine(WorkDir, "log.txt"); } }

        public IntPtr Hwnd = IntPtr.Zero;
        public volatile bool Finished;
        readonly object sync = new object();
        Status st = new Status { Version = 0, Kind = "step", Text = "Getting ready...", Pct = 0 };

        // ------------------------------------------------------------------ status / log
        public Status GetStatus()
        {
            lock (sync) return new Status { Version = st.Version, Kind = st.Kind, Text = st.Text, Pct = st.Pct };
        }

        public void Report(string kind, string text, int pct)
        {
            lock (sync) { st.Version++; st.Kind = kind; st.Text = text; st.Pct = pct; }
            Log((kind == "error" ? "ERROR: " : "") + text);
        }

        public static void Log(string text)
        {
            try
            {
                Directory.CreateDirectory(WorkDir);
                File.AppendAllText(LogFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  "
                    + text.Replace("\r", "").Replace("\n", " ") + Environment.NewLine);
            }
            catch { }
        }

        // ------------------------------------------------------------------ main flow
        public void Start()
        {
            Thread t = new Thread(Run);
            t.IsBackground = true;
            t.Start();
        }

        public void Run()
        {
            try
            {
                // Work in the installer's own unscaled coordinates (it is not DPI-aware).
                try { Native.SetThreadDpiAwarenessContext(new IntPtr(-1)); } catch (EntryPointNotFoundException) { }

                RemoveOldInstall();
                GetInstaller();

                Report("step", "Opening the DWAgent installer...", 35);
                HashSet<IntPtr> before = new HashSet<IntPtr>(FindWindows());
                ProcessStartInfo psi = new ProcessStartInfo(Installer);
                psi.WorkingDirectory = WorkDir;
                psi.UseShellExecute = false;
                Process.Start(psi);
                DateTime end = DateTime.Now.AddSeconds(60);
                while (Hwnd == IntPtr.Zero && DateTime.Now < end)
                {
                    foreach (IntPtr h in FindWindows())
                        if (!before.Contains(h)) { Hwnd = h; break; }
                    if (Hwnd == IntPtr.Zero) Thread.Sleep(20);
                }
                if (Hwnd == IntPtr.Zero) throw new Exception("The DWAgent installer window did not appear.");
                Hide();

                Drive();

                Click(CodeField);              // cursor in the Code box
                Show();
                Report("done", "Ready - type your installation code in the DWAgent window,\nthen click Next and Close.", 100);
            }
            catch (Exception e)
            {
                if (Hwnd != IntPtr.Zero) Show();
                Report("error", e.Message, 0);
            }
            finally { Finished = true; }
        }

        // ------------------------------------------------------------------ remove old install
        static int RunQuiet(string file, string args, out string output)
        {
            ProcessStartInfo psi = new ProcessStartInfo(file, args);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            using (Process p = Process.Start(psi))
            {
                output = p.StandardOutput.ReadToEnd();
                p.WaitForExit();
                return p.ExitCode;
            }
        }

        static int RunQuiet(string file, string args) { string o; return RunQuiet(file, args, out o); }

        public static bool ServiceExists() { return RunQuiet("sc.exe", "query " + Service) != 1060; }

        static string RegRead(RegistryView view, string path, string name)
        {
            try
            {
                using (RegistryKey b = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, view))
                using (RegistryKey k = b.OpenSubKey(path))
                    return k == null ? null : k.GetValue(name) as string;
            }
            catch { return null; }
        }

        static readonly RegistryView[] Views = { RegistryView.Registry64, RegistryView.Registry32 };

        public static List<string> InstallDirs()
        {
            List<string> dirs = new List<string>();
            foreach (string v in new string[] { "ProgramFiles", "ProgramW6432", "ProgramFiles(x86)" })
            {
                string pf = Environment.GetEnvironmentVariable(v);
                if (!string.IsNullOrEmpty(pf)) dirs.Add(Path.Combine(pf, "DWAgent"));
            }
            foreach (RegistryView view in Views)
            {
                string loc = RegRead(view, UninstallKey, "InstallLocation");
                if (!string.IsNullOrEmpty(loc) && loc.Length > 5) dirs.Add(loc.TrimEnd('\\', '/'));
            }
            List<string> found = new List<string>();
            foreach (string d in dirs)
            {
                bool dup = false;
                foreach (string f in found) if (string.Equals(f, d, StringComparison.OrdinalIgnoreCase)) dup = true;
                if (!dup && Directory.Exists(d)) found.Add(d);
            }
            return found;
        }

        public static bool OldInstallPresent()
        {
            if (ServiceExists() || InstallDirs().Count > 0) return true;
            foreach (RegistryView view in Views)
                if (RegRead(view, UninstallKey, "DisplayName") != null) return true;
            return false;
        }

        static void KillAgentProcesses(List<string> dirs)
        {
            RunQuiet("taskkill.exe", "/F /T /IM dwagsvc.exe /IM dwagent.exe /IM dwaglnc.exe");
            foreach (Process p in Process.GetProcesses())       // anything else running from the folder
            {
                try
                {
                    string file = p.MainModule.FileName;
                    foreach (string d in dirs)
                        if (file.StartsWith(d + "\\", StringComparison.OrdinalIgnoreCase)) { p.Kill(); break; }
                }
                catch { }
            }
        }

        static void DeleteDir(string d)
        {
            try
            {
                foreach (string f in Directory.GetFiles(d, "*", SearchOption.AllDirectories))
                    File.SetAttributes(f, FileAttributes.Normal);
                Directory.Delete(d, true);
            }
            catch { }
        }

        public virtual void RemoveOldInstall()
        {
            if (!OldInstallPresent()) { Report("step", "No earlier DWAgent found", 10); return; }
            Report("step", "Removing the earlier DWAgent...", 10);
            List<string> dirs = InstallDirs();

            string q;
            RunQuiet("sc.exe", "stop " + Service);
            DateTime end = DateTime.Now.AddSeconds(15);
            while (DateTime.Now < end && RunQuiet("sc.exe", "query " + Service, out q) != 1060 && !q.Contains("STOPPED"))
                Thread.Sleep(200);
            KillAgentProcesses(dirs);
            RunQuiet("sc.exe", "delete " + Service);
            end = DateTime.Now.AddSeconds(20);
            while (ServiceExists() && DateTime.Now < end) Thread.Sleep(200);   // wait until Windows drops it

            foreach (string d in dirs)
                for (int i = 0; i < 15 && Directory.Exists(d); i++)          // files can stay locked briefly
                {
                    DeleteDir(d);
                    if (!Directory.Exists(d)) break;
                    KillAgentProcesses(new List<string> { d });
                    Thread.Sleep(400);
                }

            foreach (RegistryView view in Views)
            {
                try
                {
                    using (RegistryKey b = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, view))
                    {
                        b.DeleteSubKeyTree(UninstallKey, false);
                        using (RegistryKey run = b.OpenSubKey(RunKey, true))
                            if (run != null) run.DeleteValue("DWAgentMon", false);
                    }
                }
                catch { }
            }
            try
            {
                using (RegistryKey run = Registry.CurrentUser.OpenSubKey(RunKey, true))
                    if (run != null) run.DeleteValue("DWAgentMon", false);
            }
            catch { }
            foreach (Environment.SpecialFolder sf in new Environment.SpecialFolder[] {
                         Environment.SpecialFolder.CommonPrograms, Environment.SpecialFolder.Programs })
            {
                string p = Path.Combine(Environment.GetFolderPath(sf), "DWAgent");
                try
                {
                    if (Directory.Exists(p)) Directory.Delete(p, true);
                    if (File.Exists(p + ".lnk")) File.Delete(p + ".lnk");
                }
                catch { }
            }

            List<string> left = new List<string>();
            if (ServiceExists()) left.Add("the DWAgent service");
            foreach (string d in dirs) if (Directory.Exists(d)) left.Add(d);
            if (left.Count > 0)
                throw new Exception("Could not fully remove the earlier DWAgent (" + string.Join(", ", left.ToArray())
                                    + ").\nRestart Windows and run this again.");
        }

        // ------------------------------------------------------------------ installer download
        public virtual void GetInstaller()
        {
            Directory.CreateDirectory(WorkDir);
            Report("step", "Downloading the DWAgent installer...", 25);
            string tmp = Installer + ".part";
            try
            {
                ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072;   // TLS 1.2
                using (WebClient wc = new WebClient())
                {
                    wc.Headers.Add("User-Agent", "Mozilla/5.0");
                    wc.DownloadFile(InstallerUrl, tmp);
                }
                if (File.Exists(Installer)) File.Delete(Installer);
                File.Move(tmp, Installer);
            }
            catch (Exception e)
            {
                try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                if (!File.Exists(Installer))
                    throw new Exception("Could not download the installer - check the internet connection.\n(" + e.Message + ")");
                Report("step", "Download failed - using the copy downloaded earlier", 25);
            }

            Report("step", "Checking the installer's signature...", 30);
            string status = "", subject = "";
            using (System.Management.Automation.PowerShell ps = System.Management.Automation.PowerShell.Create())
            {
                ps.AddCommand("Get-AuthenticodeSignature").AddParameter("LiteralPath", Installer);
                foreach (System.Management.Automation.PSObject o in ps.Invoke())
                {
                    System.Management.Automation.Signature sig = o.BaseObject as System.Management.Automation.Signature;
                    if (sig == null) continue;
                    status = sig.Status.ToString();
                    subject = sig.SignerCertificate == null ? "" : sig.SignerCertificate.Subject;
                }
            }
            if (status != "Valid" || !subject.Contains(ExpectedSigner))
            {
                try { File.Delete(Installer); } catch { }
                throw new Exception("The downloaded installer is not properly signed by DWService ("
                                    + (status == "" ? "no signature" : status + " " + subject) + ").\nIt was deleted and not run.");
            }
        }

        // ------------------------------------------------------------------ installer window
        public static List<IntPtr> FindWindows()
        {
            List<IntPtr> found = new List<IntPtr>();
            Native.EnumProc cb = delegate (IntPtr h, IntPtr l)
            {
                StringBuilder sb = new StringBuilder(64);
                Native.GetWindowText(h, sb, 64);
                if (sb.ToString() == WindowTitle && Native.IsWindowVisible(h))
                {
                    Native.RECT r;
                    Native.GetClientRect(h, out r);
                    if (r.Right > 300 && r.Bottom > 200) found.Add(h);
                }
                return true;
            };
            Native.EnumWindows(cb, IntPtr.Zero);
            GC.KeepAlive(cb);
            return found;
        }

        public Snap Capture() { return Snap.Capture(Hwnd); }

        // Background click (posted mouse messages) - the real mouse never moves.
        public void Click(int[] pos)
        {
            Native.RECT r;
            Native.GetClientRect(Hwnd, out r);
            int x = (int)Math.Round(pos[0] * r.Right / BaseW);
            int y = (int)Math.Round(pos[1] * r.Bottom / BaseH);
            IntPtr lp = new IntPtr(((y & 0xFFFF) << 16) | (x & 0xFFFF));
            Native.PostMessage(Hwnd, 0x0200, IntPtr.Zero, lp);       // mouse move
            Native.PostMessage(Hwnd, 0x0201, new IntPtr(1), lp);     // left down
            Native.PostMessage(Hwnd, 0x0202, IntPtr.Zero, lp);       // left up
        }

        // Park the window just outside the screen: it keeps working, nobody sees it.
        public void Hide()
        {
            int right = Native.GetSystemMetrics(76) + Native.GetSystemMetrics(78);
            Native.SetWindowPos(Hwnd, IntPtr.Zero, right + 100, 0, 0, 0, 0x0001 | 0x0004 | 0x0010);
        }

        // Centre the window on the main screen and bring it to the front.
        public void Show()
        {
            if (Hwnd == IntPtr.Zero || !Native.IsWindow(Hwnd)) return;
            try { Native.SetThreadDpiAwarenessContext(new IntPtr(-1)); } catch (EntryPointNotFoundException) { }
            Native.RECT wa = new Native.RECT();
            Native.SystemParametersInfo(0x0030, 0, ref wa, 0);     // work area
            Native.RECT r;
            Native.GetWindowRect(Hwnd, out r);
            int w = r.Right - r.Left, h = r.Bottom - r.Top;
            int x = wa.Left + Math.Max(0, (wa.Right - wa.Left - w) / 2);
            int y = wa.Top + Math.Max(0, (wa.Bottom - wa.Top - h) / 2);
            Native.ShowWindow(Hwnd, 9);                              // restore
            Native.SetWindowPos(Hwnd, IntPtr.Zero, x, y, 0, 0, 0x0001 | 0x0004);
            Native.keybd_event(0x12, 0, 0, UIntPtr.Zero);            // ALT tap lets us take focus
            Native.keybd_event(0x12, 0, 2, UIntPtr.Zero);
            Native.SetForegroundWindow(Hwnd);
        }

        public string Wait(Func<Snap, string> test, int timeoutSec, string what)
        {
            DateTime end = DateTime.Now.AddSeconds(timeoutSec);
            while (DateTime.Now < end)
            {
                if (!Native.IsWindow(Hwnd)) throw new Exception("The installer window was closed.");
                Snap s = Capture();
                if (!s.Blank())
                {
                    string res = test(s);
                    if (res != null) return res;
                }
                Thread.Sleep(PollMs);
            }
            throw new Exception("The installer did not respond in time (" + what + ").");
        }

        public void SelectAndNext(int[] radio)
        {
            Click(radio);
            Wait(delegate (Snap s) { return s.Radio(radio) == true && s.ButtonEnabled(NextTextX) ? "ok" : null; },
                 10, "selecting an option");
            Click(NextBtn);
        }

        public virtual void Drive()
        {
            string last = null;
            int choices = 0;
            DateTime otherSince = DateTime.MinValue;
            while (true)
            {
                string skip = last;
                string page = Wait(delegate (Snap s)
                {
                    string p = s.Page();
                    return (p == "busy" || p == skip) ? null : p;
                }, 600, "waiting for the next page");

                if (page == "license")
                {
                    Report("step", "Starting installation...", 45);
                    SelectAndNext(InstallRadio);
                }
                else if (page == "path")
                {
                    Report("step", "Using the default install folder...", 55);
                    Click(NextBtn);
                }
                else if (page == "choice")
                {
                    choices++;
                    Report("step", choices == 1 ? "Confirming..." : "Choosing 'installation code'...", 62);
                    SelectAndNext(TopRadio);
                    Wait(delegate (Snap s) { return s.Page() != "choice" ? "ok" : null; }, 60, "leaving the choice page");
                    Report("step", "Downloading the agent files...", -1);
                }
                else if (page == "code")
                {
                    return;
                }
                else                                         // a page this tool does not know
                {
                    if (otherSince == DateTime.MinValue) otherSince = DateTime.Now;
                    if ((DateTime.Now - otherSince).TotalSeconds > 4)
                        throw new Exception("The installer showed a page this tool does not know.\n"
                                            + "It is now on screen - please finish it by hand.");
                    Thread.Sleep(PollMs);
                    continue;
                }
                otherSince = DateTime.MinValue;
                last = page == "choice" ? null : page;
            }
        }
    }
}
'@

# ============================================================================ helpers
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Initialize-Engine {
    if (-not ('DWAutoStart.Engine' -as [type])) {
        Add-Type -TypeDefinition $EngineSource -Language CSharp `
            -ReferencedAssemblies System.Drawing, System.Core, ([psobject].Assembly.Location)
    }
}

# ============================================================================ main
function Start-Main {
    if (-not $BackgroundRun) {
        # Start a hidden, elevated copy of this script (no console window) and return at once.
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                     '-File', "`"$PSCommandPath`"", '-BackgroundRun')
        try {
            if (Test-Admin) { Start-Process $PsExe -ArgumentList $argList -WindowStyle Hidden }
            else            { Start-Process $PsExe -ArgumentList $argList -WindowStyle Hidden -Verb RunAs }
            Write-Host "DWAgent setup is running in the background."
            Write-Host "Log: $env:ProgramData\DWAgentAutoStart\log.txt"
        } catch {
            Write-Host "Administrator rights were not granted - nothing was changed."
        }
        return
    }

    Initialize-Engine
    if (-not (Test-Admin)) {
        [void][DWAutoStart.Native]::MessageBox([IntPtr]::Zero, 'Administrator rights are needed.', 'DWAgent Setup', 0x40010)
        return
    }
    [DWAutoStart.Engine]::Log('---- run started ----')
    $engine = New-Object DWAutoStart.Engine
    $engine.Run()                       # everything happens in the background
    $s = $engine.GetStatus()
    if ($s.Kind -eq 'error') {          # the only message ever shown: when something went wrong
        [void][DWAutoStart.Native]::MessageBox([IntPtr]::Zero, $s.Text, 'DWAgent Setup', 0x40010)
    }
}

if ($MyInvocation.InvocationName -ne '.') { Start-Main }
