# Windows 自定义组件（开机动画 / 串流隐私 / 救援 / 音频静默）

这套组件的目标很简单：**让一台 Windows 11 笔记本在日常使用和串流时"看起来正常"，并且坏了能一键救回来。**

| 组件 | 作用 | 触发方式 |
|---|---|---|
| [`boot-animation/`](boot-animation/) | 登录时先全屏遮黑，再用 Wallpaper Engine 完整播放 550W 开机动画，最后淡出到桌面 | 任务 `WallpaperBootIntro` |
| [`stream-privacy/`](stream-privacy/) | 串流时切到"仅内屏 + 亮度 0 + 静音本机输出"，托盘图标可一键开关 | 任务 `DSH-StreamGuard` + `DSH-PrivacyTray` |
| [`rescue/`](rescue/) | 长按 ESC 1.5s → 提权恢复亮度/显示/音频；`set-primary.ps1` 可把外接屏设为主屏 | 任务 `DSH-EscRescue` |
| [`audio/`](audio/) | Voicemeeter 托盘；`delta-eq.ps1`（旧总线 EQ，已停用）；ELKA + ReaEQ 只给三角洲挂 200Hz | HKCU Run（ELKA）/ 任务已禁用 |
| [`blkshark-fan/`](blkshark-fan/) | 黑鲨 BRB02 外置散热器自定义曲线：开机即接管、读笔记本 EC、托盘显示转速 | 任务 `BlksharkFan`（提权） |
| [`toolbox/`](toolbox/) | 一个菜单：隐私开关、紧急恢复、恢复桌面外壳、状态、安装任务 | 手动运行 |

> 全部脚本都**不做减法**：不删文件、不禁用显示器、不改系统策略。最坏的情况是"某个功能没生效"，不会把机器弄坏。
> 但两个"黑幕"组件都有独立的看门狗进程（`wallpaper-boot-guard.ps1` / `esc-watch.ps1`），ESC / 超时会恢复桌面。

## 快速开始

```powershell
# 1) 把仓库放到任意目录（脚本都用相对路径发现同级组件，不写死盘符）
# 2) 以管理员打开 PowerShell，注册 4 个登录任务（会自弹 UAC）
powershell -NoProfile -ExecutionPolicy Bypass -File .\toolbox\install-tasks.ps1
# 3) 重新登录或重启验证
```

装完可以在 `toolbox\manager.ps1` 里查看状态、开关隐私模式、跑紧急恢复。

## 环境要求

- Windows 11（10 也可以，凡是 PS 5.1 能跑的地方）
- **Wallpaper Engine**（开机动画用它播 mp4）—— 路径在 `boot-animation\wallpaper-boot.ps1` 顶部的 `$WpeExe`
- **Sunshine**（串流）—— 日志路径在 `stream-privacy\stream-guard.ps1` 顶部的 `$sunLog`
- **Voicemeeter**（可选，音频路由）
- PowerShell 模块 **AudioDeviceCmdlets**（可选，音频端点切换；没有就自动跳过）
- Python 3.12/3.13（**黑鲨散热器控制端只用标准库**；托盘另需 `pip install pystray pillow`）
- Python + `pystray` + `Pillow`（可选，只有跑 `privacy-tray.py` 时需要；仓库里已经带了编译好的 `dsh-privacy-tray.exe`）

## 目录结构

```
.
├─ boot-animation/          开机动画
│  ├─ wallpaper-boot.ps1        主脚本（播放/黑幕/隐藏外壳/淡出）
│  ├─ wallpaper-boot-guard.ps1  独立看门狗（ESC/卡死恢复）
│  ├─ wallpaper-boot-launch.vbs 启动器（先起 boot-cover.exe）
│  ├─ boot-cover.cs/.exe        原生快速黑幕（约 50-150ms 盖住全屏）
│  ├─ build-cover.ps1 / build-interop.ps1
│  ├─ wb-interop.dll            预编译 Win32 互操作（可选，缺了会回落运行时编译）
│  ├─ restore.bat               一键恢复图标/任务栏
│  └─ wallpaper/*.mp4           动画素材
├─ stream-privacy/          串流隐私
│  ├─ stream-guard.ps1          亮度/显示器/静音状态机
│  ├─ toggle-guard.ps1          一次性开/关
│  ├─ display-badge.ps1         任务栏上的 "1 in / 1 ex / 2 / 0" 小徽标
│  ├─ privacy-tray.cs/.exe      托盘图标（读心跳文件判断状态）
│  ├─ privacy-tray.py           托盘图标的 Python 参考实现
│  └─ README.md                 为什么这样实现（七种方案对比、踩坑）
├─ rescue/
│  ├─ esc-watch.ps1             长按 ESC 1.5s 触发
│  ├─ rescue.ps1                加法式恢复：亮度/显示器/音频
│  └─ set-primary.ps1           外接屏设为主屏（保持扩展）
├─ audio/
│  ├─ voicemeeter-silent.ps1/.vbs
│  ├─ delta-eq.ps1 / _run-delta-eq.vbs   旧方案：A1 总线 EQ（已停用）
│  └─ elka/                             ELKA FX Host + ReaEQ 路由（现用方案，见 docs/delta-eq.md）
├─ blkshark-fan/            黑鲨 BRB02 散热器自定义控制
│  ├─ blkshark-fan.py           主控制器（标准库 HID，曲线 + 速率限制）
│  ├─ uniwill_ec.py             只读笔记本 EC（温度/转速/占空比）
│  ├─ blkshark-tray.py          托盘图标（pystray + Pillow）
│  ├─ blkshark-sweep.py         共振扫描
│  ├─ blkshark-fan-task.ps1     提权计划任务（登录 + 5 分钟保活）
│  ├─ mode-sync.ps1             电源模式 -> quiet 上限
│  └─ task-install.bat / disable-vendor-autostart.bat / resonance-sweep.bat
├─ toolbox/
│  ├─ manager.ps1               交互菜单
│  └─ install-tasks.ps1         注册任务（含"电池也启动"的必要设置）
└─ docs/
   ├─ boot-animation.md         开机动画的设计、实测耗时、黑屏 bug 修复过程
   └─ rescue.md                 救援原则
```

## 设计要点（详细见 docs/）

- **开机动画的"黑屏没盖上"**：冷启动 PowerShell 要 1.1s，WinForms 黑幕再 0.35s——任务晚触发时桌面会先亮 1.4–1.9s。
  所以用 `boot-cover.exe` 先盖（50–150ms），PowerShell 在黑底下慢慢启动。见 [docs/boot-animation.md](docs/boot-animation.md)。
- **串流隐私**：这台机器上软件层面无法让内屏真正全黑（背光最低仍有微光），只能"仅内屏 + 亮度 0 + 物理遮盖"。
  状态检测只认 Sunshine 日志里的 `CLIENT CONNECTED/DISCONNECTED` 时间戳（TCP/进程 IO/行号窗口都试过，不可靠）。
  见 [stream-privacy/README.md](stream-privacy/README.md)。
- **救援只加不减**：任何"禁用显示器"的救援都可能让你彻底看不到画面。`rescue.ps1` 只做启用、重扫、切 `/external`、恢复亮度。
- **黑鲨散热器**：官方 App 只在"散热器"页面打开时下发一次转速，所以控制器自己算曲线（76–96 ℃ 线性、1200 rpm 地板、4350 上限），
  只发 `SetCoolingConfig`；笔记本 EC 只读，用于和本机风扇曲线共用同一个温度源。

## 编码约定

- `.ps1` / `.bat` / `.vbs` 内容默认 **纯 ASCII**；
- 含中文 UI 文本的 `.ps1`（`toolbox\*.ps1`）必须保存为 **UTF-8 with BOM**，否则 PowerShell 5.1 按 ANSI 解析会乱码；
- 改 C# 后按上表的 build 脚本重编（`build-interop.ps1` / `build-cover.ps1` / `build-tray.ps1`）。

## 已知限制

- 内屏无法真正全黑（硬件背光），物理遮盖仍是唯一 100% 方案；
- Wallpaper Engine 的 `-file` 不接受非 ASCII 路径，脚本会自动复制到 `%LOCALAPPDATA%`；
- 开机动画依赖 WPE 在启动时可用；WPE 没起来时脚本会跳过动画并正常还原桌面（日志里是 `WARN: wallpaper engine not running`）。
