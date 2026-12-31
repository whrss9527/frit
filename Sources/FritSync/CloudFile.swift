import Foundation
import FritCore

#if os(Linux)
import Glibc
#endif

#if os(macOS) || os(iOS) || os(Linux)
public enum CloudFileError: Error, Equatable, Sendable {
    case invalidFileURL
    case notDownloaded
    case documentTooLarge(Int)
    case lossyContent
    case coordinationDidNotRun
}

/// 显式文件 URL 的协调读写。普通 update 不处理冲突版本，合并版本用 reconcileVersions。
/// 来源：stox@5e54ee1 CloudFile.swift 的协调读-合并-写，补充目的格式与占位保护。
public final class CloudFile<Content: SyncContent>: @unchecked Sendable {
    public typealias Document = SyncDocument<Content>
    public typealias Reconcile = @Sendable (_ base: Content?, _ proposed: Document, _ current: Document?) throws -> Document

    public let url: URL
    public let maxDocumentBytes: Int
    private let unknownDevice: String
    private let queue = DispatchQueue(label: "FritSync.CloudFile." + UUID().uuidString)

    public init(at url: URL, maxDocumentBytes: Int = 8 * 1024 * 1024, unknownDevice: String = "") throws {
        guard url.isFileURL, !url.hasDirectoryPath, url.query == nil, url.fragment == nil else {
            throw CloudFileError.invalidFileURL
        }
        self.url = url
        self.maxDocumentBytes = min(max(maxDocumentBytes, 1), Int.max - 1)
        self.unknownDevice = unknownDevice
    }

    /// 不存在返回nil；占位、损坏、未知格式和协调错误仍是错误。
    public func read() async throws -> Document? {
        try await coordinatedRead { [self] in try load(at: $0) }
    }

    func coordinatedRead(_ read: @escaping @Sendable (URL) throws -> Document?) async throws -> Document? {
        try await perform { [self] in
            try requireDownloaded(at: url)
            #if os(Linux)
            guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else { return nil }
            return try withDirectoryLock(LOCK_SH) { try read(url) }
            #else
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            var error: NSError?
            var result: Result<Document?, Error>?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &error) { readURL in
                result = Result { try read(readURL) }
            }
            if let error { throw error }
            guard let result else { throw CloudFileError.coordinationDidNotRun }
            return try result.get()
            #endif
        }
    }

    /// 合并函数必须由App提供；在同一个写协调区重新读目的文件，成功编码后才原子替换。
    /// 不自动按时间覆盖，也不枚举或清理 NSFileVersion。
    @discardableResult
    public func update(_ proposed: Document, base: Content?, reconcile: @escaping Reconcile) async throws -> Document {
        try await perform { [self] in
            _ = try encode(proposed) // 无效本机格式不创建文件夹。
            return try withWriteCoordination { writeURL in
                let current = try self.load(at: writeURL)
                let merged = try reconcile(base, proposed, current)
                let data = try self.encode(merged)
                try data.write(to: writeURL, options: .atomic)
                return merged
            }
        }
    }

    /// 同一协调区处理目的文件和冲突版本；普通 update 沿用接纳后等待实际完成的语义。
    func withWriteCoordination<Value>(beforeWaiting: () throws -> Void = {},
                                      _ body: (URL) throws -> Value) throws -> Value {
        try requireDownloaded(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try beforeWaiting()
        #if os(Linux)
        return try withDirectoryLock(LOCK_EX) { try body(url) }
        #else
        var error: NSError?
        var result: Result<Value, Error>?
        // 更新同一文档：先让呈现者保存未提交修改；forReplacing 表示删除/替换另一个项目。
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forMerging, error: &error) { writeURL in
            result = Result { try body(writeURL) }
        }
        if let error { throw error }
        guard let result else { throw CloudFileError.coordinationDidNotRun }
        return try result.get()
        #endif
    }

    #if os(Linux)
    /// 假云目录用协作式文件锁。锁定父目录，原子替换文件后同一路径的不同实例仍能互斥。
    private func withDirectoryLock<Value>(_ operation: Int32, _ body: () throws -> Value) throws -> Value {
        let descriptor = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = close(descriptor) }
        while flock(descriptor, operation) != 0 {
            if errno != EINTR { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        return try body()
    }
    #endif

    /// 独立Dispatch worker等协调IO；continuation仅在操作真正结束后返回。
    /// 调用前取消不入队；接纳后不提前报告取消，也不声称已撤销文件副作用。
    func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func requireDownloaded(at url: URL, requireCurrent: Bool = false) throws {
        let placeholder = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
        if FileManager.default.fileExists(atPath: placeholder.path) {
            #if os(macOS) || os(iOS)
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            #endif
            throw CloudFileError.notDownloaded
        }
        #if os(macOS) || os(iOS)
        var item = url
        item.removeAllCachedResourceValues()
        let values = try? item.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        let status = values?.ubiquitousItemDownloadingStatus
        // .downloaded 可能只是本机旧副本。合并当前文件前要等系统下载最新内容。
        if values?.isUbiquitousItem == true, status == .notDownloaded || (requireCurrent && status != .current) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw CloudFileError.notDownloaded
        }
        #endif
    }

    func load(at url: URL) throws -> Document? {
        try bytes(at: url).map { try decode($0) }
    }

    func bytes(at url: URL, requireCurrent: Bool = false) throws -> Data? {
        try requireDownloaded(at: url, requireCurrent: requireCurrent)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        // 单次读入也有上限，不先把不可信的大文件全部加载到内存。
        while true {
            let remaining = maxDocumentBytes + 1 - data.count
            let chunk = try handle.read(upToCount: min(remaining, 64 * 1024)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
            guard data.count <= maxDocumentBytes else { throw CloudFileError.documentTooLarge(maxDocumentBytes) }
        }
        return data
    }

    func decode(_ data: Data) throws -> Document {
        try Document.decode(data, unknownDevice: unknownDevice)
    }

    func encode(_ document: Document) throws -> Data {
        let data = try document.encoded()
        guard data.count <= maxDocumentBytes else { throw CloudFileError.documentTooLarge(maxDocumentBytes) }
        // 只验证能解码不够：缺字段回退默认值、日期丢失小数秒都会让落盘内容偏离基线。
        // 外层 updatedAt 沿用旧格式的秒精度，只要求应用内容无损。
        guard try decode(data).content == document.content else { throw CloudFileError.lossyContent }
        return data
    }
}
#endif
