#if os(macOS) || os(iOS) || os(Linux)
import Foundation
import XCTest
import FritCore
@testable import FritSync

private enum VersionFailure: Error { case unsupportedPayload, write, waitingForChoice, timeout }

private struct VersionContent: SyncContent {
    static let format = 1
    var schema = 1
    let items: [String: Int]
    var isEmptyForSync: Bool { items.isEmpty }
    func merging(cloud: Self) -> Self { Self(items.merging(cloud.items) { _, new in new }) }

    init(_ items: [String: Int]) { self.items = items }

    enum CodingKeys: CodingKey { case schema, items }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(Int.self, forKey: .schema)
        guard schema == 1 else { throw VersionFailure.unsupportedPayload }
        items = try values.decode([String: Int].self, forKey: .items)
    }
}

private typealias VersionDocument = SyncDocument<VersionContent>

private struct DatedContent: SyncContent {
    static let format = 1
    var event: Date
    var omitted = false
    enum CodingKeys: CodingKey { case event }
    var isEmptyForSync: Bool { false }
    func merging(cloud: Self) -> Self { cloud }
}

private func document(_ items: [String: Int], seconds: Int = 0) -> VersionDocument {
    VersionDocument(updatedAt: Date(timeIntervalSince1970: TimeInterval(seconds)), device: "test",
                    content: VersionContent(items))
}

private func directory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// 与 NSFileVersion 一样，重复枚举返回不同实例，按版本身份比较相等。
private final class VersionIdentity: NSObject {
    let identifier: URL
    init(_ identifier: URL) { self.identifier = identifier }
    override var hash: Int { identifier.hashValue }
    override func isEqual(_ object: Any?) -> Bool { (object as? VersionIdentity)?.identifier == identifier }
}

/// 模拟只解析本次捕获的版本，用实际文件是否仍在验证清理边界。
private func captured(_ files: [URL]) -> [CloudVersion] {
    files.map { file in
        CloudVersion(identity: VersionIdentity(file), url: file) {
            do { try FileManager.default.removeItem(at: file) }
            catch { XCTFail("冲突版本清理失败：\(error)") }
        }
    }
}

final class CloudVersionsTests: XCTestCase {
    func testLossyPayloadRefusesLocalAndMergedWritesWithoutResolvingConflicts() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("sync.json")
        let conflict = root.appendingPathComponent("conflict")
        let file = try CloudFile<DatedContent>(at: target)
        let seconds = Date(timeIntervalSince1970: 1_700_000_000)
        let fractional = seconds.addingTimeInterval(0.125)
        // 外层 updatedAt 以秒保存不影响业务数据的比较。
        let safe = SyncDocument(updatedAt: fractional, device: "test", content: DatedContent(event: seconds))
        try await file.update(safe, base: nil) { _, proposed, _ in proposed }
        let bytes = try Data(contentsOf: target)
        try bytes.write(to: conflict)
        for payload in [DatedContent(event: fractional), DatedContent(event: seconds, omitted: true)] {
            let lossy = SyncDocument(updatedAt: seconds, device: "test", content: payload)
            try await MainActor.run {
                let engine = SyncEngine(configuration: SyncConfiguration<DatedContent>(
                    driveFolderName: "Test", environmentPrefix: "FRIT_TEST"
                ), current: { payload }, applyRemote: { _ in XCTFail("备份不得更改本机内容") })
                do {
                    _ = try engine.backupData()
                    XCTFail("不能返回丢字段的备份")
                } catch CloudFileError.lossyContent {}
            }
            do {
                try await file.update(lossy, base: nil) { _, proposed, _ in
                    XCTFail("本机内容不能无损编码时不可进入合并"); return proposed
                }
                XCTFail()
            } catch CloudFileError.lossyContent {}
            do {
                try await file.update(safe, base: nil) { _, _, _ in lossy }
                XCTFail()
            } catch CloudFileError.lossyContent {}
            do {
                _ = try await file.reconcileVersions(base: nil, versions: { _ in captured([conflict]) }) { _, _, _ in lossy }
                XCTFail()
            } catch CloudFileError.lossyContent {}
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            XCTAssertEqual(try Data(contentsOf: conflict), bytes)
        }
    }

    func testMigrationReadsOnlyAnUncontestedSourceAndNeverChangesIt() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("legacy/sync.json")
        let conflict = root.appendingPathComponent("conflict")
        let file = try CloudFile<VersionContent>(at: source)
        let missing = try await file.readForMigration()
        XCTAssertNil(missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.deletingLastPathComponent().path))
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = document(["old": 1])
        let alternative = document(["new": 2])
        try legacy.encoded().write(to: source)
        try alternative.encoded().write(to: conflict)
        do {
            _ = try await file.readForMigration { _ in captured([conflict]) }
            XCTFail("不应迁移有未解决冲突的旧文件")
        } catch SyncEngineError.unresolvedVersions {}
        XCTAssertEqual(try Data(contentsOf: source), try legacy.encoded())
        XCTAssertEqual(try Data(contentsOf: conflict), try alternative.encoded())
        let clear = try await file.readForMigration { _ in [] }
        XCTAssertEqual(clear, legacy)
    }

    func testOneBaseForEveryConflictAndLatestDestination() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("sync.json")
        let file = try CloudFile<VersionContent>(at: target)
        let base = document(["a": 1, "b": 1, "c": 1])
        try base.encoded().write(to: target)
        let initial = try await file.read()
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try document(["a": 2, "b": 1, "c": 1], seconds: 1).encoded().write(to: first)
        // 版本二删除 b，不能被时间较新的目的文档里的旧值复活。
        try document(["a": 1, "c": 1], seconds: 2).encoded().write(to: second)
        try document(["a": 1, "b": 1, "c": 3], seconds: 3).encoded().write(to: target)
        let saved = try await file.reconcileVersions(base: initial?.content, versions: { _ in captured([first, second]) }) {
            baseline, current, conflicts in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(baseline, base.content)
            XCTAssertEqual(conflicts.count, 2)
            let previous = try XCTUnwrap(baseline)
            let destination = try XCTUnwrap(current)
            XCTAssertEqual(destination.content.items["c"], 3)
            var merged = previous.items
            for candidate in conflicts + [destination] {
                for key in previous.items.keys where previous.items[key] != candidate.content.items[key] {
                    merged[key] = candidate.content.items[key]
                }
            }
            return document(merged, seconds: 4)
        }
        XCTAssertEqual(saved?.content.items, ["a": 2, "c": 3])
        XCTAssertEqual(try VersionDocument.decode(Data(contentsOf: target)), saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testUnreadableMissingUndownloadedAndOversizedConflictKeepEverything() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("sync.json")
        let file = try CloudFile<VersionContent>(at: target, maxDocumentBytes: 512)
        let good = root.appendingPathComponent("good")
        let bad = root.appendingPathComponent("bad")
        let original = try document(["target": 1]).encoded()
        try original.write(to: target)
        try original.write(to: good)
        let malformed = [Data("{".utf8), Data(#"{"format":2,"content":"future"}"#.utf8),
                         Data(#"{"format":1,"content":{"schema":2,"items":{}}}"#.utf8),
                         Data(repeating: 32, count: 513)]
        for index in 0..<(malformed.count + 2) {
            if index < malformed.count {
                try malformed[index].write(to: bad)
            } else if index == malformed.count {
                try FileManager.default.removeItem(at: bad)
            } else {
                try Data().write(to: root.appendingPathComponent(".bad.icloud"))
            }
            do {
                _ = try await file.reconcileVersions(base: nil, versions: { _ in captured([good, bad]) }) { _, _, _ in
                    XCTFail("损坏或缺失的版本不得参与合并")
                    return document([:])
                }
                XCTFail("应拒绝不完整的冲突集")
            } catch {
                if index >= malformed.count { XCTAssertEqual(error as? CloudFileError, .notDownloaded) }
            }
            XCTAssertEqual(try Data(contentsOf: target), original)
            XCTAssertEqual(try Data(contentsOf: good), original)
            if index < malformed.count { XCTAssertEqual(try Data(contentsOf: bad), malformed[index]) }
        }
    }

    func testNoDecisionInvalidOutputOrFailedWriteNeverResolvesVersions() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("sync.json")
        let conflict = root.appendingPathComponent("conflict")
        let file = try CloudFile<VersionContent>(at: target)
        let original = try document(["x": 1]).encoded()
        try original.write(to: target)
        try original.write(to: conflict)
        let versions: @Sendable (URL) -> [CloudVersion] = { _ in captured([conflict]) }
        let skipped = try await file.reconcileVersions(base: nil, versions: versions) { _, _, _ in nil }
        XCTAssertNil(skipped)
        do {
            _ = try await file.reconcileVersions(base: nil, versions: versions) { _, _, _ in throw VersionFailure.waitingForChoice }
            XCTFail()
        } catch VersionFailure.waitingForChoice {}
        do {
            _ = try await file.reconcileVersions(base: nil, versions: versions) { _, _, _ in
                var result = document([:]); result.content.schema = 99; return result
            }
            XCTFail()
        } catch VersionFailure.unsupportedPayload {}
        do {
            _ = try await file.reconcileVersions(base: nil, versions: versions, write: { _, _ in throw VersionFailure.write }) {
                _, _, _ in document(["x": 2])
            }
            XCTFail()
        } catch VersionFailure.write {}
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try Data(contentsOf: conflict), original)
    }

    func testNewConflictOrChangedDestinationDuringMergeAbortsCommit() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("sync.json")
        let conflict = root.appendingPathComponent("conflict")
        let extra = root.appendingPathComponent("extra")
        let file = try CloudFile<VersionContent>(at: target)
        let original = try document(["x": 1]).encoded()
        let future = Data(#"{"format":99}"#.utf8)
        try original.write(to: conflict)
        for changed in [target, extra] {
            try original.write(to: target)
            do {
                _ = try await file.reconcileVersions(base: nil, versions: { _ in
                    captured([conflict, extra].filter { FileManager.default.fileExists(atPath: $0.path) })
                }) { _, _, _ in
                    try future.write(to: changed)
                    return document(["x": 2])
                }
                XCTFail()
            } catch CloudVersionError.changedDuringMerge {}
            XCTAssertEqual(try Data(contentsOf: changed), future)
            XCTAssertEqual(try Data(contentsOf: conflict), original)
            if changed == extra { XCTAssertEqual(try Data(contentsOf: target), original) }
        }
    }

    func testCancellationBeforeCommitStopsWriteAndAfterCommitPreservesResult() async throws {
        for committed in [false, true] {
            let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
            let target = root.appendingPathComponent("sync.json")
            let first = root.appendingPathComponent("first")
            let later = root.appendingPathComponent("later")
            let old = try document(["old": 1]).encoded()
            try old.write(to: target)
            try old.write(to: first)
            let file = try CloudFile<VersionContent>(at: target)
            let reached = expectation(description: "到达取消点")
            let resume = DispatchSemaphore(value: 0)
            let pause: @Sendable () throws -> Void = {
                reached.fulfill()
                guard resume.wait(timeout: .now() + 15) == .success else { throw VersionFailure.timeout }
            }
            let task = Task {
                try await file.reconcileVersions(base: nil, versions: { _ in
                    captured([first, later].filter { FileManager.default.fileExists(atPath: $0.path) })
                }, write: { data, url in
                    try data.write(to: url, options: .atomic)
                    // 新版本在提交后到达，不能跟本批一起清理。
                    try old.write(to: later)
                    if committed { try pause() }
                }) { _, _, _ in
                    if !committed { try pause() }
                    return document(["merged": 2])
                }
            }
            await fulfillment(of: [reached], timeout: 10)
            task.cancel()
            resume.signal()
            if committed {
                let value = try await task.value
                XCTAssertEqual(value, document(["merged": 2]))
                XCTAssertEqual(try VersionDocument.decode(Data(contentsOf: target)), value)
                XCTAssertEqual(try Data(contentsOf: later), old)
                XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
            } else {
                do { _ = try await task.value; XCTFail() } catch is CancellationError {}
                XCTAssertEqual(try Data(contentsOf: target), old)
                XCTAssertEqual(try Data(contentsOf: first), old)
                XCTAssertFalse(FileManager.default.fileExists(atPath: later.path))
            }
        }
    }

    func testPreCancelledDoesNotCreateDirectoryAndUnchangedCurrentIsNotRewritten() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("sub/sync.json")
        let file = try CloudFile<VersionContent>(at: target)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await file.reconcileVersions(base: nil) { _, _, _ in document([:]) }
        }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path))
        try await file.reconcileVersions(base: nil) { _, _, _ in document([:]) }
        let result = try await file.reconcileVersions(base: nil, versions: { _ in [] }, write: { _, _ in
            XCTFail("未变化且无冲突，不应反复触发目录监听")
        }) { _, current, _ in current }
        XCTAssertEqual(result, document([:]))
    }

    func testOverrideDirectorySerializesConcurrentInstances() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let location = SyncLocation.resolve(override: root.path, containerRoot: nil, driveRoot: nil, driveFolder: "test")
        let target = try XCTUnwrap(location?.fileURL())
        let files = try (0..<3).map { _ in try CloudFile<VersionContent>(at: target) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    let file = files[i % files.count]
                    if i.isMultiple(of: 2) {
                        try await file.reconcileVersions(base: nil) { _, current, _ in
                            var items = current?.content.items ?? [:]
                            items[String(i)] = i
                            return document(items)
                        }
                    } else {
                        try await file.update(document([String(i): i]), base: nil) { _, proposed, current in
                            var result = proposed
                            if let current { result.content = proposed.content.merging(cloud: current.content) }
                            return result
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let final = try await files[0].read()
        XCTAssertEqual(final?.content.items.count, 12)
    }
}
#endif
