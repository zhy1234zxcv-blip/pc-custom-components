# 救援（rescue）· 设计原则

> 目标：串流/隐私模式把屏幕或声音搞坏时，用最少的操作把机器救回来，且**永不制造新的坏状态**。

## 触发

- `esc-watch.ps1` 全局轮询 ESC（`GetAsyncKeyState`，不抢键），默认 **长按 1.5 秒**触发（`$TRIGGER_MODE='hold'`）。
- 也支持旧的"1.5 秒内连按 3 次"模式（`$TRIGGER_MODE='tap3'`）。
- 触发后以管理员身份启动 `rescue.ps1`。

## rescue.ps1 做了什么

1. 亮度 → 40（串流可能把内屏压到 0，看起来像死机）
2. `pnputil /scan-devices`
3. 启用所有状态不是 OK 的物理显示器（**只 Enable，不 Disable**）
4. 如果仍有显示器报错，才重启显示适配器（NVIDIA/AMD）
5. `DisplaySwitch /external` 两次（让外接屏成为主屏的可靠方式）
6. 解除 Voicemeeter A1 静音、解除耳机端点静音
7. 给 `stream-guard.ps1` 写 `esc-override.flag`，让隐私守护在本次会话内保持安静

## 为什么"只加不减"

v1/v2 曾经在救援里禁用内屏，结果 `DisplaySwitch` 把输出切到虚拟显示器，用户彻底看不到画面。
从那以后规则是：**任何会导致"没有可用屏幕"的操作都不允许出现在救援路径里**。

## set-primary.ps1

按分辨率识别面板（外接 2048×1152 / 内屏 1707×1067），用 `ChangeDisplaySettingsEx` 把外接屏放到 0,0 并标记
`CDS_SET_PRIMARY`，另一块屏移到右侧，然后提交。没有禁用任何设备。
