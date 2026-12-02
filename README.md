# ChromiumGPUFix

一个轻量级原生 macOS SwiftUI 菜单栏工具，用于应对 macOS 下切换屏幕分辨率 / 刷新率后，Chrome 及 Electron（Chromium 内核）应用出现 **界面冻结但窗口和交互仍可响应** 的问题。

## 原理

当 macOS 切换分辨率或显示模式后，Chromium / Electron 的 GPU 子进程（`--type=gpu-process`）中的 `CVDisplayLink` / `VizCompositorThread` 可能与新的 `WindowServer` 显示表面失步，导致画面停留在最后一帧。

本工具通过：
1. 监听系统显示配置变化（`CGDisplayRegisterReconfigurationCallback` + `NSApplication.didChangeScreenParametersNotification`）；
2. 扫描本机全部 `--type=gpu-process` 进程并解析所属应用与图标；
3. 标记在最近一次分辨率变更前启动的 GPU 进程为「疑似卡住」；
4. 仅向选定或全部 GPU 子进程发送 `SIGTERM`，触发 Chromium 自动重建 GPU 进程，**无需关闭应用，不丢失任何标签页或工作状态**。

## 构建与运行

需要 macOS 14+ 与 Xcode Command Line Tools（`swiftc`）：

```bash
chmod +x build.sh
./build.sh
open ChromiumGPUFix.app
```

可以将生成的 `ChromiumGPUFix.app` 拖入 `/Applications`，并添加到“系统设置 → 通用 → 登录项”随系统自启。
