# Mokuku 2.5.0

本版本完成 **即插即用插件架构升级**、合入隔壁分支的 **「窗口与速切」与「剪贴板」内置插件**、新增 **隐藏/收纳态不弹大星轨** 交互保护，并正式落地 **V2.5.0 L3 全量脱敏输入采集**。

## 1. 插件架构升级（真正即插即用）

- **`HostServices` 统一服务容器**：集中管理 `presence`、`lifecycle`、`vision`、`workspace`、`clipboard`、`input`、`hotkeys` 与 `chronicleBus`。
- **`MokukuPluginModule` 自动发现**：内置插件只需定义一个 `@objc(...)` 子类，`PluginRegistry` 在启动时通过 ObjC 运行时自动扫描挂载，不再硬编码修改 `MokukuApp.swift`。
- **运行时外部插件加载器（`*.mokukuplugin`）**：将插件放入 `~/Library/Application Support/Mokuku/Plugins/`，即可在「设置 → 拓展 → 本地即插即用插件」中热扫描并启用（支持菜单动作、可选守护进程与 NDJSON 气泡/记忆协议）。详见 `docs/plugin-sdk.md`。
- **多订阅者 `CompanionStage`**：支持多个插件并发监听伙伴显隐、右键菜单与拖拽中断，互不覆盖。

## 2. 合入内置插件：「窗口与速切」与「剪贴板」

- **窗口与速切（`window-workspace`）**：四向比例循环缩放、跨屏投递、高频应用一键切换与 `⌥Tab` 窗口/Chrome 标签页 MRU 速切，已接入宿主 `GlobalHotkeyCenter` 与 `ChronicleBus`。
- **剪贴板（`clipboard-history`）**：复用宿主共享 `ClipboardSensorService`（不再独立轮询剪贴板），默认开启跳过密码管理器隐藏条目（`ConcealedType`），磁盘文件收紧为 `0o600` 权限，粘贴时自动写入 `ChronicleBus`。

## 3. 隐藏/边缘收纳态交互保护

- 当 Mokuku 被用户隐藏或收纳到屏幕边缘时，**不再主动弹出大半径「刚才干嘛来着？」注意力星轨**。
- 用户彻底隐藏时保持完全静默；收纳在屏边时仅在长等待或保护性打断后，由 `HiddenBubbleGate` 节流偶尔冒出一条 5 秒自动消散的手绘漫画对话框。

## 4. V2.5.0 L3 全量输入采集（默认脱敏护栏）

- **`SecretRedactor`**：默认自动识别并脱敏 API Key（OpenAI / Anthropic / AWS / Google）、GitHub Token、Slack/Lark Token、JWT、PEM 私钥与授权头。
- **`InputSensorService`**：使用被动 `.listenOnly` + `.tailAppendEventTap` 采集语句组句（含中文 IME 的 AX 上屏增量替换）与 30 秒输入节奏聚合；`IsSecureEventInputEnabled()` 开启时绝不读取键码或字符，仅记录拦截次数。
- **剪贴板全量与本地 Vision OCR**：归档脱敏剪贴板文本、文件引用与图片尺寸，支持对截图执行本地 `VNRecognizeTextRequest`（中英）识别并纳入 FTS5 全文检索；同时关联 `⌘V` 粘贴目标窗口。
- **`mokuku-chronicle` CLI**：新增 `timeline --domain input` 说明，可随时由本地 AI Agent 只读检索输入与剪贴板上下文。
