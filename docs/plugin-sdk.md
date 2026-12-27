# Mokuku 插件开发指南（Plug-and-Play SDK v1）

Mokuku（墨咕）自 **V2.5.0** 起将宿主传感能力与插件注册彻底解耦，提供两种零耦合、即插即用的扩展方式：

1. **内置编译插件（`MokukuPluginModule`）**：只需新增一个插件目录和子类，**无需改动 `MokukuApp.swift`、`CompanionHost.swift` 或 `Extensions.swift`**。
2. **运行时外部插件（`*.mokukuplugin`）**：放进 `~/Library/Application Support/Mokuku/Plugins/`，在设置页点「扫描本地插件」即可发现并启用，**无需重编译 Mokuku**。

---

## 一、宿主统一服务（`ExtensionContext.services`）

所有插件通过 `ExtensionContext` 按需取用共享服务（引用计数启停，零重复采集线程）：

| 服务 | 属性 | 用途 |
|---|---|---|
| `CompanionPresenceHub` | `context.presence` | 跨插件在座/专注/疲态共鸣 |
| `SystemLifecycleService` | `context.lifecycle` | 统一休眠/唤醒/锁屏与空闲时长 |
| `VisionSensorService` | `context.vision` | 唯一 `AVCaptureSession` 与关键帧抓拍 |
| `WorkspaceSensorService` | `context.workspace` | 唯一 `AXObserver` 窗口与飞书事件流 |
| `ClipboardSensorService` | `context.clipboard` | 唯一 `NSPasteboard` 监听器与隐藏条目识别 |
| `InputSensorService` | `context.input` | 被动 `.listenOnly` 键鼠节奏与 IME 上屏流 |
| `GlobalHotkeyCenter` | `context.hotkeys` | 宿主全局快捷键注册与冲突检测 |
| `ChronicleBus` | `context.chronicleBus` | 任意插件向「录己」发送结构化记忆事件 |

> `CompanionStage` 支持多插件并发订阅（`setVisibilityObserver(id:)`、`setContextMenuProvider(id:)`、`setHUDInterruptedObserver(id:)`），不会互相覆盖。

---

## 二、内置编译插件（零修改宿主）

在 `Sources/Mokuku/<YourPlugin>/` 中新增一个 `MokukuPluginModule` 子类（注意带 `@objc(...)` 名称）：

```swift
@objc(MokukuDemoPluginModule)
@MainActor
final class DemoPluginModule: MokukuPluginModule {
    override class var sortOrder: Int { 80 }

    override class func makeRegistration() -> ExtensionRegistration {
        ExtensionRegistration(
            id: "demo",
            title: "示例插件",
            detail: "一句简介",
            symbol: "sparkles",
            builtIn: true
        ) { context in
            context.chronicleBus.emit(ChronicleIncomingEvent(
                domain: "custom", kind: "started", appName: "Demo", title: "已启动"
            ))
            return ActiveExtension(
                configuration: { AnyView(Text("设置页")) },
                stop: {}
            )
        }
    }
}
```

宿主启动时由 `PluginRegistry.discoverAllRegistrations()` 通过 ObjC 运行时自动扫描挂载，按 `(sortOrder, id)` 排序。

---

## 三、运行时外部插件（`*.mokukuplugin`）

在 `~/Library/Application Support/Mokuku/Plugins/hello.mokukuplugin/` 中放置：

### `manifest.json`

```json
{
  "apiVersion": 1,
  "id": "demo.hello",
  "title": "Hello 插件",
  "detail": "点击菜单发送气泡与记忆事件",
  "symbol": "bolt.fill",
  "menuItems": [
    { "title": "打个招呼", "command": "run.sh", "showBubble": true }
  ],
  "daemon": {
    "command": "daemon.sh"
  }
}
```

### NDJSON 输出协议

脚本或 `daemon` 每行输出一条 JSON（也支持直接输出纯文本触发气泡）：

```json
{"bubble": "完成一次构建！", "chronicle": {"domain": "custom", "kind": "build_done", "title": "Mokuku 构建完成", "durationSeconds": 12}}
```

### 安全边界

- `id` 必须匹配 `^[a-z0-9][a-z0-9._-]{0,63}$`。
- 相对路径命令必须严格解析在插件目录内，拒绝 `..` 目录穿越。
- 新发现的外部插件默认**未启用**，需用户在「设置 → 拓展」中手动开启。

---

## 四、单插件独立热更新（无需主程序发版）

外部 `*.mokukuplugin` 在 `manifest.json` 中声明 `version` 与 `updateFeedURL` 即可实现**单插件原地热更新**：

```json
{
  "apiVersion": 1,
  "id": "demo.hello",
  "version": "1.0.0",
  "updateFeedURL": "https://example.com/demo-hello/feed.json"
}
```

`feed.json` 返回：

```json
{
  "version": "1.1.0",
  "downloadURL": "https://example.com/demo-hello-1.1.0.zip",
  "sha256": "<64 位小写 SHA256>",
  "notes": "修复问题"
}
```

Mokuku 在「设置 → 拓展」检测到新版本后，会在该插件旁显示 **`更新 v1.1.0`** 小按钮；点击后自动完成下载、SHA256 校验、隔离解压、原子替换（失败自动回滚）与热重载，全程无需重装或重启 Mokuku 主程序。
