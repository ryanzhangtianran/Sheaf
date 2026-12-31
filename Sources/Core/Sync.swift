import Foundation

public struct SyncReport: Equatable {
    public var uploaded = 0, downloaded = 0, deletedOnServer = 0, movedToTrash = 0, conflicts = 0, skipped = 0
    /// Files the server refuses because of their size.
    public var tooLarge: [String] = []
    /// Files the server turned down for another reason. They are tried again the next time.
    public var refused: [String] = []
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
/// `conflicts/`, a file deleted elsewhere goes to the Trash, and an edit always beats a deletion, for an entry together with its PDFs.
public func sync(_ library: Library, with dav: WebDAV, allowManyDeletions: Bool = false, progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> SyncReport {
    try await Syncer(library, dav).run(allowManyDeletions, progress)
}

extension Item {
    /// Two versions of one entry, this one from the server. Notes, tags and the like of both are kept, as the app itself also
    /// writes to entries when it looks papers up. `lost`: something else was changed on both sides, and only this side's is in it.
    func joined(with mine: Item) -> (item: Item, lost: Bool) {
        var all = self
        all.complete(from: mine)
        all.tags += mine.tags.filter { !all.tags.contains($0) }
        all.collections += mine.collections.filter { !all.collections.contains($0) }
        all.files += mine.files.filter { f in !all.files.contains { $0.id == f.id } }
        if notes.isEmpty || mine.notes.contains(notes) { all.notes = mine.notes } else if !mine.notes.isEmpty, !notes.contains(mine.notes) { all.notes += "\n\n———\n\n" + mine.notes }
        if published == nil, let p = mine.published { all.found(p) }
        if let wrong = mine.dismissed, wrong.label == published?.label { all.dismissPublication() }
        var rest = mine
        rest.complete(from: all)
        (rest.tags, rest.collections, rest.files, rest.notes, rest.published, rest.dismissed) = (all.tags, all.collections, all.files, all.notes, all.published, all.dismissed)
        return (all, rest != all)
    }
}

/// One sync. As an actor it can wait for several transfers at once while its bookkeeping stays one step at a time.
private actor Syncer {
    let library: Library, dav: WebDAV, stateURL: URL
    var state: SyncState
    var report = SyncReport()
    /// PDFs changed since the last sync, by a highlight say. Their entries are not deleted, though nothing in those changed.
    var edited: Set<String> = []

    init(_ library: Library, _ dav: WebDAV) {
        (self.library, self.dav, stateURL) = (library, dav, library.url("sync.json"))
        let server = dav.base.absoluteString
        let saved = try? JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL))
        state = saved?.server == server ? saved! : SyncState(server: server)
    }

    func stat(_ path: String) throws -> (size: Int, modified: Double) {
        let a = try FileManager.default.attributesOfItem(atPath: library.url(path).path)
        return (a[.size] as? Int ?? 0, (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }

    func saveState() throws { try JSONEncoder().encode(state).write(to: stateURL, options: .atomic) }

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
        // A damaged file must not replace the good one on the server. That one comes back instead.
        guard Self.isIntact(clone, path) else {
            if let replacing { try await merge(path, sha, replacing, retry: false) } else { report.skipped += 1 }
            return
        }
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
        guard Self.isIntact(temp, path) else { report.skipped += 1; return }
        var conflict = mine != nil && mine != last, joined = false
        if conflict, path.hasPrefix("items/"), let old = try? Layout.decode(library.url(path)), var new = try? Layout.decode(temp) {
            new.id = old.id  // it was read from a temporary name
            let both = new.joined(with: old)
            conflict = both.lost
            if both.item != new { try Layout.encode(both.item).write(to: temp); joined = true }
        }
        guard try await library.install(temp, at: path, expected: mine, keepCopy: conflict) else { report.skipped += 1; return }
        try record(path, theirs, tag)
        if conflict { report.conflicts += 1 } else { report.downloaded += 1 }
        if joined {
            state.entries[path]?.size = -1  // the local file is no longer what the server has
            if retry { try await push(path, replacing: tag) }
        }
    }

    static func isIntact(_ file: URL, _ path: String) -> Bool { path.hasPrefix("files/") ? Layout.isPDF(file) : (try? Layout.decode(file)) != nil }

    func run(_ allowManyDeletions: Bool, _ progress: @escaping @MainActor (String) -> Void) async throws -> SyncReport {
        try await dav.prepare()
        var remote = try await dav.list()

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

        edited = Set(known.filter { path, last in
            path.hasPrefix("files/") && (local[path].map { $0 != last.sha } ?? remote[path].map { !WebDAV.same($0, last.tag) } ?? false)
        }.keys)

        defer { try? saveState() }
        let paths = Set(local.keys).union(remote.keys).union(known.keys).sorted()
        var done = 0
        // PDFs arrive before the entry that names them and go after it. By then it is clear whether the entry stays.
        let leaving = Set(paths.filter { path in
            guard path.hasPrefix("files/"), let last = known[path], (local[path] == nil) != (remote[path] == nil) else { return false }
            return local[path].map { $0 == last.sha } ?? WebDAV.same(remote[path], last.tag)
        })
        for step in [paths.filter { $0.hasPrefix("files/") && !leaving.contains($0) }, paths.filter { $0.hasPrefix("items/") }, leaving.sorted()] {
            var waiting = step[...]
            try await withThrowingTaskGroup(of: Void.self) { group in
                func startNext() {
                    guard let path = waiting.popFirst() else { return }
                    let (mine, theirs) = (local[path], remote[path])
                    group.addTask { try await self.attempt(path, mine, theirs) }
                }
                for _ in 0..<Self.transfers { startNext() }
                while try await group.next() != nil {
                    done += 1
                    if done % 20 == 0 { try saveState() }
                    await progress("正在同步 \(done)/\(paths.count)")
                    startNext()
                }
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

    /// Few enough not to trip the limits of shared servers.
    static let transfers = 4

    /// One refused file must not hold up all the others.
    func attempt(_ path: String, _ mine: String?, _ theirs: String?) async throws {
        do { try await settle(path, mine, theirs) } catch let e as Refused { if e.code == 413 { report.tooLarge.append(path) } else { report.refused.append(path) } }
        catch is CocoaError where mine != nil && !FileManager.default.fileExists(atPath: library.url(path).path) { report.skipped += 1 }  // deleted here since the sync began
    }

    func namesEditedPDF(_ path: String, in entry: URL) -> Bool {
        path.hasPrefix("items/") && !edited.isEmpty && (try? Layout.decode(entry))?.files.contains { edited.contains("files/\($0.id).pdf") } == true
    }

    /// The entry is gone here, so only the server can say which PDFs it had.
    func namesEditedPDFOnServer(_ path: String) async throws -> Bool {
        guard path.hasPrefix("items/"), !edited.isEmpty else { return false }
        let temp = try await dav.download(path)
        defer { try? FileManager.default.removeItem(at: temp) }
        return namesEditedPDF(path, in: temp)
    }

    func settle(_ path: String, _ mine: String?, _ theirs: String?) async throws {
        try Task.checkCancellation()
        let last = state.entries[path]
        switch (mine, theirs) {
        case (nil, nil):
            state.entries[path] = nil
        case (let mine?, nil):
            if mine == last?.sha, await !library.lists(path), !namesEditedPDF(path, in: library.url(path)) {
                if try await library.discard(path, expected: mine) { state.entries[path] = nil; report.movedToTrash += 1 } else { report.skipped += 1 }
            } else { try await push(path, replacing: nil) }
        case (nil, let theirs?):
            if let last, WebDAV.same(theirs, last.tag), await !library.lists(path), try await !namesEditedPDFOnServer(path) {
                if try await dav.delete(path, tag: theirs) { state.entries[path] = nil; report.deletedOnServer += 1 } else { report.skipped += 1 }
            } else { try await merge(path, nil, theirs) }
        case (let mine?, let theirs?):
            let remoteChanged = !WebDAV.same(theirs, last?.tag)
            if remoteChanged { try await merge(path, mine, theirs) }
            else if mine != last?.sha { try await push(path, replacing: theirs) }
        }
    }
}
