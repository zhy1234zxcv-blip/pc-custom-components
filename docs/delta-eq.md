# 三角洲 EQ（Voicemeeter A1 自动切换）

> 目标：只在《三角洲行动》运行时，给耳机输出加一套"脚步声"EQ；退出游戏后恢复原来的 EQ/音量，麦克风链路完全不动。

## 结构

```
三角洲启动 → delta-eq.ps1 检测到 DeltaForceClient-Win64-Shipping.exe
           → 保存 Bus A1 当前 EQ（on/6 段频率/增益/Q）+ A1 音量
           → 应用预设（两声道）
           → 游戏退出 → 原样还原并删除存档
```

- 任务计划：`DeltaForceEQ`（登录时启动 + 每 15 分钟保活；单实例互斥）
- 只改 `Bus[0]`（A1）的 EQ 和音量；`Hardware Input 1 → B1` 的麦克风推子不受影响
- 日志：`audio\delta-eq.log`；存档：`audio\delta-eq.state.json`（用完即删）

## 预设曲线（只加强脚步，其余保持原版）

| 频段 | 频率 | 增益 | Q | 作用 |
|---|---|---|---|---|
| 1 | 50 Hz | 0 dB | 3.0 | 原版 |
| 2 | **200 Hz** | **+6 dB** | **1.2** | 三角洲脚步/跑动/跳跃（150–300 Hz） |
| 3 | 800 Hz | 0 dB | 3.0 | 原版 |
| 4 | 2000 Hz | 0 dB | 3.0 | 原版（切刀/换弹频段，不动） |
| 5 | 8000 Hz | 0 dB | 3.0 | 原版（枪声频段，不动） |
| 6 | 12000 Hz | 0 dB | 3.0 | 原版 |

A1 总线音量在应用时先 **-2 dB** 留 headroom，退出时还原。

依据（社区实测，三角洲混音）：脚步/跑/跳集中在 **150–300 Hz**，切刀/换弹/打药在 2–4 kHz，枪声约 8 kHz，装备细碎声 10 kHz 以上。
所以第一版"削 150、提 2.5–5k"实际上削在了脚步上、提在了换弹/枪声上；现在只保留 200 Hz 附近一个宽峰（Q 1.2 覆盖约 130–320 Hz），其余频段全部 0 dB，保持 Cloud III 原来的音色。
参考：[电玩帮《三角洲行动》耳机 EQ 教程](https://www.vgover.com/news/178177)、B 站"飓风 2/3 EQ 优化指南"（BV1C6Yi64ENV）。

## 关键坑：Remote API 必须"泵"

`VBVMR_SetParameterFloat()` 返回 0 **不代表生效**。实测（Voicemeeter Banana 2.1.2.2）：

- 只 set + sleep：读回永远是旧值，引擎不变；
- set 后持续调用 `VBVMR_IsParametersDirty()`（25 ms 一次，约 1–3 s）：值在 100–150 ms 内真正落地。

`delta-eq.ps1` 的 `Set-Param` 就是"写 → 泵 → 读回校验"，不通过会重试 3 次并写日志。

## 用法

```powershell
powershell -File delta-eq.ps1              # 监听模式（任务用的就是这个）
powershell -File delta-eq.ps1 -ApplyNow    # 立刻应用预设（调试）
powershell -File delta-eq.ps1 -RestoreNow  # 立刻还原存档（调试）
```

游戏进程名在脚本顶部 `$GameNames`；曲线在 `$Preset`；headroom 在 `$BusTrimDb`。
