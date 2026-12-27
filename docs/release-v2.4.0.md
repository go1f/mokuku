# Mokuku（墨咕）V2.4.0 发布说明

**版本**：`2.4.0`（Build `74`）  
**核心主题**：完成 **宿主共享感知层解耦重构**（坐姿插件不再独占摄像头）并推出纯粹给 AI 读的静默长期记忆底座 **「录己（Chronicle）」** + 只读 CLI **`mokuku-chronicle`**。

---

## 本版重点更新

### 1. 宿主共享感知层解耦重构（`Sources/Mokuku/Sensors/`）
彻底消除原先 `DiagnosticModel` 独占摄像头与多插件各自监听休眠/窗口的架构耦合：
- **`SystemLifecycleService`**：统一监听系统休眠、亮屏、会话切换与锁屏/解锁，提供单一空闲时钟。
- **`VisionSensorService`**：下沉唯一 `AVCaptureSession` 与 CV 推理管线，支持按引用计数合并多消费者需求（`mediaPipe` 优先、频率取最大值、功能位取并集）；当全部消费者释放时立刻释放摄像头绿灯。同时新增环境亮度抽样（`ambientLuma`）与按需低分辨率 HEIC 关键帧抓拍（640×360，绝不常驻缓存像素）。
- **`WorkspaceSensorService`**：共享唯一 `AXObserver` 后台线程，供 `Thread` 与 `Chronicle` 同时订阅。
- **`ChronicleBus`**：跨插件统一事件发射总线。
- **`DiagnosticModel` 瘦身**：移除直持 `CameraController` 与重复系统监听，111 项 `PostureCoreChecks` 零回归。

### 2. 全新内置静默插件「录己（Chronicle）」
- **纯粹给 AI 读的静默底座**：零主界面、零监控仪表盘、零焦虑报表。
- **原生 SQLite3 + FTS5**（`~/Library/Application Support/Mokuku/chronicle.db`，WAL 模式，`0o600` 权限）：归档 `body`（30 秒聚合生理特征：在座比、头偏/肩倾中位数、环境亮度、应变秒数）、`attention`（共享窗口与任务事件）和 `lifecycle`（休眠/锁屏/回座/疲态共振）。
- **低分辨率 HEIC 关键帧**（`chronicle-blobs/YYYY-MM-DD/kf-*.heic`，640×360，`0o600`）：支持定时基线抓拍（默认 5 分钟）与关键事件抓拍（离座归来 / 应变上升沿 / 30 分钟专注断点，含 45 秒冷却），支持滚动保留天数清理。
- **安全底线**：复用敏感词熔断，未授权且无用户许可时绝不后台静默弹摄像头权限窗。

### 3. AI 只读 CLI 出口：`mokuku-chronicle`
随 `Mokuku.app` 与 Homebrew Cask（`go1f/tap/mokuku`）一同安装到 `PATH`：

```bash
mokuku-chronicle stats --json
mokuku-chronicle timeline --date 2026-12-27 --json
mokuku-chronicle query "飞书" --days 7 --json
mokuku-chronicle keyframes --json
mokuku-chronicle export --days 7 --format markdown
```

### 4. 其他优化
- 消除 `ThreadMemoryStore.init` 在 Swift 6 模式下调用 actor-isolated `persist()` 的编译警告。
