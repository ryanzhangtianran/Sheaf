import Foundation

/// Cites the formal publication where one is known. `preprint` keeps to the entry itself.
public func bibtex(_ items: [Item], preprint: Bool = false) -> String {
    var used = Set<String>()
    return items.map { preprint ? $0 : $0.citable }.map { item in
        func ascii(_ s: String) -> String {
            let latin = s.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? s
            return latin.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        let word = item.title.split(separator: " ").map { ascii(String($0)) }.first { !["a", "an", "the", "on", ""].contains($0) } ?? ""
        let base = ascii(item.creators.first?.last ?? "anon") + item.year + word
        var key = base, n = 2
        while !used.insert(key).inserted { key = "\(base)\(n)"; n += 1 }

        let kind = ["journalArticle": "article", "conferencePaper": "inproceedings", "book": "book"][item.type] ?? "misc"
        var f: [(String, String)] = [("title", "{\(texEscape(item.title))}"),
                                     ("author", item.creators.map { texEscape($0.first.isEmpty ? "{\($0.last)}" : "\($0.last), \($0.first)") }.joined(separator: " and ")),
                                     ("year", item.year)]
        if kind != "misc" { f.append((kind == "inproceedings" ? "booktitle" : "journal", texEscape(item.venue))) }
        f += [("volume", item.volume), ("number", item.issue), ("pages", item.pages.replacingOccurrences(of: #"(\d)-(\d)"#, with: "$1--$2", options: .regularExpression)), ("doi", item.doi)]
        if !item.arxiv.isEmpty { f += [("eprint", item.arxiv), ("archivePrefix", "arXiv")] }
        if item.doi.isEmpty { f.append(("url", item.url)) }
        return "@\(kind){\(key),\n" + f.filter { !["", "{}"].contains($0.1) }.map { "  \($0.0) = {\($0.1)}" }.joined(separator: ",\n") + "\n}"
    }.joined(separator: "\n\n") + "\n"
}

/// Escapes & % # _ outside $math$, because arXiv titles contain real LaTeX.
func texEscape(_ s: String) -> String {
    let parts = s.components(separatedBy: "$")
    guard parts.count % 2 == 1 else { return s.replacingOccurrences(of: #"(?<!\\)([&%#_$])"#, with: #"\\$1"#, options: .regularExpression) }
    return parts.enumerated().map { i, p in
        i % 2 == 1 ? p : p.replacingOccurrences(of: #"(?<!\\)([&%#_])"#, with: #"\\$1"#, options: .regularExpression)
    }.joined(separator: "$")
}
