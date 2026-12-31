# 文件同步

## 文档与位置（0.6.0）

FritCore 只依赖 Foundation。构造文档和解析位置都不会触发读写或查询账号。

App 的内容类型实现 `FritCore.SyncContent`：`static format` 是支持的格式上限，`isEmptyForSync` 决定首次开启是否需要选择，`merging(cloud:)` 保留 App 自己的首次字段合并。`static contentKey` 默认 `content`；Proxi 的适配类型提供 `config` 即可保留原文件外形，不使用可变泛型静态全局键。静态 `format` 可以与内容已有的实例 `format` 字段共存。

```swift
let document = SyncDocument(updatedAt: now, device: deviceName, content: current)
let bytes = try document.encoded()
let restored = try SyncDocument<MyContent>.decode(bytes, unknownDevice: localizedUnknownDevice)
```

文档包含 `format/updatedAt/device` 和指定的内容键。外层未来格式先于日期/内容解码检查，直接 Codable 入口也不能绕过；编码时同样拒绝未来格式。缺失版本头固定当旧 format1，显式 null、零和负数报错，缺失日期是 `Date.distantPast`，缺失设备名使用调用者的 `unknownDevice`（默认空字符串）。标准方法保持旧 ISO8601 和稳定键排序，每次创建独立的编解码器。

Core 只知道外层格式。内层 `config.format`、未知字段/项目往返、业务模型的迁移与有效性必须由 Content 自己的解码适配保留；不能把默认 Codable 模型当成真实 App 的兼容迁移。测试中的 content/config 模型是合成夹具，不是用户导出。

`SyncRules.shouldApply(remote:local:lastSynced:)` 只在远端既不同于本机也不同于上次基线时应用；`shouldPush` 比较本机与基线；`needsChoice` 要求远端不同且非空。这里没有执行三方字段合并。`SyncDocument.newest` 只按时间、设备名选择，同时间同设备保留先出现者；不是 Stox 多版本冲突合并的替代品。

`SyncLocation.resolve(override:containerRoot:driveRoot:driveFolder:containerSubfolder:)` 保留覆盖目录、已解析容器、云盘的优先级。有容器权限但容器暂不可用时，调用者传 `driveRoot:nil`，不能悄悄写进第二处。文件夹/文件名拒绝绝对路径、空组件、`.`/`..` 和 NUL，根目录只接收 file URL；函数不判断位置是否真实可用。`fileURL(named:)` 默认 `sync.json`，Proxi 可用 `config.json`。

来源：`stox@5e54ee1` 的 `Sources/StoxCore/Sync.swift` 与 `SyncLocation.swift`；config 键对照 Proxi 既有 `SyncedConfig`。业务模型、未知项目、合并字段和本地化留在 App。


## 直接读写（0.7.0 起）

`FritSync` 的 `CloudFile<Content>` 接受文件 URL、最大文档字节数（默认 8 MiB）和未知设备文本。macOS 与 iOS 用系统文件协调。Linux 的临时目录测试只使用协作式父目录锁，无法模拟真实 iCloud。

```swift
let file = try CloudFile<MyContent>(at: fileURL)
let remote = try await file.read()
let saved = try await file.update(proposed, base: lastSynced) { base, proposed, current in
    // App提供自己的持续三方合并；current在写协调区内重新读取。
    try reconcile(base: base, proposed: proposed, current: current)
}
```

每实例独立串行Dispatch队列等待NSFileCoordinator，Swift协作线程/MainActor只等continuation；reconcile是后台同步Sendable回调，只处理值，不访问MainActor上的App状态。`read`只在不存在时返回nil；占位、格式、解码与协调错误继续抛出。`update`必须提供合并函数，在协调区内重新读当前文档、检查外层及Content自己的内层格式、执行合并、以相同Content解码器重新验证编码输出并原子写入；不会默认为“最新文档胜出”。有旧式`.文件名.icloud`或系统未下载状态时申请下载并报告notDownloaded，不能当不存在写入。读取至多上限+1字节用于拒绝过大输入；输出超过上限也不落盘。

普通 `update` 不枚举冲突版本。调用前已取消的操作不入队，已接纳的操作等实际 IO 完成。多版本同步请用下方的引擎或 `reconcileVersions`。

## SyncEngine（未发布）

App 在主执行器上持有每个文档的引擎，提供本机快照、应用远端内容和保存开关的回调。以下示例沿用上面的 `MyContent`，假设 App 的 `store` 持有能独立保存的设置和开关。

```swift
import FritCore
import FritSync

let config = SyncConfiguration<MyContent>(
    fileName: "config.json", driveFolderName: "Proxi",
    legacyDriveFolders: ["ProxySwitch"], environmentPrefix: "PROXI"
)
let engine = SyncEngine(configuration: config,
    current: { store.content },
    applyRemote: { store.content = $0 },
    onEnabledChanged: { store.syncEnabled = $0 })
await engine.start(enabled: store.syncEnabled)
```

- 首次开启调用 `await engine.enable()`。远端内容不同且非空时展示 `pending`。确认后调用 `await engine.resolve(.useCloud)`、`.useLocal` 或 `.merge`，取消调用 `cancelEnable()`。任一侧在等待时改变，都要重新核对待选内容。
- 本机改动调用 `localChanged()`，连续修改合并为一次延迟 1 秒的同步。面板打开调用 `panelWillOpen()`，手动刷新调用 `await syncNow()`。目录监听配合 30 秒轮询。App 退出前等 `await engine.flushBeforeQuit()` 返回，若为 false，保留本机改动并提示用户。文件协调可能等待，不能在主线程阻塞等待任务。
- `disable()` 清除该文档基线并取消尚未提交的操作。已经开始的原子写入无法撤销，旧会话的结果不会更新新会话。重新开启需要再次核对文件。恢复已启用的会话时，即使没有历史基线，云端文件缺失也会暂停同步，防止自动重建已删除的文件。恢复原文件或确认要用本机副本后关闭再开启。
- `try engine.backupData()` 导出当前文档，`try engine.importBackup(data, replace: false)` 按 App 的合并规则导入。传 true 表示替换。若已从其他入口验证过类型，可直接传内容值。编码再解码必须保留整个内容，例如旧 ISO8601 策略只能保留整秒，内容含高精度时间时需要 App 提供无损编码。

### 位置与基线

测试时把 `PROXI_SYNC_DIR` 设为独立目录的绝对路径。覆盖目录跳过真实容器、云盘和旧目录迁移。只在有相应授权时配置 `containerIdentifier`，容器不可用时不会回退到云盘。没有容器的 macOS App 可用云盘目录。iOS 需提供容器或自选位置。

仅在用户主动开启云盘同步时，从旧目录复制时间更新的文档并保留源文件。占位、未解决的版本、损坏或过新的格式都会阻止覆盖。默认按位置和文件名隔离 UserDefaults 基线。若用自定义 `defaultsKeyPrefix` 接续旧设置，需要保证不同文档的前缀唯一、旧基线能按 Content 的普通 JSON 解码。

### 三层冲突处理

1. 文件层在一次写协调里重读当前文档，收集未解决的 `NSFileVersion`。相同内容可取最新。内容不同时，由 App 配置 `resolveVersions` 接收同一基线和全部文档，当前文件若存在则排在末尾。没有策略或策略抛错时保留全部版本。提交前复查文件和版本集合，成功后只清理参与本次合并的版本。
2. 文档层用持久化的 `lastSynced` 区分本机修改、云端修改和双向修改。双向修改调用 `reconcile(remote:base:)`，返回 nil 时保留双方并等待用户确认。写入期间又有编辑时，以写入前的本机快照作基线再次核对。
3. 字段层由 App 实现。用户选择合并时使用 `merging(cloud:)`。版本和内容合并回调在后台同步执行，只能处理传入的值，不要读取主线程 UI。

引擎移植参考 Stox 的 SyncManager、CloudFile 与 Proxi 的 CloudSync、CloudFile 和 RenameTests。测试覆盖普通临时目录与注入版本。各 App 的接入、签名权限、真实 iCloud 跨设备冲突和旧版用户文件仍需分开验证。
