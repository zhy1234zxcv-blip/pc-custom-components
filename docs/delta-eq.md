# 三角洲 EQ（ELKA + ReaEQ 方案）

> 目标：**只给游戏加 200Hz 脚步提升**，网易云等其它声音完全不经过 EQ；延迟尽量低。
> 旧方案（Voicemeeter A1 总线 EQ）已停用：它会把音乐一起染，且 `DeltaForceEQ` 任务已禁用。

## 架构

```
三角洲 → Voicemeeter Input (VAIO) → ELKA 里的 ReaEQ（200Hz +6）→ A1 → 耳机
网易云 → Voicemeeter AUX Input → AUX 条 → A1 → 耳机（不经过 VST）
A1 总线 EQ：关闭（Bus[0].eq.on = 0），A1 音量 0
```

ELKA 用 Voicemeeter 的 callback API，在 **VAIO 条**上插入 VST，再把处理后的声音送回 VAIO；
音乐走 AUX 条，不挂 VST，所以干净。两路都汇入 A1，仍然只有一条独占流到耳机，不会回退音箱。

## 为什么不用 Equalizer APO

Cherry 记录（2026-10-09）已查证：APO 装在 VB-Audio 虚拟设备上不受支持；装在真实耳机上会被 Voicemeeter 的 WDM/KS **独占模式**绕过。今天实测也确认了独占：A1 挂着时其他程序往 HyperX 输出会被转到笔记本音箱。所以改用 ELKA。

## 组件与路径

| 组件 | 路径 |
|---|---|
| ELKA FX Host（便携版 0.8.3.0） | `D:\自定义组件\音频\elka\Elka.VoiceMeeterFxHost.App.exe` |
| ELKA 配置 | `%APPDATA%\ElkaSoft\VoiceMeeterFxHost\wpf-main-window.json` |
| ReaEQ（VST2，ReaPlugs） | `C:\Program Files\VSTPlugins\ReaPlugs\reaeq-standalone.dll` |
| 可选 VST3（Marvel GEQ） | `C:\Program Files\Common Files\VST3\Marvel GEQ.vst3` |
| ELKA 运行日志 | `%LOCALAPPDATA%\ElkaSoft\VoiceMeeterFxHost\runtime.log` |

ELKA 已设置：**随 Windows 启动、启动到托盘、启动延迟 10 秒**（等 Voicemeeter 先起来）。

## ELKA 里的路由（已写入配置）

```
endpoint-source:1:6 (VAIO L) → node-input:0:0 (ReaEQ) → endpoint-destination:1:6
endpoint-source:1:7 (VAIO R) → node-input:0:1 (ReaEQ) → endpoint-destination:1:7
```

- `1` = CallbackMode.Input；`6/7` = VAIO 的 L/R 通道；`0` = VST 节点 slot。
- ELKA 启动日志应出现：`Restored 1 VST node(s) and 4 cable(s).`

## ReaEQ 参数（已设置）

| 参数 | 值 |
|---|---|
| 类型 | Band（peaking） |
| 频率 | 200 Hz |
| 增益 | +6 dB |
| Bandwidth | 1.0 oct |
| 输出 Gain | -2 dB（留 headroom） |

调整：ELKA 主界面 → 选中 ReaEQ → `Open` 打开编辑器；改完自动保存。

## 延迟现状

ELKA 状态行显示 `1024 spl @48k`（约 21ms 一块），Voicemeeter A1 是 KS 512 缓冲。
总增量大致 **20–30ms**（相对直连），比旧总线 EQ 略高，但音乐干净；打完一局如果觉得爆音/断续，
把 Voicemeeter System Settings 的 WDM/KS 缓冲调回 512，或把 ELKA 的 VST 换成 ReaEQ（已是零延迟）。

## 启动顺序

1. 登录 → Voicemeeter 启动（自带）
2. ELKA 延迟 10s 启动 → 连接 Voicemeeter → 恢复 VST 节点和 4 根线
3. 游戏用 `Voicemeeter Input`；网易云用默认 `Voicemeeter AUX Input`

## 停用旧方案

`DeltaForceEQ` 任务已 `Disabled`，`audio\delta-eq.ps1` 保留作历史参考，不再运行。
