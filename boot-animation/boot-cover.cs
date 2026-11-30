// boot-cover.cs - instant black cover for the boot intro.
//
// WHY THIS EXISTS
//   The boot intro's "curtain" used to be created by wallpaper-boot.ps1 after
//   PowerShell had started.  On this machine a cold powershell.exe takes about
//   1.1 s, and the WinForms curtain another ~0.35 s, so the desktop could be
//   visible for 1.4-1.9 s after the logon task fired -- reported as "after
//   entering the PIN the black screen sometimes does not cover the desktop".
//
//   This tiny native exe is launched FIRST (by wallpaper-boot-launch.vbs or by
//   the scheduled task).  It covers every monitor in ~50-150 ms, then starts
//   wallpaper-boot.ps1 and stays alive as the black backdrop until the script
//   signals the named event Local\BootCoverStop (or the script exits, or the
//   --wait timeout expires).
//
// USAGE
//   boot-cover.exe --ps1 "D:\...\wallpaper-boot.ps1" --wait 300000
//   boot-cover.exe --wait 5000        (cover only, for testing)
//
// SAFETY
//   * hard timeout (--wait, default 300 s) so a wedged script cannot leave a
//     permanently black screen
//   * exits as soon as the script process it started exits
//   * no hooks, no input capture, no elevation; it only draws and exits
//
// ASCII ONLY.  Build: build-cover.ps1 (Add-Type -OutputAssembly).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public static class BootCover
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    private delegate bool MonProc(IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data);

    [DllImport("user32.dll")] private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonProc cb, IntPtr data);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] private static extern bool SetProcessDPIAware();

    private const int SM_XVIRTUALSCREEN = 76;
    private const int SM_YVIRTUALSCREEN = 77;
    private const int SM_CXVIRTUALSCREEN = 78;
    private const int SM_CYVIRTUALSCREEN = 79;

    private static readonly List<Form> Forms = new List<Form>();
    private static EventWaitHandle StopEvent;
    private static Process Child;
    private static Mutex InstanceMutex;
    private static int MaxMs = 300000;
    private static DateTime Started = DateTime.UtcNow;

    [STAThread]
    private static int Main(string[] args)
    {
        string ps1 = null;
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--ps1" && i + 1 < args.Length) { ps1 = args[++i]; }
            else if (args[i] == "--wait" && i + 1 < args.Length) { int.TryParse(args[++i], out MaxMs); }
        }
        if (MaxMs < 1000) { MaxMs = 1000; }

        try { SetProcessDPIAware(); } catch { }

        // Single cover.  Two launchers (task + a manual double-click) must not
        // stack black windows, and they must not fight over the stop event.
        bool firstInstance;
        try { InstanceMutex = new Mutex(true, @"Local\BootCoverInstance", out firstInstance); }
        catch { firstInstance = true; }

        try
        {
            bool created;
            StopEvent = new EventWaitHandle(false, EventResetMode.ManualReset, @"Local\BootCoverStop", out created);
        }
        catch { StopEvent = null; }

        if (!firstInstance)
        {
            // A cover is already up.  Still start the script (same behaviour as
            // the old launcher), then leave the existing cover alone.
            LaunchScript(ps1);
            return 0;
        }

        BuildCover();

        LaunchScript(ps1);

        var timer = new System.Windows.Forms.Timer();
        timer.Interval = 100;
        timer.Tick += delegate
        {
            bool done = false;
            if ((DateTime.UtcNow - Started).TotalMilliseconds > MaxMs) { done = true; }
            if (!done && StopEvent != null && StopEvent.WaitOne(0)) { done = true; }
            if (!done && Child != null)
            {
                try { if (Child.HasExited) { done = true; } } catch { }
            }
            if (done)
            {
                CloseAll();
                Application.ExitThread();
            }
            else
            {
                SyncCover();
            }
        };
        timer.Start();
        Application.Run(new ApplicationContext());
        CloseAll();
        return 0;
    }

    private static void LaunchScript(string ps1)
    {
        if (string.IsNullOrEmpty(ps1) || !System.IO.File.Exists(ps1)) { return; }
        try
        {
            var psi = new ProcessStartInfo(
                "powershell.exe",
                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + ps1 + "\"");
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            Child = Process.Start(psi);
        }
        catch { Child = null; }
    }

    private static Rectangle[] Monitors()    {
        var list = new List<Rectangle>();
        MonProc cb = delegate(IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data)
        {
            list.Add(new Rectangle(r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top));
            return true;
        };
        try { EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero); } catch { }
        if (list.Count == 0)
        {
            list.Add(new Rectangle(
                GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN),
                GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN)));
        }
        return list.ToArray();
    }

    private static void BuildCover()
    {
        foreach (Rectangle r in Monitors())
        {
            var f = new CoverForm();
            f.FormBorderStyle = FormBorderStyle.None;
            f.StartPosition = FormStartPosition.Manual;
            f.AutoScaleMode = AutoScaleMode.None;
            f.Bounds = r;
            f.BackColor = Color.Black;
            f.TopMost = true;
            f.ShowInTaskbar = false;
            f.ControlBox = false;
            f.MinimizeBox = false;
            f.MaximizeBox = false;
            f.Text = "";
            f.Show();
            Forms.Add(f);
        }
    }

    private static void SyncCover()
    {
        Rectangle[] now = Monitors();
        bool same = (now.Length == Forms.Count);
        if (same)
        {
            for (int i = 0; i < now.Length; i++)
            {
                if (Forms[i].Bounds != now[i]) { same = false; break; }
            }
        }
        if (same) { return; }

        CloseAll();
        BuildCover();
    }

    private static void CloseAll()
    {
        foreach (Form f in Forms)
        {
            try { f.Close(); } catch { }
        }
        Forms.Clear();
    }

    private sealed class CoverForm : Form
    {
        protected override bool ShowWithoutActivation { get { return true; } }
    }
}
