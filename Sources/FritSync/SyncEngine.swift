import Foundation
import FritCore
#if canImport(Combine)
import Combine
#endif

/// 每个实例管理一个文档。App 提供自己的本机内容，负责把启用状态保存在设置中。
@MainActor
public final class SyncEngine<Content: SyncContent> {
    public typealias Document = SyncDocument<Content>
    public typealias Configuration = SyncConfiguration<Content>
    public enum Choice: Sendable { case useCloud, useLocal, merge }
    public enum Status: Equatable, Sendable {
        case off, unavailable, syncing, awaitingChoice
        case synced(Date, String)
        case error(String)
    }

    #if canImport(Combine)
    @Published public private(set) var enabled = false
    @Published public private(set) var pending: Document?
    @Published public private(set) var status: Status = .off
    #else
    public private(set) var enabled = false
    public private(set) var pending: Document?
    public private(set) var status: Status = .off
    #endif
    public private(set) var location: SyncLocation?
    public private(set) var lastSynced: Content?

    private let configuration: Configuration
    private let current: () -> Content
    private let applyRemote: (Content) -> Void
    private let onEnabledChanged: (Bool) -> Void
    private var request: SyncChoiceRequired<Content>?
    private var file: CloudFile<Content>?
    private var watcher: SyncWatcher?
    private var delayedWrite: Task<Void, Never>?
    private var delayedRead: Task<Void, Never>?
    private var active: Task<Void, Never>?
    private var session: UInt64 = 0
    private var refreshRequested = false
    private var isApplying = false
    private var invalidBaseline = false
    private var baselineKey: String { configuration.defaultsKeyPrefix + "lastSynced" }

    public init(configuration: Configuration, current: @escaping () -> Content,
                applyRemote: @escaping (Content) -> Void, onEnabledChanged: @escaping (Bool) -> Void = { _ in }) {
        self.configuration = configuration
        self.current = current
        self.applyRemote = applyRemote
        self.onEnabledChanged = onEnabledChanged
    }

    /// 恢复已有会话。没有可用基线时重新走首次选择，损坏的基线不能当作新安装。
    public func start(enabled: Bool) async {
        guard !Task.isCancelled else { return }
        invalidate()
        self.enabled = enabled
        guard enabled else { return }
        do {
            if let saved = configuration.defaults.object(forKey: baselineKey) {
                guard let data = saved as? Data else { throw SyncEngineError.invalidBaseline }
                lastSynced = try JSONDecoder().decode(Content.self, from: data)
            }
            await run()
        } catch {
            invalidBaseline = true
            status = .error(error.localizedDescription)
        }
    }

    /// 首次开启：有待选文档时，只有用户确认后才真正启用。
    public func enable() async {
        guard !Task.isCancelled, !enabled, pending == nil, active == nil else { return }
        invalidate()
        await run()
    }

    public func resolve(_ choice: Choice) async {
        guard !Task.isCancelled, let request, active == nil else { return }
        self.request = nil
        pending = nil
        await run(confirmation: (request, choice))
    }

    public func cancelEnable() {
        guard !enabled else { return }
        invalidate()
    }

    public func disable() {
        let notify = enabled
        invalidate()
        enabled = false
        configuration.defaults.removeObject(forKey: baselineKey)
        if notify { onEnabledChanged(false) }
    }

    public func localChanged() {
        guard enabled, !isApplying, pending == nil, !invalidBaseline else { return }
        if active != nil {
            refreshRequested = true
            return
        }
        delayedWrite?.cancel()
        let id = session
        delayedWrite = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard let self, self.session == id else { return }
            self.delayedWrite = nil
            await self.syncNow()
        }
    }

    public func panelWillOpen() {
        guard enabled, pending == nil, delayedRead == nil else { return }
        let id = session
        delayedRead = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            guard let self, self.session == id else { return }
            self.delayedRead = nil
            await self.syncNow()
        }
    }

    public func syncNow() async {
        guard !Task.isCancelled, !invalidBaseline, enabled, pending == nil else { return }
        await run()
    }

    /// App 在终止前 await。false 表示有未处理的冲突、不可用的位置或未提交的修改。
    @discardableResult
    public func flushBeforeQuit() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard enabled else { return pending == nil && active == nil }
        let id = session
        delayedWrite?.cancel()
        delayedRead?.cancel()
        delayedRead = nil
        await syncNow()
        guard !Task.isCancelled, id == session, case .synced = status else { return false }
        return pending == nil && current() == lastSynced
    }

    public func backupData() throws -> Data {
        let content = current()
        let data = try Document(updatedAt: Date(), device: configuration.deviceName(), content: content).encoded()
        try checkSize(data)
        guard try Document.decode(data).content == content else { throw CloudFileError.lossyContent }
        return data
    }

    public func importBackup(_ data: Data, replace: Bool) throws {
        try checkSize(data)
        let value = try Document.decode(data, unknownDevice: configuration.unknownDevice)
        importBackup(value.content, replace: replace)
    }

    public func importBackup(_ content: Content, replace: Bool) {
        let result = replace ? content : current().merging(cloud: content)
        guard result != current() else { return }
        apply(result)
        localChanged()
    }

    private func checkSize(_ data: Data) throws {
        guard data.count <= configuration.maxDocumentBytes else {
            throw CloudFileError.documentTooLarge(configuration.maxDocumentBytes)
        }
    }

    private func invalidate() {
        session &+= 1
        active?.cancel()
        delayedWrite?.cancel()
        delayedRead?.cancel()
        active = nil
        delayedWrite = nil
        delayedRead = nil
        watcher = nil
        file = nil
        location = nil
        lastSynced = nil
        request = nil
        pending = nil
        refreshRequested = false
        invalidBaseline = false
        status = .off
    }

    private func apply(_ value: Content) {
        isApplying = true
        defer { isApplying = false }
        applyRemote(value)
    }

    private func prepare(in id: UInt64) async throws -> CloudFile<Content> {
        if let file { return file }
        let resolved = try await configuration.location()
        try Task.checkCancellation()
        guard session == id, let url = resolved.fileURL(named: configuration.fileName) else {
            throw SyncEngineError.invalidConfiguration
        }
        let storage = try CloudFile<Content>(at: url, maxDocumentBytes: configuration.maxDocumentBytes,
                                             unknownDevice: configuration.unknownDevice)
        location = resolved
        if enabled { watchIfNeeded(in: id) }
        if !enabled, case .drive(let folder) = resolved {
            let root = folder.deletingLastPathComponent()
            let sources = configuration.legacyDriveFolders.map {
                root.appendingPathComponent($0, isDirectory: true).appendingPathComponent(configuration.fileName)
            }
            try await storage.migrateLegacyFolders(from: sources)
        }
        try Task.checkCancellation()
        guard session == id else { throw CancellationError() }
        file = storage
        return storage
    }

    private func watchIfNeeded(in id: UInt64) {
        guard watcher == nil, configuration.watchesChanges, let location else { return }
        watcher = SyncWatcher(folder: location.folderURL) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.session == id else { return }
                self.panelWillOpen()
            }
        }
    }

    /// 通知和本机编辑只合并请求，不打断已提交的写操作。旧会话的返回值不能更新新会话。
    private func run(confirmation: (SyncChoiceRequired<Content>, Choice)? = nil) async {
        if let active {
            refreshRequested = true
            await active.value
            return
        }
        let id = session
        let task = Task { @MainActor [weak self] in
            guard let self, self.session == id else { return }
            defer { if self.session == id { self.active = nil } }
            var choice = confirmation
            repeat {
                self.refreshRequested = false
                self.status = .syncing
                do {
                    let storage = try await self.prepare(in: id)
                    try Task.checkCancellation()
                    let proposed = Document(updatedAt: Date(), device: self.configuration.deviceName(), content: self.current())
                    let decision = SyncDecision(proposed: proposed, confirmation: choice,
                                                allowCreation: !self.enabled, resolveVersions: self.configuration.resolveVersions)
                    choice = nil
                    let saved = try await storage.reconcileVersions(base: self.lastSynced) { base, remote, versions in
                        try decision.resolve(base: base, current: remote, conflicts: versions)
                    }
                    guard self.session == id, let saved else { return }
                    try self.accept(saved, proposed: proposed, in: id)
                } catch {
                    guard self.session == id else { return }
                    if let request = error as? SyncChoiceRequired<Content> {
                        self.request = request
                        self.pending = request.remote
                        self.status = .awaitingChoice
                    } else if (error as? SyncEngineError) == .unavailable {
                        self.status = .unavailable
                    } else {
                        self.status = .error(error.localizedDescription)
                    }
                    return
                }
            } while self.session == id && self.enabled && self.refreshRequested
        }
        active = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
    }

    private func accept(_ saved: Document, proposed: Document, in id: UInt64) throws {
        let latest = current()
        let result: Content
        if latest == proposed.content || latest == saved.content {
            result = saved.content
        } else if saved.content == proposed.content {
            result = latest
        } else {
            // 写入期间本机又有编辑，必须以写前快照合并，不能用旧的本机或远端值覆盖它。
            guard let merged = latest.reconcile(remote: saved.content, base: proposed.content) else {
                throw SyncChoiceRequired(local: latest, remote: saved, current: saved, conflicts: [])
            }
            result = merged
        }
        let baseline = lastSynced == saved.content ? nil : try JSONEncoder().encode(saved.content)
        if let baseline, try JSONDecoder().decode(Content.self, from: baseline) != saved.content {
            throw CloudFileError.lossyContent
        }
        if result != latest { apply(result) }
        guard session == id else { return }
        guard current() == result else { throw SyncEngineError.invalidBaseline }
        lastSynced = saved.content
        if let baseline { configuration.defaults.set(baseline, forKey: baselineKey) }
        if !enabled {
            enabled = true
            onEnabledChanged(true)
        }
        guard session == id else { return }
        watchIfNeeded(in: id)
        status = .synced(saved.updatedAt, saved.device)
        if result != saved.content { refreshRequested = true }
    }
}

#if canImport(Combine)
extension SyncEngine: ObservableObject {}
#endif
