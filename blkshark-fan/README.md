# 黑鲨散热器（BRB02）自定义控制

> 目标：让外置散热器**开机就按自己的曲线工作**，而不是等官方 App 打开"散热器"页面才下发一次转速。

## 为什么需要它

官方「黑鲨装备箱」只有在它的散热器页面处于打开状态时才会把风扇转速推给 BRB02；
关掉页面/重启之后，风扇就停在最后一次的值。笔记本自己的风扇又是另一套 EC 曲线。
结果就是：机器很热的时候外置散热器可能还在低速，或者很安静的时候它一直响。

这个控制器从登录开始常驻：

- 读**笔记本 EC** 的温度/风扇转速/占空比（和笔记本自己的风扇曲线用同一个温度源）；
- 按一条"以安静为先"的曲线算出目标转速；
- 通过 HID 直接下发给 BRB02（只发 `SetCoolingConfig`）；
- 转速变化有速率限制，避免风扇反复忽快忽慢；
- 托盘图标显示当前转速和状态，右键可暂停/恢复。

## 曲线（`blkshark-fan.py` 顶部常量）

| 参数 | 值 | 说明 |
|---|---|---|
| `FLOOR_RPM` | 1200 | 实测能稳住的最低转速（要 1400/1100/800/500 都会落到 1200） |
| `RAMP_FROM` → `FULL_AT` | 76 ℃ → 96 ℃ | 线性爬升区间 |
| `NOISY_RPM` | 3150 | 这台机器上开始明显听得到的转速（约 88.4 ℃ 处穿过） |
| `MAX_RPM` | 4350 | 实测上限（要 4500 也只到 4350） |
| `MAX_UP` / `MAX_DOWN` | 400 / 150 rpm 每周期 | 变速速率限制 |
| `INTERVAL_S` | 2 s | 控制周期 |
| `EC_PWM_LOW/HIGH` | 170 / 240 | 笔记本自身风扇占空比，低于/高于此值时不额外助力/明显助力 |
| `ASSIST_MAX` | 500 rpm | EC 助力项的最大增量 |
| `QUIET_CAP` | 1200 rpm | `blkshark-fan.quiet` 存在时的上限（电源模式联动用） |

温度来源优先用 `uniwill_ec.py` 读 EC（Uniwill/MECHREVO 的 `AcpiTest_MULong`，只读），
EC 不可用时回落到 PDH 的 `High Precision Temperature`。

## 文件

| 文件 | 作用 |
|---|---|
| `blkshark-fan.py` | 主控制器（仅标准库，ctypes 直接走 HID） |
| `uniwill_ec.py` | 读笔记本 EC：温度 / 风扇转速 / 占空比（**只读**） |
| `blkshark-tray.py` | 托盘图标（需要 `pystray` + `Pillow`），读 `blkshark-fan.status.json` |
| `blkshark-sweep.py` | 共振扫描：逐个转速问"这个速度是否嗡嗡响" |
| `blkshark-fan-task.ps1` | 注册计划任务（提权、登录延迟 30s、每 5 分钟保活） |
| `mode-sync.ps1` | 读 OEM 控制中心的 `OperatingMode`，静音/均衡时给风扇加 `quiet` 上限 |
| `task-install.bat` | 安装/卸载任务（自动提权） |
| `disable-vendor-autostart.bat` | 关掉官方装备箱的开机自启（它会在登录时弹窗） |
| `resonance-sweep.bat` | 一键跑共振扫描（自动暂停控制器、结束后恢复） |
| `blkshark-fan.vbs` / `_run-mode-sync.vbs` | 无窗口启动器 |

## 安装

1. 装 Python 3.12/3.13（控制端只用标准库；托盘另需 `pip install pystray pillow`）。
2. （可选）`disable-vendor-autostart.bat`：把官方装备箱的 HKLM Run 项删掉，备份在同目录 `backup\`。
   **不会动 `Brb02Service`**——散热器的风扇/温度服务要留着。
3. `task-install.bat`：注册提权计划任务 `BlksharkFan`，并删除旧的 HKCU Run 项，避免跑两份。
4. 看 `blkshark-fan.log`，应出现 `laptop EC: bound ACPI\PNP0C14\...`；如果写 `laptop EC unavailable`，说明没提权。

卸载：`task-install.bat remove`（恢复 Run 项、删除任务）。

## 托盘

```powershell
pip install pystray pillow
pythonw.exe blkshark-tray.py
```

图标含义：绿色 = 安静；琥珀 = 开始有声音（3150–3800）；红色 = 高转或故障；
灰色 `--` = 控制器在但散热器没插；灰色 `OFF` = 手动关闭（存在 `blkshark-fan.off`）；红色 `!` = 控制器掉了。

状态判定读的是 `blkshark-fan.status.json` 的**更新时间**，不是进程探测——控制器是提权的，普通进程探测会因权限误报。

## 共振扫描

```bat
resonance-sweep.bat
```

它会先停任务并写 `blkshark-fan.off`，然后从低到高逐个转速问你 `y/n/s/q`。
把回答 "y" 的转速区间记下来，在 `blkshark-fan.py` 里避开即可（当前曲线已经避开了约 25% 的共振带）。

## 安全边界

- **只发 `SetCoolingConfig`**（风扇模式 + 转速），从不发固件命令；
- `uniwill_ec.py` **只读** EC，写操作（0x0000）没有实现；
- 任何异常/Ctrl-C 都会把风扇留在安全转速；
- `--dry-run` 只算不发，`--seconds N` 跑 N 秒退出，便于调试；
- 停止开关是文件 `blkshark-fan.off`，删掉即恢复。

## 已知限制

- 仅 Windows；EC 读取需要管理员（任务已设 Highest）。
- HID 设备被官方 App 独占时控制器会连不上，日志会写 `cooler absent` 并每 10s 重试。
- 托盘依赖 `pystray`/`Pillow`，不装也能只用控制器。
