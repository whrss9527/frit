import Foundation
import FritCore

/// 用户确认针对所看到的那份文档。确认期间远端若又变了，重新展示选择，不能按旧决定覆盖它。
struct SyncChoiceRequired<C: SyncContent>: Error {
    let local: C
    let remote: SyncDocument<C>
    let current: SyncDocument<C>?
    let conflicts: [SyncDocument<C>]

    // 文件版本枚举顺序不固定。比较原始文档，避免再次调用可能生成新时间戳的合并器。
    func matches(_ document: SyncDocument<C>?, _ versions: [SyncDocument<C>]) -> Bool {
        guard current == document, conflicts.count == versions.count else { return false }
        var remaining = conflicts
        for version in versions {
            guard let index = remaining.firstIndex(of: version) else { return false }
            remaining.remove(at: index)
        }
        return true
    }
}

struct SyncDecision<C: SyncContent>: Sendable {
    typealias Document = SyncDocument<C>
    let proposed: Document
    let confirmation: (request: SyncChoiceRequired<C>, choice: SyncEngine<C>.Choice)?
    var allowCreation = false
    let resolveVersions: SyncConfiguration<C>.VersionResolver?

    func resolve(base: C?, current: Document?, conflicts: [Document]) throws -> Document {
        let remote: Document?
        let confirmed = confirmation?.request.matches(current, conflicts) == true
        if confirmed {
            remote = confirmation?.request.remote
        } else if conflicts.isEmpty {
            remote = current
        } else {
            let documents = conflicts + (current.map { [$0] } ?? [])
            if let resolveVersions {
                remote = try resolveVersions(base, documents)
            } else {
                guard let newest = Document.newest(documents),
                      documents.allSatisfy({ $0.content == newest.content }) else {
                    throw SyncEngineError.unresolvedVersions
                }
                remote = newest
            }
        }
        guard let remote else {
            // 提示框所指的云端文件已删除，不能把旧副本自动写回。
            guard allowCreation, base == nil, confirmation == nil else { throw CocoaError(.fileReadNoSuchFile) }
            return proposed
        }
        let local = proposed.content
        let request = SyncChoiceRequired(local: local, remote: remote, current: current, conflicts: conflicts)
        if let confirmation {
            guard confirmed, confirmation.request.local == local else { throw request }
            switch confirmation.choice {
            case .useCloud: return remote
            case .useLocal: return proposed
            case .merge:
                return document(for: local.merging(cloud: remote.content), remote: remote)
            }
        }
        if remote.content == local { return remote }
        guard let base else {
            if SyncRules.needsChoice(remote: remote.content, local: local) { throw request }
            return proposed
        }
        if !SyncRules.shouldPush(local: local, lastSynced: base) { return remote }
        if !SyncRules.shouldApply(remote: remote.content, local: local, lastSynced: base) { return proposed }
        guard let merged = local.reconcile(remote: remote.content, base: base) else {
            throw request
        }
        return document(for: merged, remote: remote)
    }

    private func document(for content: C, remote: Document) -> Document {
        if content == remote.content { return remote }
        var result = proposed
        result.content = content
        return result
    }
}
