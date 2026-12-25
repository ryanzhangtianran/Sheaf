import Combine
import Core
import Security
import SwiftUI

enum Place: Hashable { case all, collection(String), search }
enum Tab: String, CaseIterable { case info = "信息", pdf = "PDF" }

@MainActor
final class AppModel: ObservableObject {
    let library: Library
    let pdf: PDFSession

    @Published var place: Place? = .all { didSet { selection = [] } }
    @Published var selection: Set<String> = [] { didSet { showPDF() } }
    @Published var tab = Tab.info { didSet { showPDF() } }
    @Published var filter = ""
    @Published var order = [KeyPathComparator(\Item.added, order: .reverse)]

    @Published var source = Source.arxiv { didSet { hits = []; total = 0 } }
    @Published var query = ""
    @Published var hits: [Hit] = []
    @Published var total = 0
    @Published var hitID: String?

    /// What is running now, shown in the toolbar. One job at a time.
    @Published var status: String?
    @Published var message: String?
    @Published var manyDeletions: ManyDeletions?
    @Published var confirmDelete = false
    @Published var translating = false
    @Published private(set) var translationText = ""
    private var forward: Set<AnyCancellable> = []

    init() {
        let root = ProcessInfo.processInfo.environment["PAPERLITE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("PaperLite")
        do { library = try Library(root: root) } catch {
            NSAlert(error: error).runModal()
            exit(1)
        }
        pdf = PDFSession(library)
        library.hasUnsavedEdits = { [pdf] in pdf.hasUnsavedEdits($0) }
        library.didReplace = { [pdf] in pdf.fileWasReplaced($0) }
        pdf.onError = { [weak self] in self?.message = $0.localizedDescription }
        library.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &forward)
        pdf.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &forward)
        if !library.unreadable.isEmpty { message = "有 \(library.unreadable.count) 个条目文件无法读取，已原样保留：\(library.unreadable.prefix(5).joined(separator: ", "))" }
    }

    var rows: [Item] {
        library.items.values.filter { item in
            if case .collection(let path) = place, !item.collections.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { return false }
            return filter.isEmpty || item.matches(filter)
        }.sorted(using: order)
    }

    var collections: [String] {
        var all = Set<String>()
        for path in library.items.values.flatMap(\.collections) {
            let parts = path.components(separatedBy: "/")
            for n in 1...parts.count { all.insert(parts.prefix(n).joined(separator: "/")) }
        }
        return all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var current: Item? { selection.count == 1 ? library.items[selection.first!] : nil }
    var selected: [Item] { rows.filter { selection.contains($0.id) } }
    var hit: Hit? { hits.first { $0.id == hitID } }

    private func showPDF() {
        guard tab == .pdf, let item = current else { return pdf.show(nil) }
        if let open = pdf.file, item.files.contains(open) { return }
        pdf.show(item.files.first)
    }

    func attempt(_ work: () throws -> Void) { do { try work() } catch { message = error.localizedDescription } }

    func edit(_ id: String, _ change: (inout Item) -> Void) {
        guard var item = library.items[id] else { return }
        change(&item)
        attempt { try library.save(item) }
    }

    func translate(_ text: String) {
        guard !text.isEmpty else { message = "这里没有可翻译的文字（扫描版 PDF 没有文字层）"; return }
        translationText = text
        translating = true
    }

    func run(_ label: String, _ work: @escaping () async throws -> Void) {
        guard status == nil else { return }
        status = label
        Task {
            do { try await work() } catch let e as ManyDeletions { manyDeletions = e } catch { message = error.localizedDescription }
            status = nil
        }
    }

    // MARK: jobs

    func search(more: Bool = false) {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let (source, query, start) = (source, query, more ? hits.count : 0)
        run("正在检索 \(source.rawValue)…") {
            let found = try await Search.shared.run(source, query, start: start)
            guard source == self.source else { return }
            let known = Set(more ? self.hits.map(\.id) : [])
            var seen = known
            self.hits = (more ? self.hits : []) + found.hits.filter { seen.insert($0.id).inserted }
            self.total = found.total
            if found.hits.isEmpty { self.message = "没有找到结果" }
        }
    }

    func add(_ hit: Hit) {
        guard library.existing(hit.item) == nil else { return }
        run("正在导入…") {
            try self.library.save(hit.item)
            guard let url = hit.pdf else { return }
            let temp = try await Search.shared.downloadPDF(url)
            defer { try? FileManager.default.removeItem(at: temp) }
            try self.library.attach(temp, name: "\(hit.item.arxiv.replacingOccurrences(of: "/", with: "-")).pdf", to: hit.item.id)
        }
    }

    /// Attaches to `id`, or makes one new entry per PDF.
    func addPDFs(_ urls: [URL], to id: String? = nil) {
        for url in urls {
            attempt {
                if let id { return try library.attach(url, name: url.lastPathComponent, to: id) }
                guard Layout.isPDF(url) else { throw Failure("“\(url.lastPathComponent)”不是 PDF 文件") }
                var item = Item()
                item.title = url.deletingPathExtension().lastPathComponent
                try library.save(item)
                try library.attach(url, name: url.lastPathComponent, to: item.id)
            }
        }
        showPDF()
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
            defer { try? self.library.reload() }
            let r = try await Task.detached { try importZotero(from: folder, into: root) }.value
            var lines = ["导入 \(r.items) 个条目、\(r.pdfs) 个 PDF、\(r.annotations) 条批注。Zotero 里的数据没有改动。"]
            if r.skippedExisting > 0 { lines.append("已有的 \(r.skippedExisting) 个条目没有覆盖。") }
            if !r.problems.isEmpty { lines.append("需要留意（\(r.problems.count)）：\n" + r.problems.prefix(8).joined(separator: "\n")) }
            self.message = lines.joined(separator: "\n\n")
        }
    }

    func syncNow(allowManyDeletions: Bool = false) {
        guard pdf.save() else { return }
        let d = UserDefaults.standard
        guard let server = d.string(forKey: "davServer"), !server.isEmpty else { message = "请先在“设置”（⌘,）里填写 WebDAV 地址"; return }
        run("正在连接 WebDAV…") {
            let dav = try WebDAV(server: server, user: d.string(forKey: "davUser") ?? "", password: Keychain.read() ?? "")
            defer { dav.close() }
            let r = try await sync(self.library, with: dav, allowManyDeletions: allowManyDeletions) { self.status = $0 }
            var text = "上传 \(r.uploaded)，下载 \(r.downloaded)，服务器删除 \(r.deletedOnServer)，本机移到废纸篓 \(r.movedToTrash)。"
            if r.conflicts > 0 { text += "\n\n两边都改过的有 \(r.conflicts) 个：已采用服务器版本，本机版本保存在 \(self.library.url("conflicts").path)。" }
            if r.skipped > 0 { text += "\n\n跳过 \(r.skipped) 个，下次同步会再试。" }
            self.message = "同步完成\n\n" + text
        }
    }

    func deleteSelected() {
        let doomed = selected
        selection = []
        for item in doomed { attempt { try library.delete(item) } }
    }

    func copyBibTeX() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bibtex(selected), forType: .string)
    }

    func exportBibTeX() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "references.bib"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt { try bibtex(selection.isEmpty ? rows : selected).write(to: url, atomically: true, encoding: .utf8) }
    }
}

enum Keychain {
    private static let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "PaperLite WebDAV", kSecAttrAccount: "webdav"]

    static func read() -> String? {
        var out: CFTypeRef?
        let q = query.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ password: String) throws {
        SecItemDelete(query as CFDictionary)
        let code = SecItemAdd(query.merging([kSecValueData: Data(password.utf8)]) { $1 } as CFDictionary, nil)
        guard code == errSecSuccess else { throw Failure("密码没能存进钥匙串（\(code)）") }
    }
}
