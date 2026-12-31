import Combine
import Core
import Security
import SwiftUI

enum Place: Hashable { case all, collection(String), search }

@MainActor
final class AppModel: ObservableObject {
    let library: Library
    let pdf: PDFSession

    @Published var place: Place? = .all { didSet { selection = []; sorted = nil } }
    @Published var selection: Set<String> = []
    /// Open PDFs, see Tabs.swift. `active` is nil when the library is in front.
    @Published var tabs: [ReaderTab] = [] { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(tabs), forKey: "tabs") } }
    @Published var active: String? { didSet { UserDefaults.standard.set(active, forKey: "activeTab") } }
    var previous: String?
    var closed: [(ReaderTab, Int)] = []
    var hoveredTab: String?
    @Published var held: HeldTabs?
    var tabRoom: CGFloat = 0, tabsScrolled: CGFloat = 0
    @Published var filter = "" { didSet { sorted = nil; searchPDFs(); dropHidden() } }
    /// Whether the filter also looks at the text of the PDFs, and the PDFs it found there.
    @Published var inPDFs = UserDefaults.standard.bool(forKey: "searchPDFs") { didSet { UserDefaults.standard.set(inPDFs, forKey: "searchPDFs"); searchPDFs() } }
    @Published private(set) var foundPDFs: Set<String> = [] { didSet { sorted = nil; dropHidden() } }
    private var searching: Task<Void, Never>?
    @Published var sort = [KeyPathComparator(\Item.added, order: .reverse)] { didSet { sorted = nil } }  // set by clicking a column
    /// `rows`, kept until something it depends on changes: every redraw asks for it.
    private var sorted: [Item]?

    /// Emptying the field ends the search, results included.
    @Published var query = "" { didSet { if query.isEmpty { stopSearch(); (hits, moreHits, hitID) = ([], false, nil) } } }
    @Published var hits: [Hit] = []
    @Published var moreHits = false
    private var page = 0
    @Published var hitID: String?
    /// The collection for papers found online, "" for none.
    @Published var importInto = ""

    /// What is running now, shown next to the tabs. One job at a time.
    @Published var status: String?
    /// The online search and the downloads run beside that job.
    @Published private(set) var finding: String?
    @Published private(set) var downloading: Set<String> = []
    private var online: Task<Void, Never>?, fetching: [URL: Task<URL, Error>] = [:]
    /// Set while the running job may be stopped halfway.
    @Published private(set) var stop: (() -> Void)?
    /// When each entry was last looked up online.
    @Published private(set) var checked = UserDefaults.standard.dictionary(forKey: "checked") as? [String: Date] ?? [:] { didSet { UserDefaults.standard.set(checked, forKey: "checked") } }
    private var checking = false, asked: Set<String> = []
    @Published private(set) var lastSync = UserDefaults.standard.object(forKey: "lastSync") as? Date { didSet { UserDefaults.standard.set(lastSync, forKey: "lastSync") } }
    @Published var message: String?  // a problem, shown above the page until dismissed
    @Published var note: String?  // a result worth a glance, shown next to the tabs for a few seconds
    @Published var manyDeletions: ManyDeletions?
    @Published var confirmDelete = false
    let translator = Translator()
    private var forward: Set<AnyCancellable> = []

    init() {
        let root = ProcessInfo.processInfo.environment["PAPERLITE_HOME"].map { URL(fileURLWithPath: $0) } ?? .applicationSupportDirectory.appending(path: "Sheaf")
        do { library = try Library(root: root) } catch {
            NSAlert(error: error).runModal()
            exit(1)
        }
        pdf = PDFSession(library)
        try? FileManager.default.removeItem(at: Self.seenPDFs)
        library.hasUnsavedEdits = { [pdf] in pdf.hasUnsavedEdits($0) }
        library.didReplace = { [weak self, pdf] path in
            pdf.fileWasReplaced(path)
            if let self, let shown = self.shownEntry, path == "items/\(shown).json" { EditField.endEditing() }
        }
        pdf.onSelection = { [weak self] selected in
            guard let self else { return }
            guard let selected, let at = self.pdf.selectionRect else { return self.translator.close() }
            let text = selected.string ?? ""
            let translate = text.count <= 3000 && text.contains(where: \.isLetter) && UserDefaults.standard.object(forKey: "translateSelection") as? Bool ?? true
            self.translator.selected = true
            self.translator.start(translate ? Passage(selected) : nil, at: at)
        }
        pdf.onScroll = { [weak self] in if let self, self.translator.anchor != nil, let at = self.pdf.selectionRect { self.translator.anchor = at } }
        pdf.onError = { [weak self] in self?.message = $0.localizedDescription }
        library.$items.sink { [weak self] _ in self?.sorted = nil }.store(in: &forward)
        library.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
            DispatchQueue.main.async {  // after the change
                self?.dropStaleTabs()
                if let self, self.selection.count > 1 { self.dropHidden() }  // a single one may be being edited
            }
        }.store(in: &forward)
        pdf.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &forward)
        if !library.unreadable.isEmpty { message = "有 \(library.unreadable.count) 个条目文件无法读取，已原样保留：\(library.unreadable.prefix(5).joined(separator: ", "))" }
        // Tabs come back as they were left.
        let front = UserDefaults.standard.string(forKey: "activeTab")
        tabs = (UserDefaults.standard.data(forKey: "tabs").flatMap { try? JSONDecoder().decode([ReaderTab].self, from: $0) } ?? []).filter { file($0) != nil }
        select(front)
        let d = UserDefaults.standard
        if d.bool(forKey: "syncAtLaunch"), d.string(forKey: "davServer")?.isEmpty == false { DispatchQueue.main.async { self.syncNow() } }  // once the window is there
    }

    var rows: [Item] {
        if let sorted { return sorted }
        let rows = library.items.values.filter { item in
            if case .collection(let path) = place, !item.collections.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { return false }
            return filter.isEmpty || item.matches(filter) || item.files.contains { foundPDFs.contains($0.id) }
        }.sorted(using: sort + [KeyPathComparator(\.added, order: .reverse), KeyPathComparator(\.id)])
        sorted = rows
        return rows
    }

    /// What is not in the list is not selected: an export or a deletion would leave it out without a word.
    private func dropHidden() { if !selection.isEmpty { selection.formIntersection(rows.map(\.id)) } }

    /// Collections made by hand, which may be empty. The others exist because an entry is in them.
    // shortcut: an empty one is only known on this Mac, give them a file in the library if they should sync
    @Published private var made = UserDefaults.standard.stringArray(forKey: "collections") ?? [] { didSet { UserDefaults.standard.set(made, forKey: "collections") } }

    /// Every collection and its parents, with the number of entries in it.
    var collectionCounts: [String: Int] {
        func withParents(_ paths: [String]) -> Set<String> {
            Set(paths.flatMap { path in
                let parts = path.components(separatedBy: "/")
                return (1...parts.count).map { parts.prefix($0).joined(separator: "/") }
            })
        }
        var counts = Dictionary(uniqueKeysWithValues: withParents(made).map { ($0, 0) })
        for item in library.items.values { for path in withParents(item.collections) { counts[path, default: 0] += 1 } }
        return counts
    }

    /// The list stays as it is, so that its entries can be dragged into the new collection.
    func makeCollection(_ name: String, in parent: String) {
        guard let name = collectionPaths(name).first else { return }
        let path = parent.isEmpty ? name : "\(parent)/\(name)"
        if !made.contains(path) { made.append(path) }
    }

    /// Only for one without entries.
    func removeCollection(_ path: String) {
        made.removeAll { $0 == path || $0.hasPrefix(path + "/") }
        if case .collection(let shown) = place, collectionCounts[shown] == nil { place = .all }
    }
    var collections: [String] { collectionCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    var current: Item? { selection.count == 1 ? library.items[selection.first!] : nil }
    /// The one in the info column, where it may be being edited.
    private var shownEntry: String? { active.flatMap { id in tabs.first { $0.id == id }?.item } ?? current?.id }
    var selected: [Item] { rows.filter { selection.contains($0.id) } }
    var hit: Hit? { hits.first { $0.id == hitID } }

    func flash(_ text: String) {
        note = text
        Task { try? await Task.sleep(for: .seconds(8)); if self.note == text { self.note = nil } }
    }

    func attempt(_ work: () throws -> Void) { do { try work() } catch { message = error.localizedDescription } }

    func edit(_ id: String, _ change: (inout Item) -> Void) {
        guard var item = library.items[id] else { return }
        change(&item)
        attempt { try library.save(item) }
    }

    /// The selected text, or the whole page.
    func translatePDF() {
        guard let passage = pdf.passageToTranslate, passage.hasWords else { return flash("这里没有可翻译的文字") }
        translator.selected = pdf.selectionRect != nil
        translator.start(passage, at: pdf.selectionRect ?? CGRect(x: pdf.view.bounds.midX, y: 4, width: 0, height: 0))
    }

    private static let busy = "等它完成后再试"

    func run(_ label: String, stoppable: Bool = false, _ work: @escaping () async throws -> Void) {
        if let status { message = "\(status)。\(Self.busy)" + (stop == nil ? "" : "，也可以先停止它"); return }
        status = label
        message = nil
        let task = Task {
            do { try await work() } catch let e as ManyDeletions { manyDeletions = e } catch { if !Task.isCancelled { message = error.localizedDescription } }
            status = nil
            stop = nil
            if message?.contains(Self.busy) == true { message = nil }
        }
        if stoppable { stop = { task.cancel() } }
    }

    private func searchPDFs() {
        searching?.cancel()
        guard inPDFs, !filter.isEmpty else { if !foundPDFs.isEmpty { foundPDFs = [] }; return }
        searching = Task { [filter, folder = library.url("files")] in
            try? await Task.sleep(for: .milliseconds(200))  // while typing
            guard !Task.isCancelled else { return }
            let found = await Task.detached { pdfs(in: folder, containing: filter) }.value
            guard !Task.isCancelled else { return }
            foundPDFs = found ?? []
            if found == nil, library.items.values.contains(where: { !$0.files.isEmpty }) { flash("聚焦（Spotlight）还没有索引这些 PDF，暂时搜不到全文") }
        }
    }

    // MARK: jobs

    /// Runs beside any other job. A new search replaces the one before.
    func search(more: Bool = false) {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        stopSearch()
        message = nil
        finding = "正在检索…"
        online = Task { [query, page = more ? page + 1 : 0, old = more ? hits : []] in
            @MainActor func show(_ new: [Hit], more: Bool) {
                var seen = Set(old.map(\.id))
                self.hits = old + new.filter { seen.insert($0.id).inserted }
                (self.page, self.moreHits) = (page, more)
            }
            do {
                let found = try await Search.shared.everywhere(query, page: page) { new in
                    guard !new.isEmpty, !Task.isCancelled else { return }
                    show(new, more: true)
                    self.finding = "正在检索 IEEE…"
                }
                guard !Task.isCancelled else { return }
                show(found.hits, more: found.more)
                if let site = found.failed.first { self.flash("\(site.rawValue) 没有回应") } else if found.hits.isEmpty { self.flash("没有找到结果") }
            } catch {
                guard !Task.isCancelled else { return }  // `finding` belongs to the next search by now
                self.message = error.localizedDescription
            }
            self.finding = nil
        }
    }

    func stopSearch() {
        online?.cancel()
        finding = nil
    }

    func add(_ hit: Hit) {
        guard library.existing(hit.item) == nil else { return }
        var item = hit.item
        if collectionCounts[importInto] != nil { item.collections = [importInto] }
        attempt {
            try library.save(item)
            downloadPDF(item)
            checkByItself()
        }
    }

    /// Several can run at once, and beside any other job.
    func downloadPDF(_ item: Item) {
        guard downloading.insert(item.id).inserted else { return }
        Task {
            defer { downloading.remove(item.id) }
            do {
                let file = try await pdf(of: item)
                guard library.items[item.id] != nil else { return }  // deleted in the meantime
                try library.attach(file, name: "\(item.arxiv.replacingOccurrences(of: "/", with: "-")).pdf", to: item.id)
            } catch { message = "“\(item.shownTitle)”的 PDF 没有下载成功：\(error.localizedDescription)。条目已在库中，可以在它的信息栏里点“下载 PDF”重试。" }
        }
    }

    /// The PDF from arXiv, in a folder that is emptied at launch: what has been looked at is not downloaded again for an import.
    func pdf(of item: Item, started: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> URL {
        guard let url = item.arxivPDF else { throw Failure("arXiv 上没有这篇的 PDF") }
        let file = seen(item)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        if let running = fetching[file] { return try await running.value }
        let task = Task {
            let temp = try await Search.shared.downloadPDF(url, started: started)
            try FileManager.default.createDirectory(at: Self.seenPDFs, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: temp, to: file)
            return file
        }
        fetching[file] = task
        defer { if fetching[file] == task { fetching[file] = nil } }
        return try await task.value
    }

    /// Another result is being looked at. An import still needs the file.
    func stopLooking(at item: Item) {
        if !downloading.contains(item.id) { fetching.removeValue(forKey: seen(item))?.cancel() }
    }

    private static let seenPDFs = FileManager.default.temporaryDirectory.appending(path: "Sheaf PDFs")
    private func seen(_ item: Item) -> URL { Self.seenPDFs.appending(path: item.arxiv.replacingOccurrences(of: "/", with: "-") + ".pdf") }

    /// What was dropped on a collection: files, or entries from the list. An entry that is part of the selection brings the rest along.
    func drop(_ dropped: [Dropped], into collection: String) {
        var urls: [URL] = [], ids: Set<String> = []
        for d in dropped {
            switch d {
            case .file(let url): urls.append(url)
            case .entry(let id): ids.formUnion(selection.contains(id) ? selection : [id])
            }
        }
        if !urls.isEmpty { addPDFs(urls, into: collection) }
        file(ids, into: collection)
    }

    func file(_ ids: Set<String>, into collection: String) {
        let ids = ids.intersection(library.items.keys)  // any text can be dropped
        let new = ids.filter { library.items[$0]?.collections.contains(collection) == false }
        for id in new { edit(id) { $0.collections.append(collection) } }
        if !ids.isEmpty { flash(new.isEmpty ? "已经在这个分类里了" : "\(new.count) 篇已加入“\(collection.components(separatedBy: "/").last!)”") }
    }

    /// Attaches to `id`, or makes one new entry per PDF and looks up what it is. New ones go into `collection`, or else the one being shown.
    func addPDFs(_ urls: [URL], to id: String? = nil, into collection: String? = nil) {
        var new: [String] = [], shown: String?
        if case .collection(let path) = place { shown = path }
        for url in urls {
            attempt {
                if let id { return try library.attach(url, name: url.lastPathComponent, to: id) }
                guard Layout.isPDF(url) else { throw Failure("“\(url.lastPathComponent)”不是 PDF 文件") }
                var item = Item()
                item.title = url.deletingPathExtension().lastPathComponent
                item.collections = [collection ?? shown].compactMap { $0 }
                try library.save(item)
                try library.attach(url, name: url.lastPathComponent, to: item.id)
                new.append(item.id)
            }
        }
        guard !new.isEmpty else { return }
        Task {
            while status != nil { try? await Task.sleep(for: .milliseconds(300)) }  // another job may be running
            identify(new.compactMap { library.items[$0] })
        }
    }

    /// Fills in title, authors and so on from the arXiv number, DOI or title in the PDF.
    func identify(_ items: [Item]) {
        let todo = items.filter(\.canBeCompleted)
        guard !todo.isEmpty else { return }
        run("正在识别 PDF…", stoppable: true) { [library] in
            defer { self.checkByItself() }
            var found: [String: Item] = [:], done = 0
            let failed = try await self.complete(todo) { id, item in
                done += 1
                self.status = "正在识别 PDF \(done)/\(todo.count)"
                found[id] = item
            }
            let twice = found.filter { id, item in library.items.values.contains { $0.id != id && $0.isSamePaper(as: item) } }.count
            if let problem = failed.values.first { throw Failure("有 \(failed.count) 个 PDF 没有查到：\(problem.localizedDescription)。稍后可以右键点它们，选“补全文献信息”重试。") }
            self.flash((found.isEmpty ? "没有查到这是哪篇文章" : "识别出 \(found.count) 篇" + (found.count < todo.count ? "，\(todo.count - found.count) 篇没有查到" : "")) + (twice > 0 ? "，其中 \(twice) 篇在库里有重复" : ""))
        }
    }

    private func complete(_ todo: [Item], settled: (String, Item?) -> Void) async throws -> [String: Error] {
        let known = await Task.detached { [library] in Dictionary(uniqueKeysWithValues: todo.map { item in (item.id, autoreleasepool { clues(in: library.url(item.files[0]), name: item.files[0].name) }) }) }.value
        let failed = try await Search.shared.identify(known) { id, item in
            if let item {
                if self.shownEntry == id { EditField.endEditing() }  // or the next keystroke would bring the old text back
                self.edit(id) { $0.complete(from: item) }
            }
            settled(id, item)
        }
        for (id, clue) in known where failed[id] == nil && !clue.made.isEmpty && library.items[id]?.isUndated == true { edit(id) { $0.date = clue.made } }
        return failed
    }

    func importFromZotero() {
        var folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Zotero")
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("zotero.sqlite").path) {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.message = "选择 Zotero 数据文件夹（里面有 zotero.sqlite）"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            folder = url
        }
        run("正在从 Zotero 导入…") { [folder, root = library.root] in
            defer { try? self.library.reload(); self.checkByItself() }
            let r = try await Task.detached { try importZotero(from: folder, into: root) }.value
            let missing = r.problems.filter { $0.hasPrefix("本机没有这个 PDF") }.count, other = r.problems.count - missing
            self.flash((r.items > 0 ? "导入 \(r.items) 篇、\(r.pdfs) 个 PDF" : r.pdfs > 0 ? "补上 \(r.pdfs) 个 PDF" : "Zotero 里没有新文献")
                + (r.skippedDeleted > 0 ? "，\(r.skippedDeleted) 篇在这里删过，没有再导入" : "") + (missing > 0 ? "，\(missing) 个 PDF 本机没有" : "") + (other > 0 ? "，\(other) 处不完整" : ""))
        }
    }

    func install(_ new: Release) {
        run("正在更新到 \(new.version)…") {
            let app = Bundle.main.bundleURL
            try await new.install(over: app)
            guard self.pdf.saveOrGiveUp() else { return self.flash("新版已装好，下次打开时生效") }
            let opener = Process()  // outlives this app and opens the new one once it has quit
            (opener.executableURL, opener.arguments) = (URL(fileURLWithPath: "/bin/sh"), ["-c", "while kill -0 $0 2>/dev/null; do sleep 0.2; done; open \"$1\"", "\(ProcessInfo.processInfo.processIdentifier)", app.path])
            try opener.run()
            NSApp.terminate(nil)
        }
    }

    func syncNow(allowManyDeletions: Bool = false) {
        guard pdf.save() else { return }
        let d = UserDefaults.standard
        guard let server = d.string(forKey: "davServer"), !server.isEmpty else { message = "请先在“设置”（⌘,）里填写 WebDAV 地址"; return }
        run("正在连接 WebDAV…") {
            let dav = try WebDAV(server: server, user: d.string(forKey: "davUser") ?? "", password: Keychain.read())
            defer { dav.close() }
            let r = try await sync(self.library, with: dav, allowManyDeletions: allowManyDeletions) { self.status = $0 }
            let done = [("上传", r.uploaded), ("下载", r.downloaded), ("服务器删除", r.deletedOnServer), ("本机移到废纸篓", r.movedToTrash)].filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }
            self.lastSync = Date()
            self.checkByItself()
            self.flash(done.isEmpty ? "已是最新" : "已同步：" + done.joined(separator: "，"))
            var problems: [String] = []
            if r.conflicts > 0 { problems.append("两边都改过的有 \(r.conflicts) 个：已采用服务器版本，本机版本保存在 \(self.library.url("conflicts").path)。") }
            @MainActor func names(_ paths: [String]) -> String {
                let all = self.library.items.values.filter { item in paths.contains("items/\(item.id).json") || item.files.contains { paths.contains("files/\($0.id).pdf") } }.map { "“\($0.shownTitle)”" }.sorted()
                return all.isEmpty ? "" : "：" + all.prefix(5).joined(separator: "、") + (all.count > 5 ? " 等" : "")
            }
            if !r.tooLarge.isEmpty { problems.append("服务器不收这么大的文件，有 \(r.tooLarge.count) 个 PDF 没有上传，其他的都已同步\(names(r.tooLarge))") }
            if !r.refused.isEmpty { problems.append("服务器拒绝了 \(r.refused.count) 个文件，其他的都已同步，下次会再试\(names(r.refused))") }
            if r.skipped > 0 { problems.append("跳过 \(r.skipped) 个，下次同步会再试。") }
            if !problems.isEmpty { self.message = problems.joined(separator: "\n") }  // or a download that failed meanwhile would go unnoticed
        }
    }

    /// The paper being read, else several selected entries, or everything in the list.
    var batch: [Item] { tabs.first { $0.id == active }.flatMap { library.items[$0.item] }.map { [$0] } ?? (selection.count > 1 ? selected : rows) }

    /// One paper is looked up right away, a list in the background.
    func checkPublished(_ items: [Item]) {
        if let item = items.first, items.count == 1 {
            return run("正在查询录用情况…") {
                try await Search.shared.publications(of: items) { self.keep($0, askedAgain: true) }
                self.flash(self.library.items[item.id]?.published.map { "这篇已被 \($0.label) 录用" } ?? "没查到这篇被录用")
            }
        }
        let todo = items.filter { !$0.isPublished }
        guard !todo.isEmpty else { return flash("这些文章都已正式发表") }
        asked.formUnion(todo.map(\.id))
        flash("正在后台查询 \(todo.count) 篇的录用情况")
        checkByItself()
    }

    private func keep(_ results: [String: Publication?], askedAgain: Bool = false) {
        for (id, found) in results {
            if let found { edit(id) { $0.found(found, askedAgain: askedAgain) } }
        }
        checked.merge(results.mapValues { _ in Date() }) { $1 }
    }

    /// After an import or a sync, or when asked. It takes minutes for a large library, so other jobs can run meanwhile,
    /// and what is not answered now is asked again the next time.
    private func checkByItself() {
        guard !checking else { return }  // it picks up what has been added since
        checking = true
        Task {
            var tried = Set<String>(), dated = Set<String>(), answered = Set<String>(), new = 0
            while true {
                let undated = library.items.values.filter { $0.isUndated && !dated.contains($0.id) }
                dated.formUnion(undated.map(\.id))
                if !undated.isEmpty { _ = try? await complete(undated) { _, _ in } }  // first, as the arXiv number helps below
                let todo = library.items.values.filter { ($0.isDue(lastChecked: checked[$0.id]) || asked.contains($0.id)) && !tried.contains($0.id) }
                if todo.isEmpty { break }
                tried.formUnion(todo.map(\.id))
                try? await Search.shared.publications(of: todo) { results in
                    let open = results.keys.filter { self.library.items[$0]?.published == nil }
                    self.keep(results)
                    answered.formUnion(results.keys)
                    new += open.filter { self.library.items[$0]?.published != nil }.count
                }
            }
            checking = false
            let missed = asked.subtracting(answered).count
            if new > 0 || !asked.isEmpty { flash("查了 \(answered.count) 篇，" + (new > 0 ? "新发现 \(new) 篇已录用" : "没有新录用的") + (missed > 0 ? "，还有 \(missed) 篇没查成" : "")) }
            asked = []
        }
    }

    func deleteSelected() {
        let doomed = selected
        selection = []
        for item in doomed { attempt { try library.delete(item) } }
    }

    func bibtex(_ items: [Item], preprint: Bool = false) -> String { Core.bibtex(items, among: Array(library.items.values), preprint: preprint) }

    func copyBibTeX(_ items: [Item], preprint: Bool = false) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bibtex(items, preprint: preprint), forType: .string)
        flash("已复制 BibTeX")
    }

    func exportBibTeX(_ items: [Item]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "references.bib"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt {
            try bibtex(items).write(to: url, atomically: true, encoding: .utf8)
            flash("已导出 \(items.count) 篇")
        }
    }
}

enum Keychain {
    enum Entry: String { case webdav = "PaperLite WebDAV", translation = "Sheaf translation" }
    private static func query(_ entry: Entry) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: entry.rawValue, kSecAttrAccount: entry == .webdav ? "webdav" : "chat"] }

    /// "" when none was saved. The keychain can refuse a password that another build of the app saved; that must not look like "no password".
    static func read(_ entry: Entry = .webdav) throws -> String {
        var out: CFTypeRef?
        let code = SecItemCopyMatching(query(entry).merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        if code == errSecItemNotFound { return "" }
        guard code == errSecSuccess, let data = out as? Data else { throw Failure("系统钥匙串没有让 Sheaf 读取保存的密码（\(code)）。请在“设置”（⌘,）里重新填一次密码。") }
        return String(decoding: data, as: UTF8.self)
    }

    static func write(_ password: String, _ entry: Entry = .webdav) throws {
        // SecItemDelete cannot remove an item that another build of the app saved; this can.
        var old: CFTypeRef?
        if SecItemCopyMatching(query(entry).merging([kSecReturnRef: true]) { $1 } as CFDictionary, &old) == errSecSuccess, let old { SecKeychainItemDelete(old as! SecKeychainItem) }
        let code = SecItemAdd(query(entry).merging([kSecValueData: Data(password.utf8)]) { $1 } as CFDictionary, nil)
        guard code == errSecSuccess else { throw Failure("密码没能存进钥匙串（\(code)）") }
        guard (try? read(entry)) == password else { throw Failure("密码存进了钥匙串，但读不回来。请退出 Sheaf 再打开，重新填一次。") }
    }
}
