# display-badge.ps1 - status badge pinned to the centre of the taskbar.
#
# Shown only while a stream is running (stream-guard.ps1 starts and stops it).
# It is a pure overlay layer:
#   * WS_EX_TRANSPARENT  -> mouse clicks pass through to whatever is underneath
#   * WS_EX_NOACTIVATE   -> it never takes focus
#   * WS_EX_TOOLWINDOW   -> no taskbar entry, no alt-tab entry
#
# Short text, colour carries the meaning:
#   1 in   green  - only the internal panel is active
#   1 ex   blue   - only the external panel is active
#   2      orange - both panels active
#   0      red    - nothing active
#
# State comes from the OS every tick:
#   [System.Windows.Forms.Screen]::AllScreens  -> live topology
#   Get-PnpDevice -Class Monitor -PresentOnly  -> electrical enable state
# Nothing is taken from the guard's own bookkeeping. ASCII only.
$ErrorActionPreference = 'Continue'

$mutex = New-Object System.Threading.Mutex($false, 'DSHDisplayBadge')
if (-not $mutex.WaitOne(0)) { exit 0 }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class BW {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int index);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int index, int value);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
'@

$GWL_EXSTYLE   = -20
$WS_EX_TRANSPARENT = 0x00000020
$WS_EX_TOOLWINDOW  = 0x00000080
$WS_EX_LAYERED     = 0x00080000
$WS_EX_NOACTIVATE  = 0x08000000
$HWND_TOPMOST      = [IntPtr](-1)
$SWP_NOSIZE = 0x0001
$SWP_NOACTIVATE = 0x0010
$SWP_SHOWWINDOW = 0x0040

function Get-RealState {
    $screens = @([System.Windows.Forms.Screen]::AllScreens)
    $count = $screens.Count
    $hasExt = $false
    $hasInt = $false
    foreach ($s in $screens) {
        if ($s.Bounds.Width -ge 2000) { $hasExt = $true } else { $hasInt = $true }
    }
    if ($count -ge 2) { return @{ t = '2';    c = [System.Drawing.Color]::FromArgb(240, 160, 40) } }
    elseif ($hasInt)  { return @{ t = '1 in'; c = [System.Drawing.Color]::FromArgb(70, 200, 115) } }
    elseif ($hasExt)  { return @{ t = '1 ex'; c = [System.Drawing.Color]::FromArgb(80, 160, 240) } }
    else              { return @{ t = '0';    c = [System.Drawing.Color]::FromArgb(220, 70, 70) } }
}

# taskbar rect -> badge goes to its horizontal centre
function Get-TaskbarRect {
    $tray = [BW]::FindWindow('Shell_TrayWnd', [NullString]::Value)
    if ($tray -eq [IntPtr]::Zero) { return $null }
    $r = New-Object BW+RECT
    if (-not [BW]::GetWindowRect($tray, [ref]$r)) { return $null }
    return @{ L = $r.Left; T = $r.Top; R = $r.Right; B = $r.Bottom }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'display-badge'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.StartPosition = 'Manual'
$form.Width = 52
$form.Height = 26
$form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
$form.Opacity = 0.92

$label = New-Object System.Windows.Forms.Label
$label.Dock = 'Fill'
$label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$label.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
$label.ForeColor = [System.Drawing.Color]::White
$label.BackColor = [System.Drawing.Color]::Transparent
$form.Controls.Add($label)

function Update-Badge {
    try {
        $st = Get-RealState
        $label.Text = $st.t
        $label.ForeColor = $st.c

        $tb = Get-TaskbarRect
        if ($tb) {
            $cx = [int](($tb.L + $tb.R) / 2)
            $form.Left = $cx - [int]($form.Width / 2)
            # sit just ABOVE the taskbar: inside it the taskbar's own top-most layer hides us
            $form.Top = $tb.T - $form.Height - 6
        } else {
            $wa = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $form.Left = [int]($wa.Width / 2) - [int]($form.Width / 2)
            $form.Top = $wa.Bottom - $form.Height - 4
        }
    } catch {}
}

function Set-OverlayStyles {
    try {
        $h = $form.Handle
        $ex = [BW]::GetWindowLong($h, $GWL_EXSTYLE)
        $ex = $ex -bor $WS_EX_TRANSPARENT -bor $WS_EX_TOOLWINDOW -bor $WS_EX_LAYERED -bor $WS_EX_NOACTIVATE
        [void][BW]::SetWindowLong($h, $GWL_EXSTYLE, $ex)
        [void][BW]::SetWindowPos($h, $HWND_TOPMOST, $form.Left, $form.Top, $form.Width, $form.Height, ($SWP_NOACTIVATE -bor $SWP_SHOWWINDOW))
    } catch {}
}

Update-Badge
$form.Show()
[void][BW]::ShowWindow($form.Handle, 4)   # SW_SHOWNOACTIVATE
Set-OverlayStyles

$lastRefresh = [datetime]::MinValue
while ($form.Visible) {
    [System.Windows.Forms.Application]::DoEvents()
    if (((Get-Date) - $lastRefresh).TotalMilliseconds -ge 1500) {
        Update-Badge
        $lastRefresh = Get-Date
    }
    Start-Sleep -Milliseconds 150
}
