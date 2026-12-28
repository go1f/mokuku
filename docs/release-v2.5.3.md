# Mokuku 2.5.3（Build 78）

## 修复

- **彻底修复浏览器标签页切不过去**：
  - 根因：Microsoft Edge / Google Chrome 官方 AppleScript 词典中 `window.id` 为 `text` 类型（且 Chrome ID 可能超过 AppleScript 30 位有符号整数上限，如 `1614154925`）。旧脚本使用 `(id of w) is \(windowID)` 做字符串与整数比较，恒为 `false`，导致从未命中目标窗口或切换标签页。
  - 修复：统一改为字符串比对 `((id of w) as text) is "\(windowID)"`，并加入 URL 索引防漂移定位、跨窗口 URL 兜底、取消最小化（`minimized` / `miniaturized`）、正确转义引号/反斜杠与切后 150ms 状态刷新。
- **修复多窗口浏览器 AX 精准置顶**：新增 `WindowAXController.activateBrowserWindowReliably`，依据 AppleScript 返回的目标窗口标题匹配对应的 `AXUIElement` 后再置顶并交出键盘焦点，确保切到的是目标标签所在的那个浏览器窗口。
- **隔离自检埋点存储**：在 `CompanionHostChecks` 中隔离 `UsageTracker.testStorageURL`，避免运行自检时向用户真实 `usage-counts.json` 写入测试记录。
