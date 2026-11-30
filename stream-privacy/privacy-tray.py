# privacy-tray.py - standalone tray icon for the stream privacy guard.
#
# Left-click the icon (or use the menu) to toggle privacy mode; the menu label
# reflects the guard's real state, read from the guard's heartbeat file.  That
# is cheaper and more reliable than enumerating processes every few seconds.
#
# Requires: pip install pystray pillow
# The compiled tray (dsh-privacy-tray.exe, built from privacy-tray.cs) is the
# recommended way to run it; this file is the reference implementation.
import os
import subprocess
import threading
import time

from PIL import Image, ImageDraw
from pystray import Icon, Menu, MenuItem

HERE = os.path.dirname(os.path.abspath(__file__))
TOGGLE_VBS = os.path.join(HERE, "_run-toggle-guard.vbs")
HEARTBEAT = os.path.join(HERE, "guard-heartbeat.txt")

_state = {"on": False}
_lock = threading.Lock()


def _heartbeat_age() -> float:
    try:
        return time.time() - os.path.getmtime(HEARTBEAT)
    except OSError:
        return 1e9


def refresh() -> None:
    while True:
        try:
            with _lock:
                _state["on"] = _heartbeat_age() < 30
        except Exception:
            pass
        time.sleep(5)


def icon_image(on: bool) -> Image.Image:
    img = Image.new("RGB", (64, 64), (24, 24, 24))
    d = ImageDraw.Draw(img)
    color = (70, 200, 115) if on else (150, 150, 150)
    d.ellipse((8, 8, 56, 56), outline=color, width=6)
    d.rectangle((28, 20, 36, 40), fill=color)
    return img


def label(item) -> str:
    return "隐私保护：开（点击关闭）" if _state["on"] else "隐私保护：关（点击开启）"


def toggle(icon, item) -> None:
    try:
        subprocess.Popen(["wscript.exe", TOGGLE_VBS], creationflags=0x08000000)
        with _lock:
            _state["on"] = not _state["on"]
        icon.icon = icon_image(_state["on"])
        icon.title = "DSH 隐私保护：" + ("开" if _state["on"] else "关")
    except Exception:
        pass


def quit_app(icon, item) -> None:
    icon.stop()


if __name__ == "__main__":
    threading.Thread(target=refresh, daemon=True).start()
    _state["on"] = _heartbeat_age() < 30
    icon = Icon(
        "dsh-privacy",
        icon_image(_state["on"]),
        "DSH 隐私保护：" + ("开" if _state["on"] else "关"),
        Menu(MenuItem(label, toggle), Menu.SEPARATOR, MenuItem("退出", quit_app)),
    )
    icon.run()
