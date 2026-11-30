#!/usr/bin/env python3
"""
blkshark-tray.py -- a taskbar-tray indicator for blkshark-fan.py.

WHY THIS IS A SEPARATE PROCESS
    The controller runs elevated, from Task Scheduler.  A tray icon belongs to
    the user's own desktop session, and merging the two would mean the icon
    disappears whenever the controller restarts, and the controller dies
    whenever the shell does.  So they are kept apart and talk through ONE
    file: blkshark-fan.status.json, rewritten by the controller every control
    cycle (~2 s).

    Nothing here can hurt the cooler.  This process only reads a file and
    draws an icon; it never opens the HID device.

WHAT THE ICON TELLS YOU
    colour + digits        two digits = hundreds of rpm (24 means 2400 rpm)
    ---------------------  -------------------------------------------------
    green                  running, quiet (< 3150 rpm, below the noise line)
    amber                  running, audible (3150..3800 rpm)
    red                    running hard (>= 3800 rpm), or a fault
    grey  "--"             controller up, cooler not plugged in
    grey  "OFF"            switched off on purpose (blkshark-fan.off exists)
    red   "!"              controller dead, or the cooler link is down

    The arc around the rim is the speed as a fraction of the maximum, so the
    amount of colour reads as "how hard is it working" even before the digits
    are legible.  Hover for the exact numbers; right-click for detail.

STALENESS, NOT PROCESS PROBES
    "Is the program alive?" is answered by whether the file is still being
    updated, NOT by opening a handle to the controller.  The controller is
    elevated and this process is not, so a process probe could fail for
    permission reasons and paint a healthy controller as dead.  A file that
    stopped moving cannot be a false alarm.

    !!! STALE_S must stay above the slowest write the controller makes !!!
    Normal cycles write every ~3.5 s, but while the cooler is unplugged it
    writes only once per CONNECT_RETRY_S (10 s).  A tighter threshold would
    report an idle-but-healthy controller as dead.

THRESHOLDS
    3150 rpm is where this fan first becomes audible (measured 2026-10-07 --
    see the header of blkshark-fan.py).  The tray reads absolute rpm, so it
    needs no knowledge of the controller's curve.
"""

import json
import os
import subprocess
import sys
import threading
import time

from PIL import Image, ImageDraw, ImageFont
from pystray import Icon, Menu, MenuItem

HERE = os.path.dirname(os.path.abspath(__file__))
STATUS = os.path.join(HERE, 'blkshark-fan.status.json')
LOG = os.path.join(HERE, 'blkshark-fan.log')
OFF_FLAG = os.path.join(HERE, 'blkshark-fan.off')
TASK = 'BlksharkFan'

POLL_S = 2.0
STALE_S = 30.0

MAX_RPM = 4350
NOISY_RPM = 3150
LOUD_RPM = 3800

GREEN = (76, 209, 128, 255)
AMBER = (240, 180, 60, 255)
RED = (235, 80, 80, 255)
GREY = (150, 150, 155, 255)

S = 32                    # 16 px at 100% scaling, 24 at 150%, 32 at 200%
NO_WINDOW = 0x08000000    # CREATE_NO_WINDOW

FONT_PATHS = ('C:/Windows/Fonts/arialbd.ttf',
              'C:/Windows/Fonts/segoeuib.ttf')

DETAIL_LINES = 4          # menu rows reserved for the detail block


def wait_for_shell(timeout=180.0):
    """Block until the taskbar exists.

    This starts from the Run key at logon, and Windows does not guarantee that
    Explorer is up by then.  Registering a notification icon before
    Shell_TrayWnd exists silently produces an icon that never appears, and
    nothing short of a restart brings it back -- so wait for the shell here
    rather than hope.
    """
    import ctypes
    u32 = ctypes.WinDLL('user32', use_last_error=True)
    end = time.time() + timeout
    while time.time() < end:
        if u32.FindWindowW('Shell_TrayWnd', None):
            return True
        time.sleep(2)
    return False                    # give up quietly and try anyway


def _font(size):
    for p in FONT_PATHS:
        try:
            return ImageFont.truetype(p, size)
        except Exception:
            continue
    return ImageFont.load_default()


def render(label, frac, color):
    """A dark disc, a coloured arc for the speed, the label on top.

    A disc rather than a ring on purpose: rendered at the real tray size, the
    digits inside a thin ring turn to mush, while they stay legible on a solid
    dark disc.
    """
    im = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    d.ellipse((1, 1, S - 2, S - 2), fill=(24, 24, 26, 255))
    if frac > 0:
        d.arc((1, 1, S - 2, S - 2), start=-90,
              end=-90 + int(360 * min(1.0, frac)), fill=color, width=3)

    f = _font(18 if len(label) <= 2 else 14)
    bb = d.textbbox((0, 0), label, font=f)
    w, h = bb[2] - bb[0], bb[3] - bb[1]
    d.text(((S - w) / 2 - bb[0], (S - h) / 2 - bb[1]), label,
           font=f, fill=(255, 255, 255, 255))
    return im


def classify(st):
    """-> (label, arc fraction, colour, one-line state, detail lines)."""
    if os.path.exists(OFF_FLAG):
        return ('OFF', 0.0, GREY, '已手动关闭',
                ['blkshark-fan.off 存在', '控制器不会启动',
                 '删掉这个文件即可恢复', ''])

    if st is None:
        return ('!', 0.0, RED, '控制器无响应',
                ['还没读到状态文件', 'blkshark-fan.py 可能没在运行', '', ''])

    age = time.time() - float(st.get('ts') or 0)
    state = st.get('state') or 'ok'
    rpm = int(st.get('rpm') or 0)
    actual = st.get('actual')
    temp = st.get('temp')
    src = st.get('src') or '-'

    if age > STALE_S:
        return ('!', 0.0, RED, '控制器无响应',
                ['状态已停止更新 %.0f 秒' % age, '检查计划任务 %s' % TASK,
                 '右键 → 重启控制器', ''])

    if state == 'absent':
        return ('--', 0.0, GREY, '散热器未连接',
                ['控制器正常，但没找到散热器', '插上 USB 后会自动接管', '', ''])

    if state == 'lost':
        return ('!', rpm / float(MAX_RPM), RED, '散热器掉线',
                ['最后一次指令 %d rpm' % rpm, '正在重连…', '', ''])

    if state == 'degraded':
        return ('?', rpm / float(MAX_RPM), AMBER, '读回失败',
                ['指令 %d rpm，设备没回应' % rpm, '这是掉线前的半死状态',
                 '', ''])

    label = '%d' % (rpm // 100) if rpm else '--'
    if rpm >= LOUD_RPM:
        color, word = RED, '高转速'
    elif rpm >= NOISY_RPM:
        color, word = AMBER, '有声音'
    else:
        color, word = GREEN, '安静'

    detail = ['指令 %d rpm' % rpm,
              ('实测 %d rpm' % int(actual)) if actual else '实测 —（这次没读到）']
    if temp is not None:
        detail.append('温度 %.1f °C（%s）' % (float(temp), src))
    else:
        detail.append('温度 —')
    detail.append('状态：%s' % word)
    return (label, rpm / float(MAX_RPM), color, word, detail)


class Tray:
    def __init__(self):
        self.icon = None
        self.icon_image = None
        self._painted = None          # what is currently drawn
        self._rpm = 0
        self._actual = None
        self._temp = None
        self._src = '-'
        self._word = '启动中'
        self._detail = [''] * DETAIL_LINES
        self._stop = False

    # ---------------------------------------------------------------- read --
    @staticmethod
    def _load():
        try:
            with open(STATUS, 'r', encoding='utf-8') as f:
                return json.load(f)
        except Exception:
            return None

    # --------------------------------------------------------------- paint --
    def refresh(self):
        st = self._load()
        label, frac, color, word, detail = classify(st)

        self._word = word
        self._detail = (detail + [''] * DETAIL_LINES)[:DETAIL_LINES]
        if st and not os.path.exists(OFF_FLAG):
            self._rpm = int(st.get('rpm') or 0)
            self._actual = st.get('actual')
            self._temp = st.get('temp')
            self._src = st.get('src') or '-'
        else:
            self._rpm, self._actual, self._temp = 0, None, None

        painted = (label, round(frac, 2), color)
        if painted != self._painted:
            self._painted = painted
            try:
                self.icon_image = render(label, frac, color)
                if self.icon is not None:
                    self.icon.icon = self.icon_image
            except Exception:
                pass

        try:
            if self.icon is not None:
                self.icon.title = self._tip()
        except Exception:
            pass

    def _tip(self):
        """Hover text.  Windows truncates szTip at 128 chars -- stay under."""
        if self._rpm:
            head = '%d rpm' % self._rpm
            if self._actual:
                head += '（实测 %d）' % int(self._actual)
        else:
            head = '—'
        line2 = '%.1f °C · %s' % (float(self._temp), self._word) \
            if self._temp is not None else self._word
        tip = '散热器 %s\n%s' % (head, line2)
        return tip if len(tip) <= 120 else tip[:119] + '…'

    def _worker(self):
        while not self._stop:
            try:
                self.refresh()
            except Exception:
                pass                   # an indicator must never be a crash
            time.sleep(POLL_S)

    # ---------------------------------------------------------------- menu --
    # Every row below asks the tray for its text at the moment the menu is
    # shown, so the numbers are never the ones captured at startup.
    def _detail_at(self, i):
        def text(item):
            return self._detail[i] if i < len(self._detail) else ''
        return text

    def _head(self, item):
        return '风扇 %s rpm' % (self._rpm if self._rpm else '—')

    def _status_row(self, item):
        return self._word

    def open_log(self, icon=None, item=None):
        try:
            os.startfile(LOG)
        except Exception:
            try:
                subprocess.Popen(['notepad.exe', LOG], creationflags=NO_WINDOW)
            except Exception:
                pass

    def restart(self, icon=None, item=None):
        """Kick the scheduled task.  Unelevated is enough: it is the user's."""
        for args in (['/End', '/TN', TASK], ['/Run', '/TN', TASK]):
            try:
                subprocess.run(['schtasks'] + args,
                               creationflags=NO_WINDOW, timeout=20)
            except Exception:
                pass
            time.sleep(1)
        self.refresh()

    def quit(self, icon=None, item=None):
        self._stop = True
        icon.stop()

    # ---------------------------------------------------------------- run --
    def run(self):
        wait_for_shell()
        self.refresh()
        menu = Menu(
            MenuItem(self._head, None, enabled=False),
            MenuItem(self._status_row, None, enabled=False),
            Menu.SEPARATOR,
            *[MenuItem(self._detail_at(i), None, enabled=False)
              for i in range(DETAIL_LINES)],
            Menu.SEPARATOR,
            MenuItem('打开日志', self.open_log),
            MenuItem('重启控制器', self.restart),
            Menu.SEPARATOR,
            MenuItem('退出图标', self.quit),
        )
        self.icon = Icon('blkshark', self.icon_image or render('--', 0, GREY),
                         '散热器', menu)
        threading.Thread(target=self._worker, daemon=True).start()
        self.icon.run()


def claim_single_instance():
    """True if we are the only copy.

    Without this, a manual launch next to the Run-key copy gives two identical
    icons, and closing one leaves the other behind with no way to tell them
    apart.  A named mutex is released by the kernel when the process dies, so
    it cannot go stale the way a lock file can.
    """
    import ctypes
    ERROR_ALREADY_EXISTS = 183
    k32 = ctypes.WinDLL('kernel32', use_last_error=True)
    handle = k32.CreateMutexW(None, False, 'Local\\blkshark-tray-singleton')
    if not handle:
        return True                     # cannot tell; better to run than not
    if ctypes.get_last_error() == ERROR_ALREADY_EXISTS:
        return False
    claim_single_instance._handle = handle   # keep it open for the lifetime
    return True


if __name__ == '__main__':
    if sys.platform != 'win32':
        raise SystemExit('Windows only')
    if not claim_single_instance():
        raise SystemExit(0)
    Tray().run()
