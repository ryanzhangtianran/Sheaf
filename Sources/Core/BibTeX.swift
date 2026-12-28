import Foundation

/// "garcia2024qa" for each entry. A second one with the same name gets a 2, in the order they were added, so that the
/// name in a paper's \cite does not depend on what else is exported or how the list is sorted. The year is the entry's
/// own, because the formal publication may only be found later.
// shortcut: names are not stored, so deleting the first of two namesakes renames the second
func citationKeys(_ items: [Item], among library: [Item]) -> [String: String] {
    func ascii(_ s: String) -> String {
        let latin = s.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? s
        return latin.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
    let years = Set(items.map(\.year)), own = Set(items.map(\.id))  // only entries of the same year can be namesakes
    var used = Set<String>(), keys: [String: String] = [:]
    for item in (library.filter { years.contains($0.year) && !own.contains($0.id) } + items).sorted(by: { ($0.added, $0.id) < ($1.added, $1.id) }) {
        let word = item.title.split(separator: " ").lazy.map { ascii(String($0)) }.first { !["a", "an", "the", "on", ""].contains($0) } ?? ""
        let base = ascii(item.creators.first?.last ?? "anon") + item.year + word
        var key = base, n = 2
        while !used.insert(key).inserted { key = "\(base)\(n)"; n += 1 }
        keys[item.id] = key
    }
    return keys
}

/// Cites the formal publication where one is known. `preprint` keeps to the entry itself.
public func bibtex(_ items: [Item], among library: [Item], preprint: Bool = false) -> String {
    let keys = citationKeys(items, among: library)
    return items.map { preprint ? $0 : $0.citable }.map { item in
        let kind = ["journalArticle": "article", "conferencePaper": "inproceedings", "book": "book", "bookSection": "incollection", "thesis": "phdthesis", "report": "techreport"][item.type] ?? "misc"
        var f: [(String, String)] = [("title", "{\(texEscape(item.title))}"),
                                     ("author", item.creators.map { texEscape($0.first.isEmpty ? "{\($0.last)}" : "\($0.last), \($0.first)") }.joined(separator: " and ")),
                                     ("year", item.year)]
        if kind != "misc" { f.append((["inproceedings": "booktitle", "incollection": "booktitle", "book": "publisher", "phdthesis": "school", "techreport": "institution"][kind] ?? "journal", texEscape(item.venue))) }
        f += [("volume", item.volume), ("number", item.issue), ("pages", item.pages.replacingOccurrences(of: #"(\d)-(\d)"#, with: "$1--$2", options: .regularExpression)), ("doi", item.doi)]
        if !item.arxiv.isEmpty { f += [("eprint", item.arxiv), ("archivePrefix", "arXiv")] }
        if item.doi.isEmpty { f.append(("url", item.url)) }
        return "@\(kind){\(keys[item.id]!),\n" + f.filter { !["", "{}"].contains($0.1) }.map { "  \($0.0) = {\($0.1)}" }.joined(separator: ",\n") + "\n}"
    }.joined(separator: "\n\n") + "\n"
}

/// Escapes & % # _ $ outside $math$, because arXiv titles contain real LaTeX.
func texEscape(_ s: String) -> String {
    func plain(_ s: Substring) -> String { s.replacingOccurrences(of: #"(?<!\\)([&%#_$])"#, with: #"\\$1"#, options: .regularExpression) }
    let s = balanced(s.replacingOccurrences(of: "$$", with: "$"))
    var out = "", rest = s[...]
    while let math = rest.range(of: mathPattern, options: .regularExpression) {
        out += plain(rest[..<math.lowerBound]) + texGreek(String(rest[math]))
        rest = rest[math.upperBound...]
    }
    return out + plain(rest)
}

/// Without the braces that have no partner: they would make the whole file unreadable.
private func balanced(_ s: String) -> String {
    var open: [Int] = [], alone = Set<Int>()
    for (i, c) in s.enumerated() {
        if c == "{" { open.append(i) } else if c == "}", open.popLast() == nil { alone.insert(i) }
    }
    alone.formUnion(open)
    return alone.isEmpty ? s : String(s.enumerated().filter { !alone.contains($0.offset) }.map(\.element))
}
