# 串流隐私模式 · 实现说明与踩坑记录

> 2026-11-22 整理。目标：**串流时电脑屏幕别人看不见，手机/平板能看到画面**。

## 一、当前实现

```
文件：..\stream-privacy\stream-guard.ps1
任务：DSH-StreamGuard（登录自启，普通权限，隐藏窗口）

串流开始 → 记录亮度 → DisplaySwitch /internal（只剩内屏）→ 内屏亮度 = DIM_LEVEL(0)
串流结束 → 120 秒宽限（期间手机在线则每 60 秒续期，最多 4 小时）
         → 亮度恢复 → DisplaySwitch /external（只剩外接屏）
```

参数（脚本顶部）：

| 参数 | 当前值 | 说明 |
|---|---|---|
| `DIM_LEVEL` | 0 | 串流时内屏亮度 |
| `GRACE_SECONDS` | 120 | 断流后保持隐私的秒数 |
| `PRESENCE_EXTEND` | `$true` | 手机能 ping 通就继续续期 |
| `PRESENCE_CAP_MIN` | 240 | 续期硬上限（分钟） |
| `HEARTBEAT_MIN` | 5 | 心跳日志间隔（分钟） |
| 轮询 | 4 秒 | 用 `Get-NetTCPConnection` + 日志时间戳判定 |

## 二、状态检测：试过四种，只有一种可靠

| 方法 | 结果 | 原因 |
|---|---|---|
| TCP 端口有 Established | ❌ | 串流时 Moonlight **不保留控制 TCP**，只有 UDP |
| 进程 IO 增量（`Win32_Process`） | ❌ | 计数器**不含网络流量**，串流时实测 4 秒增量 0 KB |
| 读 sunshine.log 的行号窗口 | ❌ | 日志持续增长导致窗口滑动 → 判定每秒抖动 |
| **读 sunshine.log 的时间戳** | ✅ | 比较最后 `CLIENT CONNECTED` 与 `CLIENT DISCONNECTED` 的时间 |

注意：Sunshine **没有 PAUSE 事件**。暂停后客户端停止 ping，`ping_timeout` 到期即写 `CLIENT DISCONNECTED`——所以「暂停」和「关闭」在协议层无法区分，只能靠**宽限期 + 客户端在线**推断。

## 三、让屏幕「看不见」：试过七种，只有亮度勉强可用

| 方案 | 结果 | 备注 |
|---|---|---|
| 亮度 = 0（WMI） | ⚠️ 部分 | **背光最低档仍有微光，能看清内容** |
| gamma 压黑 | ❌ | AMD 驱动只接受 0.5 倍亮度，0.25 及更低全部被拒 |
| `SC_MONITORPOWER` 关屏 | ❌ | **笔记本会进睡眠，串流中断**（别再用） |
| DDC 亮度 0x10 = 0 | ❌ | 显示器**接受命令但视觉上只暗一点点** |
| DDC 电源 0xD6 = 4/5 | ❌ | 命令返回成功，但回读仍是 1，**显示器静默忽略** |
| PnP 禁用物理屏 | ❌ | 串流会失去采集源；且反复操作会让显示栈僵死（枚举 OK 但不出图） |
| VDD 虚拟屏 + Sunshine 捕获它 | ❌ | 多块 800×600 竞争者抢主屏，驱动拒绝 API 纠正 |

**结论**：这台机器上，软件层面无法让屏幕真正全黑。**物理遮盖是唯一 100% 有效方式。**

## 四、救援机制

```
文件：..\rescue\esc-watch.ps1（监听）+ rescue.ps1（救援）
任务：DSH-EscRescue（登录自启，普通权限）
触发：ESC 连按 3 次（1.5 秒内，GetAsyncKeyState 轮询，不抢键）
动作：亮度 → 40 → DisplaySwitch /external → 解除 Voicemeeter A1 静音
原则：**只加不减**，永不启用「禁用显示器」这类减法操作
```

串流中按 ESC = **强制退出隐私并中止串流**（用户确认的行为）。

## 五、加固项

- 三个脚本都有**命名 Mutex**，重复启动的第二个直接退出
- `stream-guard` 用**增量读日志**（记录 `$logPos`），不再每轮重读整个文件
- 循环体 try/catch + 5 分钟心跳，死循环能在日志里看出来
- 日志超过 256 KB 自动轮转
- 实测开销：**CPU 0.42% 单核 / 工作集 162 MB**（PowerShell 运行时固定开销，不随时间增长）

## 六、已知短板

1. **内屏无法真正全黑**——物理限制，见第三节
2. `sunshine.log` 由 Sunshine 自己写，**不轮转**，会一直增长（守护只读增量，性能无影响；涨太大时可重启 Sunshine 服务清理）
3. 主屏归属无法用 API 指定（`ChangeDisplaySettingsEx` 返回 -1、`SetDisplayConfig` 返回 87），只能靠 `/internal`、`/external` 间接控制
