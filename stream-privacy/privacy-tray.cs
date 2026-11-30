// privacy-tray.cs - tray icon for the stream privacy guard (source of dsh-privacy-tray.exe).
//
// State comes from stream-guard's heartbeat file (written every ~4 s), not from
// enumerating processes: cheap, and it also means "guard is alive" rather than
// "a process with a matching command line exists".
//
// Menu:
//   隐私保护：开/关（点击切换）   -> runs _run-toggle-guard.vbs
//   退出                          -> exits the tray only (the guard keeps running)
//
// Build (see build-tray.ps1):
//   Add-Type -Path privacy-tray.cs -OutputAssembly dsh-privacy-tray.exe
//           -OutputType WindowsApplication -ReferencedAssemblies System.Windows.Forms,System.Drawing
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Windows.Forms;

internal static class PrivacyTray
{
    private static NotifyIcon _icon;
    private static ToolStripMenuItem _toggleItem;
    private static Icon _iconOn;
    private static Icon _iconOff;
    private static bool _on;
    private static readonly string Here = Path.GetDirectoryName(Application.ExecutablePath);
    private static string Heartbeat { get { return Path.Combine(Here, "guard-heartbeat.txt"); } }

    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        _iconOn = BuildIcon(true);
        _iconOff = BuildIcon(false);

        var menu = new ContextMenuStrip();
        _toggleItem = new ToolStripMenuItem("隐私保护：关（点击开启）", null, OnToggle);
        menu.Items.Add(_toggleItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("退出", null, OnQuit));

        _icon = new NotifyIcon();
        _icon.ContextMenuStrip = menu;
        _icon.Icon = _iconOff;
        _icon.Text = "DSH 隐私保护：关";
        _icon.Visible = true;

        var timer = new Timer();
        timer.Interval = 5000;
        timer.Tick += delegate { Refresh(); };
        timer.Start();

        Refresh();
        Application.Run();
    }

    private static bool GuardAlive()
    {
        try { return (DateTime.Now - File.GetLastWriteTime(Heartbeat)).TotalSeconds < 30; }
        catch { return false; }
    }

    private static void Refresh()
    {
        bool now = GuardAlive();
        if (now == _on && _icon.Icon != null)
        {
            // still update the text in case a language switch happened
        }
        _on = now;
        _icon.Icon = _on ? _iconOn : _iconOff;
        _icon.Text = "DSH 隐私保护：" + (_on ? "开" : "关");
        _toggleItem.Text = _on ? "隐私保护：开（点击关闭）" : "隐私保护：关（点击开启）";
    }

    private static void OnToggle(object sender, EventArgs e)
    {
        try
        {
            string vbs = Path.Combine(Here, "_run-toggle-guard.vbs");
            if (File.Exists(vbs))
            {
                Process.Start(new ProcessStartInfo("wscript.exe", "\"" + vbs + "\"") { UseShellExecute = false });
            }
        }
        catch { }
        var t = new Timer();
        t.Interval = 1500;
        t.Tick += delegate { t.Stop(); t.Dispose(); Refresh(); };
        t.Start();
    }

    private static void OnQuit(object sender, EventArgs e)
    {
        _icon.Visible = false;
        Application.Exit();
    }

    private static Icon BuildIcon(bool on)
    {
        using (var bmp = new Bitmap(32, 32))
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);
            Color c = on ? Color.FromArgb(70, 200, 115) : Color.FromArgb(150, 150, 150);
            using (var pen = new Pen(c, 3f))
            {
                g.DrawEllipse(pen, 5, 5, 22, 22);
            }
            using (var brush = new SolidBrush(c))
            {
                g.FillRectangle(brush, 14, 10, 4, 12);
            }
            IntPtr h = bmp.GetHicon();
            return Icon.FromHandle(h);
        }
    }
}
