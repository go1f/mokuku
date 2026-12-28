# Mokuku 2.5.5（Build 80）

## 性能与手感优化（含 2.5.4 全部改动）

- **盲按 `⌘ Tab` 秒切零阻塞**：全机窗口枚举改为后台并发快照缓存（`concurrentPerform` 并行扫描），缓存 `AXUIElement` 直达聚焦；盲按会话态与 SwiftUI 展示态彻底解耦，120ms 缓冲期内零 `@Published` 更新、零后台刷新。
- **双队列隔离 + AppleScript 预热 + 乐观置顶**：`BrowserTabBridge` 拆分为 `activateQueue`（`.userInteractive`）与 `refreshQueue`（`.utility`），切浏览器标签页立即乐观置顶并异步精确切换。

## 分发与自动更新切换为纯 DMG

- **仅打包与上传 DMG**：移除 ZIP 产物与上传，每次 Release 仅包含 4 个资产（`.dmg` / `.dmg.sha256` / `update.json` / `extensions.json`）。
- **应用内自动更新原生支持 DMG**：`UpdateManifest`、`UpdateDownload` 与 `AppUpdater.prepare` 原生支持只读静默挂载校验 `.dmg`（同时向下兼容旧版 `.zip` 清单）。Homebrew Tap 同步指向 `.dmg`。
- 提示：2.5.3 及更早版本的客户端只需通过本版 DMG 或 `brew upgrade --cask go1f/tap/mokuku` 升级一次，之后即可直接通过应用内自动更新接收 DMG。
