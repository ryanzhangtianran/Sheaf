import Foundation
import PDFKit

/// What a PDF says about which paper it is.
public struct Clues: Sendable {
    /// arXiv prints this on the first page of its own PDFs, so it is certain.
    var stamp: String?
    /// May belong to a paper that is only mentioned: they count when the title they lead to is in the PDF.
    var arxiv: [String] = [], dois: [String] = []
    /// What is probably its title, for when no number leads anywhere.
    var titles: [String] = []
    /// The first two pages, for that comparison.
    var text = ""
    /// The year the PDF was made, for a paper that no website knows.
    public var made = ""
    var arxivIDs: [String] { stamp.map { [$0] } ?? arxiv }

    func mentions(_ title: String) -> Bool { !letters(title).isEmpty && text.contains(letters(title)) }

    /// The very same title, and the authors are in the PDF too: many papers are called "Introduction".
    func isTitled(_ title: String, as item: Item) -> Bool {
        let names = item.creators.map { letters($0.last) }.filter { !$0.isEmpty }
        return letters(title) == letters(item.title) && !names.isEmpty && names.filter(text.contains).count * 2 >= names.count
    }
}

private func letters(_ s: String) -> String {
    readable(s).precomposedStringWithCompatibilityMapping.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
}

public func clues(in pdf: URL, name: String) -> Clues {
    func all(_ pattern: String, in s: String) -> [String] {
        let r = try! NSRegularExpression(pattern: pattern)
        return r.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range(at: 1), in: s).map { String(s[$0]) } }
    }
    guard let doc = PDFDocument(url: pdf) else { return Clues() }
    let first = doc.page(at: 0)?.string ?? "", about = (doc.documentAttributes ?? [:]).values.map { "\($0)" }.joined(separator: "\n")
    var c = Clues(text: letters(first + " " + (doc.page(at: 1)?.string ?? "")))
    if let date = doc.documentAttributes?[PDFDocumentAttribute.creationDateAttribute] as? Date { c.made = String(Calendar(identifier: .gregorian).component(.year, from: date)) }
    c.stamp = all(#"arXiv:\s?(\d{4}\.\d{4,5}|[a-z-]+(?:\.[A-Z]{2})?/\d{7})(?:v\d+)?\s*\["#, in: first).first
    c.arxiv = all(#"^(\d\d(?:0[1-9]|1[0-2])\.\d{4,5})(?!\d)"#, in: name)
    for doi in all(#"(10\.\d{4,9}/[^\s,;"<>]+)"#, in: about + "\n" + first) {
        let doi = doi.trimmingCharacters(in: CharacterSet(charactersIn: ".)]}")).lowercased()
        if doi.hasPrefix("10.48550/arxiv.") { c.arxiv.append(String(doi.dropFirst(15)).replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression)) } else if !c.dois.contains(doi) { c.dois.append(doi) }
    }
    let named = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String ?? ""
    for title in [c.mentions(named) ? named : "", doc.page(at: 0).flatMap(largestText) ?? ""] where letters(title).count >= 8 && title.count <= 300 && !c.titles.contains(where: { letters($0) == letters(title) }) { c.titles.append(title) }
    return c
}

/// The text in the largest letters, apart from arXiv's stamp and drop capitals.
private func largestText(_ page: PDFPage) -> String? {
    guard let s = page.attributedString else { return nil }
    var bySize: [Int: String] = [:]
    s.enumerateAttribute(.font, in: NSRange(location: 0, length: s.length)) { font, range, _ in
        if let font = font as? NSFont { bySize[Int((font.pointSize * 2).rounded()), default: ""] += (s.string as NSString).substring(with: range) }
    }
    return bySize.sorted { $0.key > $1.key }.map { $0.value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.first { letters($0).count >= 8 && !$0.hasPrefix("arXiv:") }
}

extension Item {
    /// An entry made from a PDF, before anything else is known about it.
    public var isUnidentified: Bool { creators.isEmpty && !files.isEmpty }
    /// Also when only title and authors are known, as in some imported entries.
    public var canBeCompleted: Bool { !files.isEmpty && (creators.isEmpty || date.isEmpty) }

    /// A paper with a PDF and no year from anywhere.
    public var isUndated: Bool { year.isEmpty && !creators.isEmpty && !files.isEmpty }

    /// Fills what is empty, and the title while it is still the name of the file.
    public mutating func complete(from found: Item) {
        if title.isEmpty || files.contains(where: { ($0.name as NSString).deletingPathExtension == title }) { title = found.title }
        if creators.isEmpty || venue.isEmpty { type = found.type }
        if creators.isEmpty { creators = found.creators }
        if tags.isEmpty { tags = found.tags }
        for path in [\Item.date, \.venue, \.volume, \.issue, \.pages, \.doi, \.arxiv, \.url, \.abstract] where self[keyPath: path].isEmpty { self[keyPath: path] = found[keyPath: path] }
    }
}

extension Search {
    /// Looks up each PDF. `settled` gets results as they come; nil means none was found. Returns those for which a website did not answer.
    public func identify(_ clues: [String: Clues], settled: @MainActor @Sendable (String, Item?) -> Void) async throws -> [String: Error] {
        var failed: [String: Error] = [:], records: [String: Item] = [:]
        for ids in Set(clues.values.flatMap(\.arxivIDs)).sorted().chunks(of: 100) {
            var c = URLComponents(string: "https://export.arxiv.org/api/query")!
            c.queryItems = [URLQueryItem(name: "id_list", value: ids.joined(separator: ",")), URLQueryItem(name: "max_results", value: "\(ids.count)")]
            do { for hit in try parseArxiv(try await patient(request(c.url!), every: 3)).hits { records[hit.item.arxiv] = hit.item } } catch {
                for (key, clue) in clues where !Set(ids).isDisjoint(with: clue.arxivIDs) { failed[key] = error }
            }
            try Task.checkCancellation()
        }
        for (key, clue) in clues {
            var found = clue.arxivIDs.lazy.compactMap { records[$0] }.first { clue.stamp != nil || clue.mentions($0.title) }
            do {
                for doi in clue.dois.prefix(3) where found == nil { found = try await crossref(ieeeURL(doi, start: 0)) { clue.mentions($0.title) } }  // by DOI this finds every publisher
                if failed[key] == nil { for title in clue.titles where found == nil { found = try await paper(titled: title) { clue.isTitled(title, as: $0) } } }
            } catch { failed[key] = error }
            try Task.checkCancellation()
            if found != nil { failed[key] = nil }
            await settled(key, found)
        }
        return failed
    }

    private func crossref(_ url: URL, _ isIt: (Item) -> Bool) async throws -> Item? {
        var hits = try parseCrossref(try await patient(request(url), every: 1)).hits.filter { isIt($0.item) }
        if let formal = hits.firstIndex(where: { $0.item.type != "preprint" }) { hits.swapAt(0, formal) }
        hits = Array(hits.prefix(1))
        await addAbstracts(&hits)
        return hits.first?.item
    }

    /// The formal publication, or else the preprint.
    private func paper(titled title: String, _ isIt: (Item) -> Bool) async throws -> Item? {
        let words = readable(title).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
        var c = URLComponents(string: "https://api.crossref.org/works")!
        c.queryItems = [URLQueryItem(name: "query.bibliographic", value: words), URLQueryItem(name: "rows", value: "20")]  // supplements of similar papers may come first
        let printed = try await crossref(c.url!, isIt)
        if let printed, printed.type != "preprint" { return printed }
        return try parseArxiv(try await patient(request(arxivURL("ti:\"\(words)\"", start: 0)), every: 3)).hits.map(\.item).first(where: isIt) ?? printed
    }
}
