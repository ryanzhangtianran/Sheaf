import AppKit
import Foundation
import PDFKit
import SQLite3

public struct ImportReport {
    public var items = 0, pdfs = 0, annotations = 0, skippedExisting = 0, skippedDeleted = 0
    public var problems: [String] = []
}

/// Copies a Zotero library in. Works on a temporary copy of the database and never writes to the Zotero folder.
/// Importing again adds what is new and PDFs that were missing. Entries deleted here since do not come back.
public func importZotero(from zotero: URL, into root: URL) throws -> ImportReport {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent("paperlite-\(newID())")
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }

    // Zotero may write while we copy, so check the copy and retry.
    var db: Database?
    for attempt in 1...3 where db == nil {
        for name in ["zotero.sqlite", "zotero.sqlite-wal"] {
            let to = temp.appendingPathComponent(name)
            try? fm.removeItem(at: to)
            let from = zotero.appendingPathComponent(name)
            if fm.fileExists(atPath: from.path) { try fm.copyItem(at: from, to: to) }
            else if name == "zotero.sqlite" { throw Failure("在 \(zotero.path) 没找到 zotero.sqlite") }
        }
        let candidate = try Database(temp.appendingPathComponent("zotero.sqlite"))
        if try candidate.rows("PRAGMA quick_check").first?.first == "ok" { db = candidate }
        else if attempt == 3 { throw Failure("Zotero 正在写入数据库，请退出 Zotero 后重试") }
    }
    guard let db else { throw Failure("无法读取 Zotero 数据库") }

    let live = "itemID NOT IN (SELECT itemID FROM deletedItems) AND itemID IN (SELECT itemID FROM items JOIN libraries USING(libraryID) WHERE libraries.type='user')"
    var report = ImportReport()

    var fields: [String: [String: String]] = [:]
    for r in try db.rows("SELECT itemID, fieldName, value FROM itemData JOIN fieldsCombined USING(fieldID) JOIN itemDataValues USING(valueID) WHERE \(live)") {
        fields[r[0], default: [:]][r[1]] = r[2]
    }
    var creators: [String: [Creator]] = [:]
    for r in try db.rows("SELECT itemID, firstName, lastName FROM itemCreators JOIN creators USING(creatorID) WHERE \(live) ORDER BY itemID, orderIndex") {
        creators[r[0], default: []].append(Creator(first: r[1], last: r[2]))
    }
    var tags: [String: [String]] = [:]
    for r in try db.rows("SELECT itemID, name FROM itemTags JOIN tags USING(tagID) WHERE \(live) ORDER BY name") { tags[r[0], default: []].append(r[1]) }

    var folders: [String: (name: String, parent: String)] = [:]
    for r in try db.rows("SELECT collectionID, collectionName, parentCollectionID FROM collections WHERE collectionID NOT IN (SELECT collectionID FROM deletedCollections)") {
        folders[r[0]] = (r[1].replacingOccurrences(of: "/", with: "∕"), r[2])
    }
    func path(_ id: String, depth: Int = 0) -> String? {
        guard let f = folders[id], depth < 50 else { return nil }
        return [path(f.parent, depth: depth + 1), f.name].compactMap { $0 }.joined(separator: "/")
    }
    var collections: [String: [String]] = [:]
    for r in try db.rows("SELECT itemID, collectionID FROM collectionItems WHERE \(live)") {
        if let p = path(r[1]) { collections[r[0], default: []].append(p) }
    }
    var annotations: [String: [[String]]] = [:]
    for r in try db.rows("SELECT parentItemID, type, text, comment, color, position FROM itemAnnotations WHERE \(live) ORDER BY sortIndex") {
        annotations[r[0], default: []].append(r)
    }
    var notes: [String: [String]] = [:], standaloneNotes: [String: String] = [:]
    for r in try db.rows("SELECT itemID, parentItemID, note FROM itemNotes WHERE \(live)") {
        if r[2].contains("<img") { report.problems.append("一条笔记里的图片没有导入") }
        if r[1].isEmpty { standaloneNotes[r[0]] = plainText(r[2]) } else { notes[r[1], default: []].append(plainText(r[2])) }
    }
    var attachments: [String: [[String]]] = [:]
    for r in try db.rows("SELECT itemID, parentItemID, linkMode, contentType, path, key FROM itemAttachments JOIN items USING(itemID) WHERE \(live)") {
        attachments[r[1].isEmpty ? r[0] : r[1], default: []].append(r)
    }

    /// Copies the PDFs that are not here yet. Annotations a PDF cannot hold come back as text.
    func addPDFs(_ files: [[String]], label: String, unless has: (String) -> Bool = { _ in false }) throws -> (files: [PDFFile], notes: String) {
        var added: [PDFFile] = [], extra = ""
        for a in files {
            let label = label.isEmpty ? a[4] : label
            guard a[2] != "3" else { continue }  // web link, no file
            guard a[3] == "application/pdf" else { report.problems.append("非 PDF 附件未导入：\(label)"); continue }
            let name = a[4].hasPrefix("storage:") ? String(a[4].dropFirst(8)) : (a[4] as NSString).lastPathComponent
            let from = a[4].hasPrefix("storage:") ? zotero.appendingPathComponent("storage/\(a[5])/\(name)") : URL(fileURLWithPath: a[4])
            let to = root.appendingPathComponent("files/\(a[5]).pdf")
            if has(a[5]), fm.fileExists(atPath: to.path) { continue }
            guard fm.fileExists(atPath: from.path) else { report.problems.append("本机没有这个 PDF：\(label)"); continue }
            if !fm.fileExists(atPath: to.path) {
                try fm.copyItem(at: from, to: to)  // an APFS clone, takes no extra space
                if let marks = annotations[a[0]] {
                    let failed = embed(marks, in: to)
                    report.annotations += marks.count - failed.count
                    for m in failed {
                        report.problems.append("一条批注转存到了笔记：\(label)")
                        extra += "\n\n[批注] \([m[2], m[3]].filter { !$0.isEmpty }.joined(separator: " — "))"
                    }
                }
            }
            added.append(PDFFile(id: a[5], name: name))
            report.pdfs += 1
        }
        return (added, extra)
    }

    // Every entry ever imported, to tell a deleted one from a new one.
    let record = root.appendingPathComponent("zotero.json")
    var imported = Set((try? JSONDecoder().decode([String].self, from: Data(contentsOf: record))) ?? [])
    defer { try? JSONEncoder().encode(imported.sorted()).write(to: record, options: .atomic) }

    for r in try db.rows("SELECT itemID, key, typeName, dateAdded FROM items JOIN itemTypes USING(itemTypeID) WHERE \(live) AND typeName != 'annotation'") {
        let (id, key, type) = (r[0], r[1], r[2])
        if type == "note", standaloneNotes[id] == nil { continue }
        let files = attachments[id] ?? []
        if type == "attachment", files.first?[0] != id { continue }  // child attachment, handled with its parent
        let target = root.appendingPathComponent("items/\(key).json")
        if fm.fileExists(atPath: target.path) {
            report.skippedExisting += 1
            imported.insert(key)
            guard let old = try? Layout.decode(target) else { continue }
            let new = try addPDFs(files, label: old.title) { id in old.files.contains { $0.id == id } }
            guard !new.files.isEmpty, var now = try? Layout.decode(target) else { continue }  // read again: copying takes a while
            now.files += new.files.filter { f in !now.files.contains { $0.id == f.id } }
            now.notes += new.notes
            try Layout.encode(now).write(to: target, options: .atomic)
            continue
        }
        if imported.contains(key) { report.skippedDeleted += 1; continue }

        let f = fields[id] ?? [:]
        var item = Item()
        item.id = key
        item.type = type
        item.title = f["title"] ?? ""
        item.creators = creators[id] ?? []
        // Zotero stores "2024-07-00 July 2024"; unknown parts are 00.
        item.date = String((f["date"] ?? "").split(separator: " ").first ?? "").replacingOccurrences(of: "-00", with: "")
        if item.date == "0000" { item.date = "" }  // "in press"
        item.venue = ["publicationTitle", "proceedingsTitle", "conferenceName", "bookTitle", "repository", "university", "institution", "publisher"].compactMap { f[$0] }.first ?? ""
        item.volume = f["volume"] ?? ""
        item.issue = f["issue"] ?? ""
        item.pages = f["pages"] ?? ""
        item.doi = f["DOI"] ?? ""
        item.url = f["url"] ?? ""
        item.abstract = f["abstractNote"] ?? ""
        item.arxiv = ["archiveID", "url", "extra", "DOI"].compactMap { f[$0].flatMap(arxivID) }.first ?? ""
        item.tags = tags[id] ?? []
        item.collections = (collections[id] ?? []).sorted()
        item.notes = ((notes[id] ?? []) + [standaloneNotes[id]].compactMap { $0 }).joined(separator: "\n\n———\n\n")
        if type == "note" { item.title = String(item.notes.split(separator: "\n").first ?? "笔记") }
        let dates = ISO8601DateFormatter()
        if let d = dates.date(from: r[3].replacingOccurrences(of: " ", with: "T") + "Z") { item.added = d }

        let new = try addPDFs(files, label: item.title)
        (item.files, item.notes) = (new.files, item.notes + new.notes)
        if item.title.isEmpty, let name = new.files.first?.name { item.title = (name as NSString).deletingPathExtension }
        try Layout.encode(item).write(to: target, options: .atomic)
        imported.insert(key)
        report.items += 1
    }
    return report
}

/// Writes Zotero highlights, underlines and notes into the copied PDF. Returns the rows it could not place.
private func embed(_ rows: [[String]], in url: URL) -> [[String]] {
    struct Position: Decodable { var pageIndex: Int; var rects: [[Double]]? }
    guard let doc = PDFDocument(url: url) else { return rows }
    let kinds: [String: PDFAnnotationSubtype] = ["1": .highlight, "2": .text, "5": .underline, "6": .text]
    var failed: [[String]] = []
    for r in rows {
        guard let kind = kinds[r[1]],
              let p = try? JSONDecoder().decode(Position.self, from: Data(r[5].utf8)),
              let rects = p.rects?.filter({ $0.count == 4 }), !rects.isEmpty,
              let page = doc.page(at: p.pageIndex) else { failed.append(r); continue }
        for (i, q) in rects.enumerated() {
            let a = PDFAnnotation(bounds: CGRect(x: q[0], y: q[1], width: q[2] - q[0], height: q[3] - q[1]), forType: kind, withProperties: nil)
            a.color = color(r[4])
            if i == 0, !r[3].isEmpty { a.contents = r[3] }
            page.addAnnotation(a)
        }
    }
    return (try? writePDF(doc, to: url)) == nil ? rows : failed
}

/// PDFKit reads pages lazily from the open file, so write next to it and swap.
public func writePDF(_ doc: PDFDocument, to url: URL) throws {
    let temp = url.deletingLastPathComponent().appendingPathComponent(".\(newID()).tmp")
    defer { try? FileManager.default.removeItem(at: temp) }
    guard doc.write(to: temp), Layout.isPDF(temp) else { throw Failure("无法保存 PDF 批注") }
    _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
}

/// Whether a highlight is on this line. The boxes of tightly set lines overlap a little.
public func covers(_ highlight: CGRect, _ line: CGRect) -> Bool { highlight.intersection(line).height > min(highlight.height, line.height) / 2 }

/// The boxes that belong to the same highlight as box `i`, for files that do not say so: each next one continues the
/// text of the one before, on the same line or from the start of the next.
public func highlightLines(of i: Int, in all: [CGRect]) -> Set<Int> {
    func continues(_ a: CGRect, _ b: CGRect) -> Bool {
        let h = min(a.height, b.height)
        if abs(a.midY - b.midY) < h / 2 { return b.minX > a.midX && b.minX - a.maxX < h }
        return b.midY < a.midY && a.minY - b.maxY < h && b.minX < a.minX + 2 * h && b.maxX < a.maxX + 2 * h
    }
    var found: Set = [i], new = [i]
    while let j = new.popLast() {
        for k in all.indices where !found.contains(k) && (continues(all[j], all[k]) || continues(all[k], all[j])) { found.insert(k); new.append(k) }
    }
    return found
}

private func color(_ hex: String) -> NSColor {
    guard let v = Int(hex.dropFirst(), radix: 16) else { return .systemYellow }
    return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
}

public func arxivID(_ text: String) -> String? {
    guard let r = text.range(of: #"(?i)arxiv(\.org/(abs|pdf)/|[:.]\s*)([a-z-]+(\.[A-Z]{2})?/\d{7}|\d{4}\.\d{4,5})"#, options: .regularExpression) else { return nil }
    return text[r].range(of: #"([A-Za-z-]+(\.[A-Z]{2})?/\d{7}|\d{4}\.\d{4,5})$"#, options: .regularExpression).map { String(text[$0]) }
}

public func plainText(_ html: String) -> String {
    var s = html.replacingOccurrences(of: #"(?i)<br\s*/?>|</(p|div|h\d|li|tr|blockquote|pre)>"#, with: "\n", options: .regularExpression)
    s = s.replacingOccurrences(of: #"</?[A-Za-z!][^>]*>"#, with: "", options: .regularExpression)
    for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] { s = s.replacingOccurrences(of: a, with: b) }
    return s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
}

private final class Database {
    private var handle: OpaquePointer?
    init(_ url: URL) throws {
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw Failure("无法打开 Zotero 数据库副本") }
    }
    deinit { sqlite3_close(handle) }
    func rows(_ sql: String) throws -> [[String]] {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &s, nil) == SQLITE_OK else { throw Failure("不支持这个版本的 Zotero 数据库：\(String(cString: sqlite3_errmsg(handle)))") }
        defer { sqlite3_finalize(s) }
        var out: [[String]] = []
        while true {
            let code = sqlite3_step(s)
            if code == SQLITE_DONE { return out }
            guard code == SQLITE_ROW else { throw Failure("读取 Zotero 数据库出错：\(String(cString: sqlite3_errmsg(handle)))") }
            out.append((0..<sqlite3_column_count(s)).map { sqlite3_column_text(s, $0).map { String(cString: $0) } ?? "" })
        }
    }
}

/// PDF text breaks at every printed line. Joins it back into prose so it translates properly.
public func unwrapped(_ text: String) -> String {
    text.replacingOccurrences(of: #"(\p{Ll})[-\u00AD]\s*\n\s*(\p{Ll})"#, with: "$1$2", options: .regularExpression)
        .replacingOccurrences(of: #"\s*\n\s*"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
