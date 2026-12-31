import Foundation
import FritCore

public enum SyncEngineError: Error, Equatable, Sendable {
    case invalidConfiguration
    case unavailable
    case unresolvedVersions
    case invalidBaseline
}

/// 每个同步文件独立配置。调用者只在具备相应 entitlement 时提供容器标识。
public struct SyncConfiguration<Content: SyncContent> {
    public typealias Document = SyncDocument<Content>
    public typealias VersionResolver = @Sendable (Content?, [Document]) throws -> Document

    public let fileName: String
    public let driveFolderName: String
    public let environmentPrefix: String
    public var containerIdentifier: String?
    public var legacyDriveFolders: [String]
    public var defaults: UserDefaults
    private var customPrefix: String?
    /// 覆盖目录、容器和云盘互相隔离。显式提供前缀时，App 负责给每个文档分配唯一值。
    public var defaultsKeyPrefix: String {
        get {
            if let customPrefix { return customPrefix }
            let components: [String]
            if let path = environment[environmentPrefix + "_SYNC_DIR"], !path.isEmpty {
                components = ["override", path, fileName]
            } else if let containerIdentifier {
                components = ["container", containerIdentifier, fileName]
            } else {
                components = ["drive", driveFolderName, fileName]
            }
            return "sync." + components.map { "\($0.utf8.count):\($0)" }.joined() + "."
        }
        set { customPrefix = newValue }
    }
    public var deviceName: () -> String
    public var unknownDevice = ""
    public var environment = ProcessInfo.processInfo.environment
    public var maxDocumentBytes = 8 * 1024 * 1024
    public var watchesChanges = true
    /// 同一协调区内的全部文件版本共用一个基线。没有业务策略时保留不同内容的冲突版本。
    public var resolveVersions: VersionResolver?
    public var containerRoot: @Sendable (String) async -> URL? = { identifier in
        #if os(macOS) || os(iOS)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: FileManager.default.url(forUbiquityContainerIdentifier: identifier))
            }
        }
        #else
        return nil
        #endif
    }
    public var driveRoot: @Sendable () async -> URL? = {
        #if os(macOS)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let fm = FileManager.default
                let root = fm.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
                var directory: ObjCBool = false
                let available = fm.fileExists(atPath: root.path, isDirectory: &directory) && directory.boolValue
                continuation.resume(returning: available ? root : nil)
            }
        }
        #else
        return nil
        #endif
    }

    public init(fileName: String = "sync.json", driveFolderName: String, containerIdentifier: String? = nil,
                legacyDriveFolders: [String] = [], environmentPrefix: String,
                defaults: UserDefaults = .standard, defaultsKeyPrefix: String? = nil,
                deviceName: @escaping () -> String = { ProcessInfo.processInfo.hostName }) {
        self.fileName = fileName
        self.driveFolderName = driveFolderName
        self.containerIdentifier = containerIdentifier
        self.legacyDriveFolders = legacyDriveFolders
        self.environmentPrefix = environmentPrefix
        self.defaults = defaults
        self.customPrefix = defaultsKeyPrefix
        self.deviceName = deviceName
    }

    /// 测试覆盖完全隔离真实云盘。指定了容器、但暂时不可用时，不向另一位置写入。
    @MainActor public func location() async throws -> SyncLocation {
        let names = [fileName, driveFolderName] + legacyDriveFolders
        guard !environmentPrefix.isEmpty, maxDocumentBytes > 0, containerIdentifier?.isEmpty != true,
              !legacyDriveFolders.contains(driveFolderName),
              names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") })
        else { throw SyncEngineError.invalidConfiguration }
        if let path = environment[environmentPrefix + "_SYNC_DIR"], !path.isEmpty {
            guard path.hasPrefix("/"), !path.contains("\0") else { throw SyncEngineError.invalidConfiguration }
            return .override(URL(fileURLWithPath: path, isDirectory: true))
        }
        let location: SyncLocation?
        if let identifier = containerIdentifier {
            location = SyncLocation.resolve(override: nil, containerRoot: await containerRoot(identifier),
                                            driveRoot: nil, driveFolder: driveFolderName)
        } else {
            location = SyncLocation.resolve(override: nil, containerRoot: nil, driveRoot: await driveRoot(),
                                            driveFolder: driveFolderName)
        }
        guard let location else { throw SyncEngineError.unavailable }
        return location
    }
}

extension CloudFile {
    /// 单向复制较新的旧目录文档，旧文件仍供尚未更新的设备使用。时间相同保留现有文件。
    @discardableResult
    public func migrateLegacyFolders(from sources: [URL]) async throws -> Bool {
        var newest: Document?
        for source in sources where source.standardizedFileURL != url.standardizedFileURL {
            try Task.checkCancellation()
            let legacy = try CloudFile(at: source, maxDocumentBytes: maxDocumentBytes)
            if let doc = try await legacy.readForMigration(), newest.map({ doc.updatedAt > $0.updatedAt }) ?? true {
                newest = doc
            }
        }
        guard let newest else { return false }
        // 在目的文件的写协调内比较，避免复制期间覆盖新写入或尚未处理的冲突。
        let saved = try await reconcileVersions(base: nil) { _, current, conflicts in
            guard conflicts.isEmpty else { throw SyncEngineError.unresolvedVersions }
            if let current, current.updatedAt >= newest.updatedAt { return nil }
            return newest
        }
        return saved != nil
    }
}
