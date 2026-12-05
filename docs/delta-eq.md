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

## 预设曲线（6 段参数 EQ）

| 频段 | 频率 | 增益 | Q | 作用 |
|---|---|---|---|---|
| 1 | 50 Hz | -6 dB | 1.5 | 压爆炸/轰鸣 |
| 2 | 150 Hz | -4 dB | 1.5 | 去浑浊 |
| 3 | 500 Hz | -2 dB | 2.0 | 收枪声胸腔感 |
| 4 | 2500 Hz | +4 dB | 2.0 | 脚步/布料/换弹 |
| 5 | 5000 Hz | +3 dB | 2.0 | 高频细节 |
| 6 | 8000 Hz | +1 dB | 1.5 | 空气感 |

A1 总线音量在应用时先 **-2 dB** 留 headroom，退出时还原。
依据：HP 的 FPS EQ 建议（100–200 Hz 降 4–6 dB、2–4 kHz 升 4–6 dB），以及 HyperX 官方对 Cloud III 的建议（少堆低频/空间音效）。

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
