# Mokuku 2.6.0

收敛工具插件边界、修复冷启动与误报，并打通 Chronicle 每日切片消费闭环：

- **工具插件封板 · 切窗体验收口**：浏览态浏览器标签页上限设为最近 3 个（打字搜索仍查全量）；应用图标由 24px 放大至 40px 并启用图标缓存；Mokuku 自身标准窗口（设置、坐姿监测）纳入 `⌘+Tab` 且支持最小化/切回。
- **默认开机自启**：基于 `SMAppService.mainApp` 新增 `LaunchAtLoginManager`，首次安装于 `/Applications/` 时默认开启，设置「伙伴 → 应用」提供独立开关，关闭后永久尊重用户选择。
- **清空新安装默认模型配置**：移除预填的个人网关地址、模型名称与硬编码预设按钮，默认空白且仅本机规则离线运行。
- **彻底封死「活动监视器 / 内存占用高」误报**：扩展系统告警关键词并在 `MokukuThread`、`SemanticWorker`、`ContextEngine` 与气泡出口建立四层硬拦截，杜绝扫一眼活动监视器触发弹窗或 LLM 幻觉改写。
- **星轨设置界面减法**：将低频「今日注意力」、记忆规则、体验计划与诊断统一折叠至「高级：注意力统计、记忆与诊断」，主设置页回归克制。
- **偷记小本本（Chronicle）L5 产出与每日切片闭环**：新增后台只读 `ExternalOutputCollector`（Git 提交与本地 AI 会话，严格跳过密钥与附件并脱敏）；生成 ≤ 2.4KB 每日 Markdown 切片（含重点输入/剪贴板摘录），自动写入 `chronicle-digests/YYYY-MM-DD.md` 与固定入口 `latest.md`（`0o600`），并新增 `mokuku-chronicle digest` 子命令。

> 仅提供 DMG 安装包（不含 ZIP），自动更新清单已同步指向 `Mokuku-2.6.0-macOS-arm64.dmg`。
