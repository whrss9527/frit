import Foundation
import FritCore

#if os(macOS) || os(iOS) || os(Linux)
public enum CloudVersionError: Error, Equatable, Sendable {
    case changedDuringMerge
}

/// 仅在文件协调的同步回调里使用。不跨线程传递 NSFileVersion，也不按文件名猜版本身份。
struct CloudVersion {
    // NSFileVersion.h 保证同一文件的相同版本即便重新枚举为不同实例也相等。用 isEqual/hash，
    // 不依赖对象地址、临时内容 URL，也不假定 persistentIdentifier 自身可比较。
    let identity: NSObject
    let url: URL
    let resolve: () -> Void

    static func unresolved(at url: URL) throws -> [Self] {
        #if os(macOS) || os(iOS)
        let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
        return try versions.map { version in
            guard version.hasLocalContents else { throw CloudFileError.notDownloaded }
            return Self(identity: version, url: version.url) {
                version.isResolved = true
                // 当前文件已提交。清理副本失败只会多留一份历史版本，不得报告写入失败。
                if version.isResolved { try? version.remove() }
            }
        }
        #else
        return []
        #endif
    }
}

/// 文件队列不继承 Swift Task 的取消状态。取消只阻止尚未提交的操作，不提前恢复 continuation。
private final class VersionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
    }

    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw CancellationError() }
    }
}

extension CloudFile {
    public typealias VersionMerge = @Sendable (_ base: Content?, _ current: Document?, _ conflicts: [Document]) throws -> Document?

    /// 迁移不能把旧目录里有冲突的一份当前文件当成全部数据。只读协调不创建源目录、不清理冲突。
    func readForMigration(versions: @escaping @Sendable (URL) throws -> [CloudVersion] = {
        try CloudVersion.unresolved(at: $0)
    }) async throws -> Document? {
        try await coordinatedRead { [self] source in
            guard try versions(source).isEmpty else { throw SyncEngineError.unresolvedVersions }
            return try bytes(at: source, requireCurrent: true).map(decode)
        }
    }

    /// 在同一写协调区重读目的文件，把所有冲突和同一份基线一次交给 App，不能逐个滚动基线。
    /// 返回 nil 或抛错都不写、不清理。返回文档表示接受整批合并，成功提交后才清理捕获的版本。
    /// 来源：Stox 的同基线多版本合并与 Proxi 的版本清理，字段级规则由调用方决定。
    @discardableResult
    public func reconcileVersions(base: Content?, reconcile: @escaping VersionMerge) async throws -> Document? {
        try await reconcileVersions(base: base, versions: { try CloudVersion.unresolved(at: $0) }, reconcile: reconcile)
    }

    /// 测试可注入版本和原子写失败；文件协调、格式检查、提交和清理顺序不变。
    func reconcileVersions(base: Content?,
                           versions: @escaping @Sendable (URL) throws -> [CloudVersion],
                           write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
                           reconcile: @escaping VersionMerge) async throws -> Document? {
        let cancellation = VersionCancellation()
        return try await withTaskCancellationHandler {
            try await perform { [self] in
                try cancellation.check()
                return try withWriteCoordination(beforeWaiting: cancellation.check) { target in
                    try cancellation.check()
                    let original = try bytes(at: target, requireCurrent: true)
                    let current = try original.map(decode)
                    let captured = try versions(target)
                    let conflicts = try captured.map { version in
                        try cancellation.check()
                        guard let document = try load(at: version.url) else { throw CloudFileError.notDownloaded }
                        return document
                    }
                    try cancellation.check()
                    let result = try reconcile(base, current, conflicts)
                    try cancellation.check()
                    guard let result else { return nil }
                    if captured.isEmpty, result == current { return current }

                    let data = try encode(result)
                    // 新到的冲突和不参加文件协调的外部改动留给下次同步，不用过期的合并结果覆盖。
                    let latest = try versions(target)
                    guard Set(latest.map(\.identity)) == Set(captured.map(\.identity)),
                          try bytes(at: target, requireCurrent: true) == original else { throw CloudVersionError.changedDuringMerge }
                    try cancellation.check()
                    try write(data, target)
                    for version in captured { version.resolve() }
                    return result
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}
#endif
