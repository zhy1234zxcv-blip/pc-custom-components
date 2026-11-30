# 开机动画（550W）· 设计与踩坑

> 目标：开机输完 PIN 后，屏幕先变全黑，再完整播放一段 550W 开机动画，然后黑幕淡出到桌面；全程不能闪出桌面图标/任务栏/壁纸。

## 一、运行链路

```
任务计划 \WallpaperBootIntro（登录时触发，wscript.exe）
  └─ wallpaper-boot-launch.vbs
       ├─ boot-cover.exe  --ps1 wallpaper-boot.ps1 --wait 300000
       │    ├─ 每块显示器一个黑色置顶窗口（原生 WinForms，约 50-150ms 就位）
       │    ├─ 启动 powershell -File wallpaper-boot.ps1
       │    └─ 作为"最底层的黑幕"一直存在，直到脚本发 Local\BootCoverStop
       └─ （没有 boot-cover.exe 时）直接启动 PowerShell
            └─ wallpaper-boot.ps1
                 ├─ 每块显示器再盖一层自己的黑幕（用于最后做 alpha 淡出）
                 ├─ 隐藏桌面图标 + 任务栏（WS_EX_LAYERED 改 alpha）
                 ├─ 等 LogonUI.exe 消失（真正登录完成）
                 ├─ 采样屏幕，证明"确实全黑"（亮度 ≤24）才开播
                 ├─ 用 Wallpaper Engine 在每块屏开一个弹窗播 boot_intro_nolead.mp4
                 ├─ 按"首帧确认"起算 5800ms，完整播完内容
                 └─ 关弹窗 → 黑幕淡出 → 图标/任务栏淡回
```

- 播放引擎：`wallpaper64.exe -control openWallpaper -file <mp4> -playInWindow BootIntro -x/y/width/height ...`
- ESC 随时中止；`wallpaper-boot-guard.ps1` 是独立进程的保险：主脚本卡死/被杀时由它恢复桌面、关掉所有弹窗。
- 日志：`wallpaper-boot.log`（>2MB 自动轮转为 `.old`），截图：`diag\`。加一个名为 `RECORD` 的空文件可以让每次运行用 ffmpeg 录 16 秒屏（诊断用，默认关闭）。

## 二、为什么需要 boot-cover.exe（2026-11-30 修复）

用户反馈：**有时候输完密码进桌面，黑屏没盖住，动画突兀出现**。

实测启动链耗时（这台机器）：

| 阶段 | 实测 |
|---|---|
| 冷启动 `powershell.exe -NoProfile` | **约 1.1 s** |
| wscript → 脚本写出第一行日志 | **约 1.9 s** |
| 脚本内 WinForms 黑幕建成 | 再加 0.33–0.41 s |

也就是说，任务一旦在登录后才真正跑起来，桌面会**先亮 1.4–1.9 秒**，然后才被黑幕盖住——这就是"黑屏没盖住"。

修法：把"盖黑"这一步从 PowerShell 里拿出来，做成一个 8KB 的原生 exe（`boot-cover.cs` → `boot-cover.exe`）：

- 由 VBS **第一个**启动，约 50–150ms 就能盖住所有显示器；
- 然后才启动 PowerShell，脚本的 0.3–0.4s 黑幕在这层黑底下做，用户看不到；
- 脚本确认自己的黑幕已经盖好（采样全黑）后，发 `Local\BootCoverStop` 让 helper 退出；helper 也在脚本进程退出或 300s 超时后自动退出；
- 单实例互斥：重复启动的第二个 cover 直接退出，不会叠两层黑。

## 三、其他已修的问题

### 1. 迁移后组件跑不起来

`param()` 里用了 `Join-Path $PSScriptRoot ...`，但 **PS 5.1 的 `param()` 里 `$PSScriptRoot` 是空字符串** → 启动即抛错。
任务 `LastTaskResult=0` 只是 wscript 的返回码，脚本其实一行都没跑。

**修法**：路径默认值留空，在脚本体内解析。

### 2. 黑幕"在窗口但不在屏幕上"

旧日志（2026-10-21 23:33）出现过：

```
sign-in UI gone at 22272ms
video confirmed on screen (brightness 255) 180ms after the pop-out opened
```

`255` 是桌面壁纸，不是动画。同时还有 `curtain covers 0,0 2800x1260` 出现在 2560x1440 的机器上 —— 建黑幕时读到的分辨率不是最终状态。
原因是 `System.Windows.Forms.Screen` / `SystemInformation.VirtualScreen` 是**首读缓存**的。

**修法**：实时 `GetSystemMetrics` + `EnumDisplayMonitors`；每块屏一个黑幕窗口；开播前采样证明全黑；窗口被系统销毁时自动重建；登录切换的 800ms 内每三 tick 采样一次，日志记录 `handover brightness max`。

### 3. Wallpaper Engine 不认中文路径

`-file` 参数是中文路径时，WPE 窗口照建、位置照对，但一帧都不画（实测：同一段视频 ASCII 路径亮度 100，中文路径恒 0）。
**修法**：`Resolve-WpeMediaPath` 依次尝试 ASCII 路径 → 8.3 短名 → 复制到 `%LOCALAPPDATA%\wallpaper-boot\`。

### 4. 动画没走完

旧逻辑按"发命令后 5700ms"计时，WPE 冷启动 0.8–1.5s，减完就砍到片尾。
现在按**首帧确认时刻**起算 `6000 - 200 = 5800ms`，完整播完内容，剩余黑尾吸收延迟（不会触发 10s 循环点）。

### 5. 多显示器

每块活动显示器各开一个弹窗（`BootIntro`、`BootIntro2`…，并行启动），黑幕覆盖全部屏。
显示拓扑变化会实时校正黑幕（重建限流 1 次/秒、整轮最多 12 次）；采样目标屏被拔掉会自动换一块。

## 四、任务计划设置

`WallpaperBootIntro` 必须关掉这两个默认值，否则**用电池时任务根本不会启动**，或者登录中途切电池时任务被终止（可能把图标/任务栏留在隐藏状态）：

```
DisallowStartIfOnBatteries = false
StopIfGoingOnBatteries     = false
StartWhenAvailable         = true
```

`toolbox\install-tasks.ps1` 会按上面的设置重新注册任务。

## 五、自测

```powershell
# 只走"黑幕 + 隐藏外壳 + 淡出"，不播动画（约 8s）
powershell -NoProfile -ExecutionPolicy Bypass -File .\wallpaper-boot.ps1 -SkipIntro

# 完整走一遍（约 11s）
powershell -NoProfile -ExecutionPolicy Bypass -File .\wallpaper-boot.ps1

# 只恢复桌面
powershell -NoProfile -ExecutionPolicy Bypass -File .\wallpaper-boot.ps1 -RestoreOnly
```

正常日志：

```
fast cover helper: present
curtain mon 0,0 2560x1600 hwnd=... topmost=True
handover brightness max = 0  (black throughout)
curtain verified covering every monitor (brightness 0) at 83ms
video confirmed on screen (brightness 51) 621ms after the pop-out opened
intro hold 5800ms ...
```

## 六、修改 C# 后要重编

| 文件 | 编译脚本 | 产物 |
|---|---|---|
| `wallpaper-boot.ps1` 里的 Add-Type C# | `build-interop.ps1` | `wb-interop.dll`（运行时编译要 0.7–12s，加载仅 ~15ms） |
| `boot-cover.cs` | `build-cover.ps1` | `boot-cover.exe` |
| `stream-privacy\privacy-tray.cs` | `stream-privacy\build-tray.ps1` | `dsh-privacy-tray.exe` |

## 七、坑位

- `.ps1` / `.bat` / `.vbs` 内容保持 **ASCII**（含中文的 .ps1 必须存成 UTF-8 **带 BOM**，否则 PS 5.1 按 ANSI 解析，中文变乱码/报错）。
- 不要再用 `[System.Windows.Forms.Screen]` 读屏幕几何（缓存）。
- `LastTaskResult=0` 只代表 wscript 启动成功，不代表脚本成功——看日志。
