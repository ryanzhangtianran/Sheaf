import Combine
import CryptoKit
import Foundation

public struct Creator: Codable, Hashable {
    public var first: String, last: String
    public init(first: String, last: String) { self.first = first; self.last = last }
    public var full: String { first.isEmpty ? last : "\(first) \(last)" }
    /// "Ada B. Lovelace" -> first "Ada B.", last "Lovelace"
    public init(full: String) {
        let parts = full.split(separator: " ").map(String.init)
        self.init(first: parts.dropLast().joined(separator: " "), last: parts.last ?? "")
    }
    /// "Ada Lovelace; Jur van den Berg". Names that did not change keep their division, which the text does not show.
    public static func list(_ text: String, keeping old: [Creator]) -> [Creator] {
        let known = Dictionary(old.map { ($0.full, $0) }, uniquingKeysWith: { a, _ in a })
        return text.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { known[$0] ?? Creator(full: $0) }
    }
}

public struct PDFFile: Codable, Hashable, Identifiable {
    public var id: String, name: String
    public init(id: String = newID(), name: String) { self.id = id; self.name = name }
}

public struct Item: Codable, Hashable, Identifiable {
    public var id = newID()
    public var type = "journalArticle"
    public var title = ""
    public var creators: [Creator] = []
    public var date = "", venue = "", volume = "", issue = "", pages = ""
    /// Without the "https://doi.org/" that comes along when it is copied from a page.
    public var doi = "" { didSet { if !doi.hasPrefix("10."), let r = doi.range(of: #"10\.\d{4,9}/\S+"#, options: .regularExpression) { doi = String(doi[r]) } } }
    /// Without the "https://arxiv.org/abs/", likewise.
    public var arxiv = "" { didSet { if let id = arxivID(arxiv) { arxiv = id } } }
    public var url = "", abstract = ""
    public var tags: [String] = []
    /// Collection paths such as "Robotics/Grasping".
    public var collections: [String] = []
    public var notes = ""
    public var files: [PDFFile] = []
    /// Found by the online check, see Published.swift.
    public var published: Publication?
    /// A finding the user called wrong.
    public var dismissed: Publication?
    public var added = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    public init() {}

    public var year: String {
        let start = date.prefix(4)
        if start.count == 4, start.allSatisfy(\.isWholeNumber), start != "0000" { return String(start) }
        return date.range(of: #"(?<!\d)(1[5-9]|20)\d\d(?!\d)"#, options: .regularExpression).map { String(date[$0]) } ?? published?.year ?? ""  // "March 2024"
    }
    public var authors: String { creators.map(\.last).joined(separator: ", ") }

    public func matches(_ query: String) -> Bool {
        // "π0.5" finds "$\pi_{0.5}$", which is shown as "π₀.₅": all three are the same without the small digits.
        let text = ([title, venue, date, doi, arxiv, abstract, notes] + tags + creators.map(\.full) + [title, abstract].filter { $0.contains("$") || $0.contains("\\") }.map(readable))
            .joined(separator: "\n").precomposedStringWithCompatibilityMapping
        return query.precomposedStringWithCompatibilityMapping.split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
    }

    public func isSamePaper(as other: Item) -> Bool {
        (!doi.isEmpty && doi.lowercased() == other.doi.lowercased())
            || (!arxiv.isEmpty && arxiv == other.arxiv)
    }
}

/// "Robotics/Grasping; To read". A slash too many would make a collection without a name.
public func collectionPaths(_ text: String) -> [String] {
    text.split(separator: ";").map { $0.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/") }.filter { !$0.isEmpty }
}

public func newID() -> String {
    String((0..<12).map { _ in "ABCDEFGHIJKLMNPQRSTUVWXYZ23456789".randomElement()! })
}

public struct Failure: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// Proxies and home networks break off a connection now and then. Everything the app asks may be asked twice: an upload
/// that did arrive is recognised by its contents.
func retrying<T>(_ work: () async throws -> T) async throws -> T {
    for pause in [1.0, 3] {
        do { return try await work() } catch let e as URLError where e.code == .networkConnectionLost || e.code == .secureConnectionFailed { try await Task.sleep(for: .seconds(pause)) }
    }
    return try await work()
}

/// On disk a library is `items/<id>.json` and `files/<id>.pdf`. The WebDAV folder has the same layout.
public enum Layout {
    public static let folders = ["files", "items"]
    /// Names also arrive from the server, so anything that could leave the library folder is refused.
    public static func isValid(_ path: String) -> Bool {
        path.range(of: #"^(items/[A-Za-z0-9]+\.json|files/[A-Za-z0-9]+\.pdf)$"#, options: .regularExpression) != nil
    }
    public static func isValidID(_ id: String) -> Bool { isValid("items/\(id).json") }

    public static func encode(_ item: Item) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(item)
    }

    public static func decode(_ url: URL) throws -> Item {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        var item = try d.decode(Item.self, from: Data(contentsOf: url))
        item.id = url.deletingPathExtension().lastPathComponent
        item.files.removeAll { !isValidID($0.id) }
        return item
    }

    public static func isPDF(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 1024))?.range(of: Data("%PDF".utf8)) != nil
    }

    public static func sha(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let d = try h.read(upToCount: 1 << 20), !d.isEmpty else { return false }
            hash.update(data: d)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// shortcut: every item is one JSON file held in memory, move to SQLite past ~10k items
@MainActor
public final class Library: ObservableObject {
    public nonisolated let root: URL
    @Published public private(set) var items: [String: Item] = [:]
    /// Files that would not parse. They stay on disk untouched.
    @Published public private(set) var unreadable: [String] = []
    /// True while a path has edits in memory that are not on disk yet.
    public var hasUnsavedEdits: (String) -> Bool = { _ in false }
    public var didReplace: (String) -> Void = { _ in }
    public var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    public init(root: URL) throws {
        self.root = root
        for folder in Layout.folders {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try reload()
    }

    public nonisolated func url(_ path: String) -> URL { root.appendingPathComponent(path) }
    public nonisolated func url(_ file: PDFFile) -> URL { url("files/\(file.id).pdf") }

    public func reload() throws {
        var loaded: [String: Item] = [:], bad: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: url("items").path) where Layout.isValid("items/\(name)") {
            if let item = try? Layout.decode(url("items/\(name)")) { loaded[item.id] = item } else { bad.append(name) }
        }
        items = loaded
        unreadable = bad
    }

    public func save(_ item: Item) throws {
        guard items[item.id] != item else { return }
        try Layout.encode(item).write(to: url("items/\(item.id).json"), options: .atomic)
        items[item.id] = item
    }

    public func delete(_ item: Item) throws {
        try trash(url("items/\(item.id).json"))
        items[item.id] = nil
        for file in item.files where FileManager.default.fileExists(atPath: url(file).path) { try trash(url(file)) }
    }

    /// The PDFs of an entry that are on this Mac. A server may have refused one that is listed.
    public func present(_ item: Item) -> [PDFFile] { item.files.filter { FileManager.default.fileExists(atPath: url($0).path) } }

    /// Copies a PDF in and links it to the item, in the place of one that is missing here.
    public func attach(_ source: URL, name: String, to id: String) throws {
        guard var item = items[id] else { throw Failure("条目已不存在") }
        guard Layout.isPDF(source) else { throw Failure("“\(name)”不是 PDF 文件") }
        let here = present(item), gap = item.files.firstIndex { !here.contains($0) }, file = PDFFile(id: gap.map { item.files[$0].id } ?? newID(), name: name)
        try FileManager.default.copyItem(at: source, to: url(file))
        if let gap { item.files[gap] = file; objectWillChange.send() } else { item.files.append(file) }  // the entry itself may stay the same
        try save(item)
    }

    public func existing(_ item: Item) -> Item? { items.values.first { $0.isSamePaper(as: item) } }

    // MARK: used by sync

    /// Replaces a local file with a downloaded one, unless it changed since `expected` was read.
    func install(_ temp: URL, at path: String, expected: String?, keepCopy: Bool) throws -> Bool {
        let target = url(path)
        let exists = FileManager.default.fileExists(atPath: target.path)
        guard !hasUnsavedEdits(path), try (exists ? Layout.sha(target) : nil) == expected else { return false }
        if keepCopy, exists {
            let folder = url("conflicts")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: target, to: folder.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(newID())-\(target.lastPathComponent)"))
        }
        if exists { _ = try FileManager.default.replaceItemAt(target, withItemAt: temp) }
        else { try FileManager.default.moveItem(at: temp, to: target) }
        if path.hasPrefix("items/") {
            let item = try Layout.decode(target)
            items[item.id] = item
        }
        didReplace(path)
        return true
    }

    /// Whether an entry names this PDF.
    func lists(_ path: String) -> Bool { items.values.contains { $0.files.contains { "files/\($0.id).pdf" == path } } }

    func discard(_ path: String, expected: String) throws -> Bool {
        guard !hasUnsavedEdits(path), try Layout.sha(url(path)) == expected else { return false }
        try trash(url(path))
        if path.hasPrefix("items/") { items[url(path).deletingPathExtension().lastPathComponent] = nil }
        didReplace(path)
        return true
    }
}
