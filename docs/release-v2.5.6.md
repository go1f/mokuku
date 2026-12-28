# Mokuku 2.5.6

根治 `⌘+Tab` 切窗粘滞与输入法打字卡顿，彻底释放后台空闲 CPU：

- **修复隐藏态 `TimelineView` 60fps 空转**：`OrbitCanvasController` 收拢后卸载 `NSHostingView`，`SettingsWindowController` 关闭时释放 `contentView`，并将星尘与设置页呼吸动画调优至 30fps（线上实测空闲 CPU 约 57%–61%）。
- **双全局 `CGEventTap` 脱离主线程**：`OptionTabEventTap`（`.userInteractive`）与 `InputSensorService`（`.utility`）各自运行在独立后台 `CFRunLoop` 线程，鼠标/滚轮/点击在锁内批量聚合，不再堵塞全系统键盘或制造 `Task` 风暴。
- **消除按键与中文输入法上屏时的同步 AX IPC**：`InputSensorService` 复用宿主 `WorkspaceSensorService` 上下文并监听系统通知缓存输入法状态，中文 IME 差量采样移至后台串行队列并增加 `0.55s` 尾随防抖。
- **切窗与焦点采样全面异步化**：焦点窗口采样移至后台 `windowScanQueue`（轮询放宽至 `5s`），`WindowAXController` 主线程仅保留极速 AppKit 置前，跨进程 AX 查窗与置顶全部异步派发至 `.userInteractive` 专属队列并复用 `cachedAXByID`。

> 仅提供 DMG 安装包（不含 ZIP），自动更新清单已同步指向 `Mokuku-2.5.6-macOS-arm64.dmg`。
