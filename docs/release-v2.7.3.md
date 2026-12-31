# Mokuku v2.7.3

修复「切窗不迷路！」在快速连按 `⌘+Tab`（win-tab）时偶发无响应、切回自己或焦点被旧操作反抢的问题。

## 修复内容

- 按代次隔离事件钩子会话：`OptionTabEventTap` 改为按 `generation` 管理 `setPanelState`，避免上一次切窗收尾时清空下一次快按的按键状态，导致松开 `⌘` 事件被丢弃；并补齐孤儿会话超时重置与被拦截 `Tab` 按键的 `keyUp` 配对吞吐。
- 新会话强制清理残留手势：`handleTriggerTab` 收到新代次时主动取消旧延时任务、隐藏残留面板并重置 `SwitcherGestureMachine`，确保轻按秒切不会误落入步进分支。
- 修复浏览器标签页切回竞态：增加 `BrowserTabBridge` 乐观活跃标签标记与 `activationEpoch` 校验，切窗保护期延长至 `0.45s` 并隔离并发刷新，防止滞后缓存覆盖刚切换的标签与 MRU 顺位；多标签页时不再因滞后缓存跳过 `activateTab`。
- 激活确认与异步脚本引入取消令牌：`WindowAXController` 与 `BrowserTabBridge` 使用单调递增 `activationToken`，快速连切 `A → B → A` 时旧的 `35ms`/`100ms` 确认与过期 AppleScript 自动作废，不再把焦点拉回旧窗口。
- 优化焦点采样与兜底归位：焦点采样独立至 `.userInteractive` 队列，切窗时无条件记录离开项 MRU；当前前台窗口或浏览器 URL 未命中缓存时按 `activeAppBundleID` 兜底置顶，避免快按误切到自身。
- 事件钩子自愈与唤醒检查：系统唤醒、屏幕唤醒、会话激活及定时巡检时调用 `eventTap.ensureActive()`，并在 `tapDisabled` 时主动释放卡死代次。

## 验证

- 新增 `switcher tap session races`、`switcher fallback current pinning and selection` 核心单测，以及宿主检查中的快按竞态往返验证。
