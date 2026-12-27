# Mokuku 2.5.2（Build 77）

## 核心修复

- **修复浏览器自动化授权弹窗缺失**：在 `App/Entitlements.plist` 补齐 `com.apple.security.automation.apple-events` 权限。此前在 Hardened Runtime 下会被 TCC 直接拒绝对 Chrome / Edge / Safari 的 Apple Events 并导致 Mokuku 无法出现在「系统设置 → 自动化」列表中。
- **重做浏览器授权交互**：后台刷新改为静默预检（`askUserIfNeeded: false`），不再突兀弹框；点击「去授权」时直接触发原生系统确认框。若目标浏览器未运行，改为清晰的 `NSAlert` 引导「打开并授权」；仅在用户此前明确拒绝（`-1743`）时提示前往系统设置开启。
- **修复切窗置顶与焦点丢失**：在 `WindowAXController.focusWindow` / `toggleApp` 与浏览器标签跳转后统一执行可靠激活序列（取消最小化 → `yieldActivation` → `activateIgnoringOtherApps` → `kAXFrontmostAttribute` → `kAXMainAttribute` / `kAXFocusedAttribute` / `kAXRaiseAction` → 35ms 二次确认），解决目标窗口被旧窗口盖住、键盘焦点未切换的问题。
- **修复 Chrome 标签页融合与真正 MRU 顺序**：
  - `SwitcherMRUTracker.buildOrderedItems` 限制仅前台浏览器可标记 `isCurrent = true`，杜绝后台浏览器活跃标签页抢占首位；
  - `WorkspaceSwitcherController` 接入宿主共享 `WorkspaceSensorService`（实时 `AXObserver`），立即捕捉同应用多窗口切换与亚秒级切窗；
  - `WindowAXController.enumerateWindows` 优先按 `.optionOnScreenOnly` 赋予可见窗口真实 Z-order，`commitSelection` 补记离开项兜底时间戳并加入 150ms 过渡期保护，确保轻按 `⌘ Tab` 可在 A ↔ B 间稳定来回切换。

## 交互打磨与埋点

- **极简伙伴右键菜单**：移除 `MokukuThread` 注入的星轨/纠偏/演示项，右键小灰猫仅保留「打开设置…」；状态栏星轨子菜单精简为「展开/收起星轨」与「设置…」。
- **本机交互埋点（`0o600`）**：新增 `UsageTracker` 并接入菜单、右键、伙伴互动、切窗、分屏、剪贴板与设置页；支持通过 `mokuku-chronicle usage --json` 查看真实入口频次，零上传、零 PII。
- **独立键帽排版**：快捷键录制器与面板提示改为疏朗圆角键帽（`[ ⇧ ] [ ⌘ ] [ C ]`、`⌘ Tab`、`⌥ Tab`），告别拥挤符号。
- **设置页重构**：统一「拓展 → 插件」，去除工程黑话与长段说明，重排「切窗不迷路！」高频项到顶部，折叠「偷记小本本」与「刚才干嘛来着？」中的低频配置与命令行示例。
