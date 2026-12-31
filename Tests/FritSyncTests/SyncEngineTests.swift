import Foundation
import XCTest
import FritCore
@testable import FritSync

private struct List: SyncContent {
    static let format = 2
    static let contentKey = "config"
    var items: [String]
    init(_ items: String...) { self.items = items }
    var isEmptyForSync: Bool { items.isEmpty }
    func merging(cloud: Self) -> Self {
        var copy = self
        copy.items += cloud.items.filter { !items.contains($0) }
        return copy
    }
    func reconcile(remote: Self, base: Self) -> Self? {
        // 夹具只合并相对同一基线的新增，遇到删除则交给用户。
        guard base.items.allSatisfy({ items.contains($0) && remote.items.contains($0) }) else { return nil }
        return merging(cloud: remote)
    }
}

private typealias Doc = SyncDocument<List>
private typealias Engine = SyncEngine<List>
private typealias Config = SyncConfiguration<List>

@MainActor private final class Fixture {
    let root: URL
    let defaults: UserDefaults
    let suite = "FritTests-" + UUID().uuidString
    var content: List
    var applied = [List]()
    var switches = [Bool]()
    var config: Config
    var file: URL { root.appendingPathComponent("config.json") }
    var onRead: (() -> Void)?

    init(_ local: List = List("local")) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        content = local
        config = Config(fileName: "config.json", driveFolderName: "Current", legacyDriveFolders: ["Legacy"],
                        environmentPrefix: "FRIT_TEST", defaults: defaults, deviceName: { "local" })
        config.environment = ["FRIT_TEST_SYNC_DIR": root.path]
        config.watchesChanges = false
    }

    func make() -> Engine {
        Engine(configuration: config, current: {
            self.onRead?()
            return self.content
        }, applyRemote: {
            self.content = $0
            self.applied.append($0)
        }, onEnabledChanged: { self.switches.append($0) })
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ list: List, to url: URL? = nil, time: TimeInterval = 3000) throws {
        let doc = Doc(updatedAt: Date(timeIntervalSince1970: time), device: "cloud", content: list)
        let target = url ?? file
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try doc.encoded().write(to: target, options: .atomic)
    }

    func read(_ url: URL? = nil) throws -> Doc {
        try Doc.decode(Data(contentsOf: url ?? file))
    }
}

final class SyncEngineTests: XCTestCase {
    @MainActor func testFirstEnableDoesNotWriteBeforeAnyOfThreeChoices() async throws {
        for choice in [Engine.Choice.useLocal, .useCloud, .merge] {
            let f = try Fixture()
            defer { f.clean() }
            try f.write(List("cloud"))
            let before = try Data(contentsOf: f.file)
            let engine = f.make()
            await engine.enable()
            XCTAssertEqual(engine.pending?.content, List("cloud"))
            XCTAssertFalse(engine.enabled)
            XCTAssertEqual(f.switches, [])
            XCTAssertEqual(try Data(contentsOf: f.file), before)
            XCTAssertNil(engine.lastSynced)
            await engine.resolve(choice)
            let result: List
            switch choice {
            case .useLocal: result = List("local")
            case .useCloud: result = List("cloud")
            case .merge: result = List("local", "cloud")
            }
            XCTAssertEqual(f.content, result)
            XCTAssertEqual(try f.read().content, result)
            XCTAssertEqual(engine.lastSynced, result)
            XCTAssertNil(engine.pending)
            XCTAssertEqual(f.switches, [true])
            engine.disable()
            XCTAssertEqual(f.switches, [true, false])
            XCTAssertNil(f.defaults.object(forKey: f.config.defaultsKeyPrefix + "lastSynced"))
        }
    }

    @MainActor func testChoiceRefreshesAfterCloudChangesAndCanBeCancelled() async throws {
        let f = try Fixture()
        defer { f.clean() }
        try f.write(List("before"))
        let engine = f.make()
        await engine.enable()
        try f.write(List("after"))
        await engine.resolve(.useLocal)
        XCTAssertEqual(engine.status, .awaitingChoice)
        XCTAssertEqual(engine.pending?.content, List("after"))
        XCTAssertEqual(try f.read().content, List("after"))
        engine.cancelEnable()
        await engine.resolve(.useCloud)
        XCTAssertEqual(engine.status, .off)
        XCTAssertEqual(f.content, List("local"))
        XCTAssertEqual(f.applied, [])
    }

    @MainActor func testEmptyRemoteAndSameContentNeedNoChoice() async throws {
        for remote in [List(), List("local")] {
            let f = try Fixture()
            defer { f.clean() }
            try f.write(remote)
            let engine = f.make()
            await engine.enable()
            XCTAssertTrue(engine.enabled)
            XCTAssertNil(engine.pending)
            XCTAssertEqual(try f.read().content, List("local"))
            if remote == f.content { XCTAssertEqual(try f.read().device, "cloud") }
        }
    }

    @MainActor func testRestartPushesUnsavedEditsThenReconcilesBothSides() async throws {
        let f = try Fixture(List("base"))
        defer { f.clean() }
        await f.make().enable()
        f.content = List("base", "quit")
        let restored = f.make()
        await restored.start(enabled: true)
        XCTAssertEqual(try f.read().content, f.content)
        f.content.items.append("edit")
        try f.write(List("base", "quit", "cloud"))
        await restored.syncNow()
        XCTAssertEqual(f.content, List("base", "quit", "edit", "cloud"))
        XCTAssertEqual(try f.read().content, f.content)
        XCTAssertEqual(restored.lastSynced, f.content)
        try f.write(List("remote"))
        await restored.syncNow()
        XCTAssertEqual(f.content, List("remote"))
        XCTAssertEqual(try f.read().device, "cloud")
    }

    @MainActor func testUnmergeableEditRemainsPendingAndPreventsFalseFlushSuccess() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let engine = f.make()
        await engine.enable()
        f.content = List("mine")
        try f.write(List("theirs"))
        let flushed = await engine.flushBeforeQuit()
        XCTAssertFalse(flushed)
        XCTAssertEqual(engine.status, .awaitingChoice)
        XCTAssertEqual(engine.lastSynced, List("local"))
        XCTAssertEqual(f.content, List("mine"))
        XCTAssertEqual(try f.read().content, List("theirs"))
        await engine.resolve(.merge)
        XCTAssertEqual(try f.read().content, List("mine", "theirs"))
    }

    @MainActor func testFlushDoesNotWaitForDebounceAndRemoteEchoDoesNotRewrite() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let engine = f.make()
        await engine.enable()
        f.content.items.append("final")
        engine.localChanged()
        let ok = await engine.flushBeforeQuit()
        XCTAssertTrue(ok)
        XCTAssertEqual(try f.read().content, f.content)
        try f.write(List("cloud-only"))
        let data = try Data(contentsOf: f.file)
        await engine.syncNow()
        await engine.syncNow()
        XCTAssertEqual(f.applied, [List("cloud-only")])
        XCTAssertEqual(try Data(contentsOf: f.file), data)
    }

    @MainActor func testExportImportAndUnsupportedBackupsLeaveStateIntact() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let engine = f.make()
        let backup = try engine.backupData()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: backup) as? [String: Any])
        XCTAssertNotNil(object["config"])
        XCTAssertNil(object["content"])
        f.content = List("new")
        try engine.importBackup(backup, replace: false)
        XCTAssertEqual(f.content, List("new", "local"))
        try engine.importBackup(backup, replace: true)
        XCTAssertEqual(f.content, List("local"))
        XCTAssertThrowsError(try engine.importBackup(Data(#"{"format":3,"config":{"items":[]}}"#.utf8), replace: true))
        f.config.maxDocumentBytes = 4
        XCTAssertThrowsError(try f.make().importBackup(backup, replace: true))
        XCTAssertThrowsError(try f.make().backupData())
        XCTAssertEqual(f.applied.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
    }

    @MainActor func testOverrideIsIsolatedAndContainerNeverFallsBackToDrive() async throws {
        let f = try Fixture()
        defer { f.clean() }
        f.config.containerIdentifier = "test.container"
        f.config.containerRoot = { _ in XCTFail("有覆盖目录时不查容器"); return nil }
        f.config.driveRoot = { XCTFail("不应查询云盘"); return nil }
        let override = f.make()
        await override.enable()
        XCTAssertEqual(override.location?.kind, "override")
        f.config.environment = [:]
        f.config.containerRoot = { _ in nil }
        let unavailable = f.make()
        await unavailable.enable()
        XCTAssertEqual(unavailable.status, .unavailable)
        XCTAssertFalse(unavailable.enabled)
        let root = f.root
        f.config.containerRoot = { _ in root }
        let container = f.make()
        await container.enable()
        XCTAssertEqual(container.location?.kind, "container")
        XCTAssertEqual(try f.read(root.appendingPathComponent("Documents/config.json")).content, f.content)
    }

    @MainActor func testCloudFolderMigrationKeepsOriginalAndOnlyTakesNewerLegacyFiles() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let root = f.root
        let old = root.appendingPathComponent("Legacy/config.json")
        let destination = root.appendingPathComponent("Current/config.json")
        let storage = try CloudFile<List>(at: destination)
        let absent = try await storage.migrateLegacyFolders(from: [old])
        XCTAssertFalse(absent)
        try f.write(List("first"), to: old, time: 1000)
        f.config.environment = [:]
        f.config.driveRoot = { root }
        let engine = f.make()
        await engine.enable()
        XCTAssertEqual(engine.pending?.content, List("first"))
        XCTAssertEqual(try f.read(old), try f.read(destination))
        let unchanged = try await storage.migrateLegacyFolders(from: [old])
        XCTAssertFalse(unchanged)
        try f.write(List("current"), to: destination, time: 2000)
        let older = try await storage.migrateLegacyFolders(from: [old])
        XCTAssertFalse(older)
        try f.write(List("later"), to: old, time: 3000)
        let copied = try await storage.migrateLegacyFolders(from: [old])
        XCTAssertTrue(copied)
        XCTAssertEqual(try f.read(destination), try f.read(old))
    }
}

private actor LookupGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var release: CheckedContinuation<URL?, Never>?

    func root() async -> URL? {
        await withCheckedContinuation { continuation in
            entered = true
            release = continuation
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }
    func waitForLookup() async {
        if !entered { await withCheckedContinuation { waiters.append($0) } }
    }
    func finish(_ url: URL) { release?.resume(returning: url) }
}

extension SyncEngineTests {
    @MainActor func testCancelledContainerLookupCannotRestoreOldSession() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let gate = LookupGate()
        f.config.environment = [:]
        f.config.containerIdentifier = "test"
        f.config.containerRoot = { _ in await gate.root() }
        let engine = f.make()
        let start = Task { await engine.start(enabled: true) }
        await gate.waitForLookup()
        engine.disable()
        await gate.finish(f.root)
        await start.value
        XCTAssertNil(engine.location)
        XCTAssertNil(engine.lastSynced)
        XCTAssertFalse(engine.enabled)
        XCTAssertEqual(engine.status, .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("Documents").path))
    }

    @MainActor func testEditingDuringUploadAdvancesTheSavedBaselineWithoutDiscardingEdits() async throws {
        let f = try Fixture(List("before"))
        defer { f.clean() }
        let engine = f.make()
        await engine.enable()
        f.content = List("before", "first")
        f.onRead = {
            f.onRead = nil
            Task { @MainActor in
                f.content.items.append("second")
                engine.localChanged()
            }
        }
        let ok = await engine.flushBeforeQuit()
        XCTAssertTrue(ok)
        XCTAssertEqual(f.content, List("before", "first", "second"))
        XCTAssertEqual(try f.read().content, f.content)
        XCTAssertEqual(engine.lastSynced, f.content)
    }

    @MainActor func testCorruptBaselineCannotBeBypassedByManualSyncOrFlush() async throws {
        let f = try Fixture()
        defer { f.clean() }
        f.defaults.set(Data("broken".utf8), forKey: f.config.defaultsKeyPrefix + "lastSynced")
        let engine = f.make()
        await engine.start(enabled: true)
        await engine.syncNow()
        let ok = await engine.flushBeforeQuit()
        XCTAssertFalse(ok)
        if case .error = engine.status {} else { XCTFail("损坏基线应阻止同步") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
        XCTAssertEqual(f.defaults.data(forKey: f.config.defaultsKeyPrefix + "lastSynced"), Data("broken".utf8))
    }

    @MainActor func testInvalidLocationAndPlaceholderCannotBeOverwritten() async throws {
        let f = try Fixture()
        defer { f.clean() }
        for name in ["", "../config.json", ".", "/", "folder/file", "a\0b"] {
            var config = Config(fileName: name, driveFolderName: "App", environmentPrefix: "APP")
            config.environment = ["APP_SYNC_DIR": f.root.path]
            do { _ = try await config.location(); XCTFail("无效路径") }
            catch { XCTAssertEqual(error as? SyncEngineError, .invalidConfiguration) }
        }
        let legacy = f.root.appendingPathComponent("Legacy/config.json")
        try f.write(List("legacy"), to: legacy)
        try Data().write(to: f.root.appendingPathComponent(".config.json.icloud"))
        do {
            try await CloudFile<List>(at: f.file).migrateLegacyFolders(from: [legacy])
            XCTFail("不能覆盖占位文件")
        } catch { XCTAssertEqual(error as? CloudFileError, .notDownloaded) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
    }

    @MainActor func testUnknownAndInvalidFormatsRemainByteIdentical() async throws {
        let f = try Fixture()
        defer { f.clean() }
        for version in ["null", "0", "-1", "3"] {
            let raw = Data("{\"format\":\(version),\"config\":{\"items\":[]}}".utf8)
            try raw.write(to: f.file)
            let engine = f.make()
            await engine.enable()
            XCTAssertFalse(engine.enabled)
            if case .error = engine.status {} else { XCTFail("不能接受损坏或未知版本") }
            XCTAssertEqual(try Data(contentsOf: f.file), raw)
            XCTAssertThrowsError(try engine.importBackup(raw, replace: true))
        }
        var invalid = Doc(updatedAt: Date(), device: "local", content: f.content)
        invalid.format = 0
        XCTAssertThrowsError(try invalid.encoded())
    }

    func testVersionPolicyGetsCurrentAndAllConflictsWithOneBase() throws {
        let base = List("before")
        let current = Doc(updatedAt: Date(), device: "a", content: List("A"))
        let other = Doc(updatedAt: Date(), device: "b", content: List("B"))
        let proposed = Doc(updatedAt: Date(), device: "local", content: base)
        let unresolved = SyncDecision(proposed: proposed, confirmation: nil, resolveVersions: nil)
        XCTAssertThrowsError(try unresolved.resolve(base: base, current: current, conflicts: [other]))
        let resolved = SyncDecision(proposed: proposed, confirmation: nil) { original, docs in
            XCTAssertEqual(original, base)
            XCTAssertEqual(docs, [other, current])
            return other
        }
        XCTAssertEqual(try resolved.resolve(base: base, current: current, conflicts: [other]), other)
    }
}

extension SyncEngineTests {
    @MainActor func testLocalEditInvalidatesConfirmationEvenBeforeEnabling() async throws {
        let f = try Fixture()
        defer { f.clean() }
        try f.write(List("cloud"))
        let engine = f.make()
        await engine.enable()
        f.content = List("changed")
        engine.localChanged()
        await engine.resolve(.useCloud)
        XCTAssertEqual(engine.status, .awaitingChoice)
        XCTAssertFalse(engine.enabled)
        XCTAssertEqual(f.content, List("changed"))
        XCTAssertEqual(try f.read().content, List("cloud"))
        await engine.resolve(.merge)
        XCTAssertEqual(f.content, List("changed", "cloud"))
        XCTAssertTrue(engine.enabled)
    }

    @MainActor func testDeletedCloudFileIsNotRecreatedByRetryOrRestart() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let engine = f.make()
        await engine.enable()
        try f.write(List("cloud"))
        f.content = List("changed")
        await engine.syncNow()
        XCTAssertNotNil(engine.pending)
        try FileManager.default.removeItem(at: f.file)
        await engine.resolve(.useLocal)
        await engine.syncNow()
        let flushed = await engine.flushBeforeQuit()
        XCTAssertFalse(flushed)
        let restarted = f.make()
        await restarted.start(enabled: true)
        if case .error = restarted.status {} else { XCTFail("缺失文件应暂停同步") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
        XCTAssertEqual(f.content, List("changed"))
        restarted.disable()
        await restarted.enable()
        XCTAssertTrue(restarted.enabled)
        XCTAssertEqual(try f.read().content, List("changed"))
    }

    @MainActor func testRestoredSwitchWithoutBaselineCannotRecreateDeletedFile() async throws {
        let f = try Fixture()
        defer { f.clean() }
        try f.write(List("cloud"))
        let engine = f.make()
        await engine.start(enabled: true)
        XCTAssertNotNil(engine.pending)
        try FileManager.default.removeItem(at: f.file)
        await engine.resolve(.useLocal)
        await engine.syncNow()
        let flushed = await engine.flushBeforeQuit()
        XCTAssertFalse(flushed)
        let restarted = f.make()
        await restarted.start(enabled: true)
        XCTAssertNil(restarted.lastSynced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
        XCTAssertEqual(f.content, List("local"))
    }

    @MainActor func testIndependentBaselineForEachFileAndOverride() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let first = f.make()
        await first.enable()
        let other = f.root.appendingPathComponent("other", isDirectory: true)
        let originalKey = f.config.defaultsKeyPrefix
        f.config.environment = ["FRIT_TEST_SYNC_DIR": other.path]
        XCTAssertNotEqual(originalKey, f.config.defaultsKeyPrefix)
        let otherFile = other.appendingPathComponent("config.json")
        try f.write(List("other"), to: otherFile)
        let second = f.make()
        await second.start(enabled: true)
        XCTAssertEqual(second.status, .awaitingChoice)
        XCTAssertNil(second.lastSynced)
        XCTAssertEqual(f.content, List("local"))
        XCTAssertEqual(try f.read(otherFile).content, List("other"))
        second.disable()
        XCTAssertNotNil(f.defaults.data(forKey: originalKey + "lastSynced"))
        var another = Config(fileName: "other.json", driveFolderName: "Current", environmentPrefix: "FRIT_TEST")
        another.environment = f.config.environment
        XCTAssertNotEqual(another.defaultsKeyPrefix, f.config.defaultsKeyPrefix)
    }

    func testConfirmationUsesOriginalVersionsAndFrozenResult() throws {
        let local = Doc(updatedAt: Date(), device: "local", content: List("local"))
        let old = Doc(updatedAt: Date(), device: "old", content: List("A"))
        let newer = Doc(updatedAt: Date(), device: "new", content: List("B"))
        let merged = Doc(updatedAt: Date(), device: "resolver", content: List("A", "B"))
        let request = SyncChoiceRequired(local: local.content, remote: merged, current: nil, conflicts: [old, newer])
        let confirmed = SyncDecision(proposed: local, confirmation: (request, .useCloud)) { _, _ in
            XCTFail("原始版本未变，不重复合并")
            return old
        }
        XCTAssertEqual(try confirmed.resolve(base: nil, current: nil, conflicts: [newer, old]), merged)
        let modified = SyncDecision(proposed: local, confirmation: (request, .useCloud)) { _, _ in merged }
        XCTAssertThrowsError(try modified.resolve(base: nil, current: nil, conflicts: [old])) {
            XCTAssertTrue($0 is SyncChoiceRequired<List>)
        }
    }
}
