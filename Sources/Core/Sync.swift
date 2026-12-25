import Foundation

public struct SyncReport: Equatable {
    public var uploaded = 0, downloaded = 0, deletedOnServer = 0, movedToTrash = 0, conflicts = 0, skipped = 0
}

/// Raised before anything is deleted, so an emptied folder on one side cannot silently empty the other.
public struct ManyDeletions: LocalizedError {
    public let local: Int, remote: Int
    public var errorDescription: String? { "这次同步会把本机 \(local) 个文件移到废纸篓，并从服务器删除 \(remote) 个文件。" }
}

private struct SyncState: Codable {
    struct Entry: Codable { var sha: String, size: Int, modified: Double, tag: String }
    var server: String
    var entries: [String: Entry] = [:]
}

/// Compares each file with what both sides held after the last sync. Nothing is lost: a conflicting local copy goes to
/// `conflicts/`, a file deleted elsewhere goes to the Trash, and an edit always beats a deletion.
public func sync(_ library: Library, with dav: WebDAV, allowManyDeletions: Bool = false, progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> SyncReport {
    let stateURL = library.url("sync.json")
    let server = dav.base.absoluteString
    var state = (try? JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL))) ?? SyncState(server: server)
    if state.server != server { state = SyncState(server: server) }
    var report = SyncReport()

    try await dav.prepare()
    var remote = try await dav.list()

    func stat(_ path: String) throws -> (size: Int, modified: Double) {
        let a = try FileManager.default.attributesOfItem(atPath: library.url(path).path)
        return (a[.size] as? Int ?? 0, (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }
    var local: [String: String] = [:]
    for folder in Layout.folders {
        for name in try FileManager.default.contentsOfDirectory(atPath: library.url(folder).path) {
            let path = "\(folder)/\(name)"
            guard Layout.isValid(path) else { continue }
            let s = try stat(path)
            if let e = state.entries[path], e.size == s.size, e.modified == s.modified { local[path] = e.sha }
            else { local[path] = try Layout.sha(library.url(path)) }
        }
    }

    // Some servers cut long listings short, so check a missing file by name before believing it was deleted.
    for path in state.entries.keys where remote[path] == nil && local[path] != nil { remote[path] = try await dav.tag(path) }

    let known = state.entries
    let trashing = known.filter { remote[$0.key] == nil && local[$0.key] == $0.value.sha }.count
    let deleting = known.filter { local[$0.key] == nil && remote[$0.key] != nil && WebDAV.same(remote[$0.key], $0.value.tag) }.count
    let gone = trashing + deleting
    if !allowManyDeletions, gone > 1, gone == known.count || (gone >= 5 && gone * 3 >= known.count) {
        throw ManyDeletions(local: trashing, remote: deleting)
    }

    func saveState() throws { try JSONEncoder().encode(state).write(to: stateURL, options: .atomic) }
    defer { try? saveState() }

    func record(_ path: String, _ sha: String, _ tag: String) throws {
        let s = try stat(path)
        state.entries[path] = .init(sha: sha, size: s.size, modified: s.modified, tag: tag)
    }

    func push(_ path: String, replacing: String?) async throws {
        // Upload a clone, so an edit made during the upload cannot mix into it.
        let clone = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: clone) }
        let before = try stat(path)
        try FileManager.default.copyItem(at: library.url(path), to: clone)
        let sha = try Layout.sha(clone)
        guard let tag = try await dav.upload(clone, to: path, replacing: replacing) else {
            // Someone else wrote it first.
            if let now = try await dav.tag(path) { try await merge(path, sha, now, retry: false) } else { report.skipped += 1 }
            return
        }
        state.entries[path] = .init(sha: sha, size: before.size, modified: before.modified, tag: tag)
        report.uploaded += 1
    }

    /// The server's copy is new or changed; `mine` is the local hash, if there is a local file.
    func merge(_ path: String, _ mine: String?, _ tag: String, retry: Bool = true) async throws {
        let temp = try await dav.download(path)
        defer { try? FileManager.default.removeItem(at: temp) }
        let theirs = try Layout.sha(temp)
        if theirs == mine { return try record(path, theirs, tag) }
        let last = state.entries[path]?.sha
        if theirs == last, mine != nil, retry { return try await push(path, replacing: tag) }
        let intact = path.hasPrefix("files/") ? Layout.isPDF(temp) : (try? Layout.decode(temp)) != nil
        guard intact else { report.skipped += 1; return }
        let conflict = mine != nil && mine != last
        guard try await library.install(temp, at: path, expected: mine, keepCopy: conflict) else { report.skipped += 1; return }
        try record(path, theirs, tag)
        if conflict { report.conflicts += 1 } else { report.downloaded += 1 }
    }

    // "files/" sorts before "items/", so a PDF is always there before the entry that names it.
    let paths = Set(local.keys).union(remote.keys).union(known.keys).sorted()
    for (n, path) in paths.enumerated() {
        try Task.checkCancellation()
        if n % 20 == 19 { try saveState() }
        await progress("正在同步 \(n + 1)/\(paths.count)")
        let last = known[path]
        switch (local[path], remote[path]) {
        case (nil, nil):
            state.entries[path] = nil
        case (let mine?, nil):
            if mine == last?.sha {
                if try await library.discard(path, expected: mine) { state.entries[path] = nil; report.movedToTrash += 1 } else { report.skipped += 1 }
            } else { try await push(path, replacing: nil) }
        case (nil, let theirs?):
            if let last, WebDAV.same(theirs, last.tag) {
                if try await dav.delete(path, tag: theirs) { state.entries[path] = nil; report.deletedOnServer += 1 } else { report.skipped += 1 }
            } else { try await merge(path, nil, theirs) }
        case (let mine?, let theirs?):
            let remoteChanged = !WebDAV.same(theirs, last?.tag)
            if remoteChanged { try await merge(path, mine, theirs) }
            else if mine != last?.sha { try await push(path, replacing: theirs) }
        }
    }

    // shortcut: fills tags the server left out of its PUT replies; an edit made elsewhere within these seconds would be missed until its next change
    if state.entries.values.contains(where: { $0.tag.isEmpty }) {
        let now = try await dav.list()
        for (path, e) in state.entries where e.tag.isEmpty { state.entries[path]?.tag = now[path] ?? "" }
    }
    try saveState()
    return report
}
