# Mokuku 2.5.4（Build 79）

## 性能与手感优化

- **盲按 `⌘ Tab` 秒切零阻塞**：
  - 将全机窗口枚举改为后台并发快照缓存（`scanWindowsSnapshot` 使用 `concurrentPerform` 并行扫描常规应用，收紧 AX 超时，监听应用启停/激活/隐藏与窗口变化防抖更新），盲按时不再在主线程同步阻塞 `CGWindowList` 与 20+ 应用跨进程 AX IPC。
  - 缓存窗口的 `AXUIElement` 句柄，`focusWindow` 直接复用缓存句柄跳过二次 `kAXWindowsAttribute` 枚举。
  - 将盲按会话态（`sessionItems` / `sessionSelectedIndex`）与 SwiftUI 展示态彻底解耦，120ms 缓冲期内零 `@Published` 更新、零后台浏览器刷新。
- **双队列隔离 + AppleScript 预热 + 乐观置顶**：
  - `BrowserTabBridge` 拆分为 `activateQueue`（`.userInteractive`）与 `refreshQueue`（`.utility`），彻底杜绝后台刷新堵死切标签请求。
  - 启动时异步预热 AppleScript 运行时；切往浏览器标签页时先在主线程执行乐观置顶，同时走高优先级快道执行精准切标签，消除体感延迟。
- **激活优先与自检增强**：`commitSelection` 改为「先切窗 → 再更新 MRU → 最后异步记账与刷新」；补充盲按快路径离线断言。
