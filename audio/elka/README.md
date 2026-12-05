# ELKA FX Host + ReaEQ：只给三角洲挂 200Hz

这是 `docs/delta-eq.md` 里描述的现用方案的可复现步骤。
**为什么不用 Equalizer APO**：VB-Audio 虚拟设备不支持 APO，真实耳机端点又被 Voicemeeter 的 WDM/KS 独占绕过（Cherry 2026-10-09 记录 + 2026-12-05 实测）。ELKA 用 Voicemeeter 的 callback API，在 VAIO 条上插 VST，不碰音乐条。

## 组件

| 组件 | 下载/路径 |
|---|---|
| ELKA VoiceMeeter FX Host 0.8.3.0 | github.com/torment78/Elka.VoiceMeeterFxHost/releases（framework-dependent 版，需 .NET 8 Desktop Runtime） |
| ReaPlugs（含 ReaEQ，VST2 64-bit） | reaper.fm/reaplugs → `reaplugs236_x64-install.exe`，静默 `/S` |
| 可选：Marvel GEQ（VST3） | voxengo.com/product/marvelgeq（免费，零延迟图形 EQ） |

安装后位置：
- `C:\Program Files\VSTPlugins\ReaPlugs\reaeq-standalone.dll`
- `C:\Program Files\Common Files\VST3\Marvel GEQ.vst3`

## ELKA 配置

1. 启动 ELKA，左侧 **VST Routing** 展开 → **Scan**（默认扫描 VST2/VST3 目录）。
2. 选中 `reaeq-standalone [VST]` → **Add Node**。
3. 画布连线（Input -> Input）：
   - `VAIO L` → 节点 `L in`
   - `VAIO R` → 节点 `R in`
   - 节点 `L out` → 右侧 `VAIO L`
   - 节点 `R out` → 右侧 `VAIO R`
4. 选中节点 → **Open**，ReaEQ 里设：
   - Type `Band`，Frequency `200 Hz`，Gain `+6 dB`，Bandwidth `1.0 oct`
   - 输出 Gain `-2 dB`
5. Menu → **Start with Windows**、**Start to Tray**、**Delay Start**（延迟 10s，等 Voicemeeter 先启动）。

配置保存在 `%APPDATA%\ElkaSoft\VoiceMeeterFxHost\wpf-main-window.json`，仓库里的
`wpf-main-window.example.json` 是当前可用配置的副本（含 1 个 ReaEQ 节点 + 4 根线）。

## Voicemeeter 侧

- `Bus[0].eq.on = 0`、`Bus[0].gain = 0`（总线 EQ 关闭，避免重复染色）
- A1 = 耳机 (HyperX Cloud III)
- 默认播放 = `Voicemeeter AUX Input`（网易云/浏览器 → AUX → A1，干净）
- 游戏内输出 = `Voicemeeter Input`（VAIO → ReaEQ → A1）
- 默认录音 = `Voicemeeter Out B1`

## 延迟

ELKA 状态行显示 `1024 spl @48k`（约 21ms/块），加 Voicemeeter KS 512 缓冲。
相对直连约 **+20–30ms**；如果在意，可在 Voicemeeter System Settings 把 WDM/KS 缓冲降到 256
（ELKA 的块大小会跟随），代价是 CPU 尖峰时更容易爆音。

## 旧方案

`audio/delta-eq.ps1` + `DeltaForceEQ` 任务（A1 总线 EQ）已停用，仅作历史参考。
