import Foundation
import os

/// Where a paper was formally published, as opposed to its preprint.
public struct Publication: Codable, Hashable {
    public var venue: String, year: String
    public var type = "conferencePaper"
    public var volume = "", issue = "", pages = "", doi = "", url = ""
    /// Who says so.
    public var source: String

    /// "ICLR"
    public var short: String { abbreviation(venue) }
    /// "ICLR 2026"
    public var label: String { [short, year].filter { !$0.isEmpty }.joined(separator: " ") }
}

extension Item {
    /// The formal publication when the online check found one, otherwise the entry as it is.
    public var citable: Item {
        guard let p = published else { return self }
        var item = self
        (item.type, item.venue, item.date) = (p.type, p.venue, p.year)
        // What the sources leave out may have been filled in by hand.
        if !p.volume.isEmpty { item.volume = p.volume }
        if !p.issue.isEmpty { item.issue = p.issue }
        if !p.pages.isEmpty { item.pages = p.pages }
        (item.doi, item.arxiv) = (p.doi.isEmpty ? publisherDOI ?? "" : p.doi, "")
        if !p.url.isEmpty { item.url = p.url }
        return item
    }
    /// Takes over what the check found, unless it was dismissed before and nobody asks again.
    public mutating func found(_ p: Publication, askedAgain: Bool = false) {
        guard askedAgain || p.label != dismissed?.label else { return }
        (published, dismissed) = (p, nil)
    }
    public mutating func dismissPublication() { (published, dismissed) = (nil, published) }
    /// Where to look for this paper in print: "ICLR 2026", or the journal or "arXiv" as entered.
    public var outlet: String { published?.label ?? (venue.isEmpty && !arxiv.isEmpty ? "arXiv" : abbreviation(venue)) }
    public var isPublished: Bool { published.map { !$0.doi.isEmpty } ?? false }
    /// Whether to look again by itself: never for a paper that is settled, or that is still only the name of a file.
    public func isDue(lastChecked: Date?) -> Bool { !isPublished && !isUnidentified && (lastChecked ?? .distantPast).timeIntervalSinceNow < -7 * 86400 }
    /// arXiv gives every preprint a DOI too, which says nothing about publication.
    var publisherDOI: String? { doi.isEmpty || doi.lowercased().contains("arxiv") ? nil : doi }
}

let conferences: [(abbr: String, name: String)] = [
    ("ICLR", "International Conference on Learning Representations"), ("ICML", "International Conference on Machine Learning"),
    ("NeurIPS", "Advances in Neural Information Processing Systems"), ("CoRL", "Conference on Robot Learning"), ("RSS", "Robotics: Science and Systems"),
    ("ICRA", "IEEE International Conference on Robotics and Automation"), ("IROS", "IEEE/RSJ International Conference on Intelligent Robots and Systems"),
    ("CVPR", "IEEE/CVF Conference on Computer Vision and Pattern Recognition"), ("ICCV", "IEEE/CVF International Conference on Computer Vision"),
    ("ECCV", "European Conference on Computer Vision"), ("WACV", "IEEE/CVF Winter Conference on Applications of Computer Vision"),
    ("3DV", "International Conference on 3D Vision"), ("BMVC", "British Machine Vision Conference"), ("ACM MM", "ACM International Conference on Multimedia"),
    ("AAAI", "AAAI Conference on Artificial Intelligence"), ("IJCAI", "International Joint Conference on Artificial Intelligence"),
    ("AISTATS", "International Conference on Artificial Intelligence and Statistics"), ("UAI", "Conference on Uncertainty in Artificial Intelligence"),
    ("L4DC", "Learning for Dynamics and Control Conference"), ("COLM", "Conference on Language Modeling"),
    ("NAACL", "Conference of the North American Chapter of the Association for Computational Linguistics"),
    ("EMNLP", "Conference on Empirical Methods in Natural Language Processing"), ("ACL", "Annual Meeting of the Association for Computational Linguistics"),
    ("KDD", "ACM SIGKDD Conference on Knowledge Discovery and Data Mining"),
]
let journals = ["RA-L": "IEEE Robotics and Automation Letters", "T-RO": "IEEE Transactions on Robotics", "TPAMI": "IEEE Transactions on Pattern Analysis and Machine Intelligence",
                "IJRR": "The International Journal of Robotics Research", "TMLR": "Transactions on Machine Learning Research", "TOG": "ACM Transactions on Graphics", "T-MECH": "IEEE/ASME Transactions on Mechatronics",
                "Sci. Rob.": "Science Robotics", "NMI": "Nature Machine Intelligence"]

func conference(_ abbr: String) -> (abbr: String, name: String)? {
    let key = abbr.lowercased() == "nips" ? "neurips" : abbr.lowercased()
    return conferences.first { $0.abbr.lowercased() == key }
}

/// The list asks for these in every row each time it is drawn, and a venue takes dozens of patterns to recognise.
private let abbreviations = OSAllocatedUnfairLock(initialState: [String: String]())

func abbreviation(_ venue: String) -> String {
    if let known = abbreviations.withLock({ $0[venue] }) { return known }
    let short = recognise(venue)
    abbreviations.withLock { $0[venue] = short }
    return short
}

private func recognise(_ venue: String) -> String {
    if venue.hasPrefix("Findings") { return "Findings" }  // of ACL, EMNLP: not the conference itself
    if venue.localizedCaseInsensitiveContains("workshop") { return venue }  // neither is "Computer Vision – ECCV 2024 Workshops"
    if let j = journals.first(where: { $0.value.caseInsensitiveCompare(venue) == .orderedSame }) { return j.key }
    return conferences.first {
        venue.range(of: #"(?<![A-Za-z])\#($0.abbr)(?![A-Za-z])"#, options: .regularExpression) != nil
            || venue.range(of: NSRegularExpression.escapedPattern(for: $0.name) + "(?! and)", options: [.regularExpression, .caseInsensitive]) != nil
    }?.abbr ?? venue
}

/// Authors announce acceptance in free text: "Accepted to ICRA 2026", "AAAI-27", "... Systems (IROS) 2026".
/// Anything that might mean something else is left for the other sources.
func acceptance(in note: String) -> (abbr: String, name: String, year: String)? {
    let doubt = #"(?i)\b(submitted|submission|under review|in review|reject\w*|workshops?|challenge|competition|exten\w+|previous\w*|prior|journal version|findings|withdr\w+|declined|not (yet )?(been )?(accepted|published))\b"#
    guard note.range(of: doubt, options: .regularExpression) == nil else { return nil }
    func first(_ pattern: String) -> String? {
        guard let r = try? NSRegularExpression(pattern: pattern), let m = r.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)), let g = Range(m.range(at: 1), in: note) else { return nil }
        return String(note[g])
    }
    for c in conferences {
        let abbr = c.abbr == "NeurIPS" ? "(?:NeurIPS|NIPS)" : c.abbr, name = NSRegularExpression.escapedPattern(for: c.name.replacingOccurrences(of: "Advances in ", with: ""))
        if let y = first(#"(?<![A-Za-z])\#(abbr)[)\s:,'’-]{0,3}(20\d\d)(?!\d)"#) ?? first(#"(?<![A-Za-z])\#(abbr)\s?['’-](\d\d)(?!\d)"#)
            ?? first(#"(20\d\d)[^.;]{0,100}\(\#(abbr)\)"#) ?? first(#"(?i:\#(name)),?\s(20\d\d)(?!\d)"#) {
            return (c.abbr, c.name, y.count == 2 ? "20" + y : y)
        }
    }
    return nil
}

/// "conf/iclr/WangZZ26" -> ICLR 2026. Semantic Scholar's own year is the preprint's, so it is not used.
func publication(dblp key: String) -> Publication? {
    let p = key.split(separator: "/")
    guard p.count == 3, p[0] == "conf", let c = conference(String(p[1])), let r = p[2].range(of: #"\d\d(?=[a-z]?$)"#, options: .regularExpression), let n = Int(p[2][r]) else { return nil }
    let nextYear = Calendar(identifier: .gregorian).component(.year, from: Date()) + 1
    return Publication(venue: c.name, year: "\(2000 + n > nextYear ? 1900 + n : 2000 + n)", source: "DBLP")
}

func sameTitle(_ a: String, _ b: String) -> Bool {
    func key(_ s: String) -> String { plainText(s).lowercased().filter { $0.isLetter || $0.isNumber } }
    return !key(a).isEmpty && key(a) == key(b)
}

func parseArxivNotes(_ data: Data) throws -> [String: (note: String, doi: String)] {
    let xml = try XMLDocument(data: data)
    var out: [String: (String, String)] = [:]
    for e in try xml.nodes(forXPath: "//*[local-name()='entry']") {
        func text(_ name: String) -> String { ((try? e.nodes(forXPath: "*[local-name()='\(name)']"))?.first?.stringValue ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        if let id = arxivID(text("id")) { out[id] = ([text("journal_ref"), text("comment")].filter { !$0.isEmpty }.joined(separator: ". "), text("doi")) }
    }
    return out
}

/// One entry per requested id, null where Semantic Scholar does not know the paper.
func parseSemanticScholar(_ data: Data) throws -> [(doi: String, dblp: String)?] {
    struct Paper: Decodable { var externalIds: IDs? }
    struct IDs: Decodable { var DOI: String?, DBLP: String? }
    return try JSONDecoder().decode([Paper?].self, from: data).map { p in p.map { ($0.externalIds?.DOI ?? "", $0.externalIds?.DBLP ?? "") } }
}

/// OpenReview also lists papers under review, rejected and withdrawn, workshop papers and copies of preprints.
func parseOpenReview(_ data: Data, title: String) throws -> Publication? {
    struct Reply: Decodable { var notes: [Note] }
    struct Note: Decodable { var id: String, pdate: Double?, content: Content }
    struct Content: Decodable { var title: Text?, venue: Text?, venueid: Text? }
    struct Text: Decodable {
        var value: String?
        enum Key: CodingKey { case value }
        init(from d: Decoder) throws { value = (try? d.container(keyedBy: Key.self).decode(String.self, forKey: .value)) ?? (try? d.singleValueContainer().decode(String.self)) }
    }
    let notes = try JSONDecoder().decode(Reply.self, from: data).notes.filter { sameTitle($0.content.title?.value ?? "", title) }
    let copied = "OpenReview.net/Public_Article"  // records taken over from DBLP, with only the venue to go by
    return (notes.filter { $0.content.venueid?.value != copied } + notes.filter { $0.content.venueid?.value == copied }).lazy.compactMap { n -> Publication? in
        let id = n.content.venueid?.value ?? "", venue = n.content.venue?.value ?? "", url = "https://openreview.net/forum?id=\(n.id)"
        guard venue.range(of: #"(?i)submi|reject|withdr|workshop|under review|findings"#, options: .regularExpression) == nil else { return nil }
        if id == "TMLR", let when = n.pdate {
            return Publication(venue: journals["TMLR"]!, year: "\(Calendar.current.component(.year, from: Date(timeIntervalSince1970: when / 1000)))", type: "journalArticle", url: url, source: "OpenReview")
        }
        let p = id.split(separator: "/").map(String.init), v = venue.split(separator: " ").map(String.init)
        if id == copied {  // "ICRA 2026", "ECCV (42) 2026"
            guard v.count == 2 || v.count == 3 && v[1].hasPrefix("("), let c = conference(v[0]), v.last!.range(of: #"^20\d\d$"#, options: .regularExpression) != nil else { return nil }
            return Publication(venue: c.name, year: v.last!, url: url, source: "DBLP")
        }
        guard let y = p.firstIndex(where: { $0.range(of: #"^20\d\d$"#, options: .regularExpression) != nil }), y > 0,
              let c = conference(p[y - 1].replacingOccurrences(of: ".cc", with: "").replacingOccurrences(of: ".org", with: "")) else { return nil }
        guard p[0] == "dblp.org" ? p[1] == "conf" : p.count == y + 2 && (p.last == "Conference" || p.last!.hasSuffix("_Track")) else { return nil }
        return Publication(venue: c.name, year: p[y], url: url, source: "OpenReview")
    }.first
}

extension Publication {
    /// A Crossref record. Preprint servers register DOIs there as well.
    init?(_ record: Item) {
        guard record.type != "preprint", !record.venue.isEmpty, !record.year.isEmpty else { return nil }
        self.init(venue: record.venue, year: record.year, type: record.type, volume: record.volume, issue: record.issue, pages: record.pages, doi: record.doi, url: record.url, source: "Crossref")
    }
    /// A record found by searching for the title. Other papers can have the same one.
    init?(_ record: Item, of item: Item) {
        func names(_ i: Item) -> Set<String> { Set(i.creators.map { $0.last.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }) }
        guard sameTitle(record.title, item.title), item.creators.isEmpty || !names(record).isDisjoint(with: names(item)) else { return nil }
        self.init(record)
    }
}

extension Search {
    /// Looks for the formal publication of each entry. `settled` gets results as they come; nil means none was found.
    /// Two bulk requests and Crossref settle most papers. OpenReview allows 20 a minute, so it only sees the rest,
    /// and of those already found only one that is asked about by itself.
    public func publications(of items: [Item], settled: @MainActor @Sendable ([String: Publication?]) -> Void) async throws {
        var failed: [String] = []
        func attempt<T>(_ source: String, _ work: () async throws -> T) async throws -> T? {
            do { return try await work() } catch {
                try Task.checkCancellation()
                if !failed.contains(source) { failed.append(source) }
                return nil
            }
        }
        func arxiv(_ item: Item) -> String? { item.arxiv.isEmpty ? nil : arxivID("arxiv:" + item.arxiv) }

        var notes: [String: (note: String, doi: String)] = [:], doi: [String: String] = [:], dblp: [String: String] = [:]
        for chunk in Set(items.compactMap(arxiv)).sorted().chunks(of: 100) {
            var c = URLComponents(string: "https://export.arxiv.org/api/query")!
            c.queryItems = [URLQueryItem(name: "id_list", value: chunk.joined(separator: ",")), URLQueryItem(name: "max_results", value: "\(chunk.count)")]
            if let found = try await attempt("arXiv", { try parseArxivNotes(try await patient(request(c.url!), every: 3)) }) { notes.merge(found) { $1 } }
        }
        for chunk in items.compactMap({ item in (arxiv(item).map { "ARXIV:" + $0 } ?? item.publisherDOI.map { "DOI:" + $0 }).map { (item.id, $0) } }).chunks(of: 400) {
            var r = request(URL(string: "https://api.semanticscholar.org/graph/v1/paper/batch?fields=externalIds")!)
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONEncoder().encode(["ids": chunk.map(\.1)])
            guard let found = try await attempt("Semantic Scholar", { try parseSemanticScholar(try await patient(r, every: 1)) }), found.count == chunk.count else { continue }
            for ((id, _), paper) in zip(chunk, found) { if let paper { (doi[id], dblp[id]) = (paper.doi, paper.dblp) } }
        }
        for item in items {
            doi[item.id] = [item.doi, doi[item.id] ?? "", arxiv(item).flatMap { notes[$0]?.doi } ?? ""].first { !$0.isEmpty && !$0.lowercased().contains("arxiv") }
        }

        var records: [String: Publication] = [:]
        for chunk in Set(doi.values.map { $0.lowercased() }).sorted().chunks(of: 40) {
            var c = URLComponents(string: "https://api.crossref.org/works")!
            c.queryItems = [URLQueryItem(name: "filter", value: chunk.map { "doi:" + $0 }.joined(separator: ",")), URLQueryItem(name: "rows", value: "\(chunk.count)")]
            let found = try await attempt("Crossref") { try parseCrossref(try await patient(request(c.url!), every: 1)).hits } ?? []
            for hit in found { records[hit.item.doi.lowercased()] = Publication(hit.item) }
        }

        var done: [String: Publication?] = [:], rest: [Item] = []
        for item in items {
            if let p = doi[item.id].flatMap({ records[$0.lowercased()] }) ?? dblp[item.id].flatMap(publication(dblp:)) { done[item.id] = p }
            else if let a = arxiv(item).flatMap({ notes[$0]?.note }).flatMap(acceptance) { done[item.id] = Publication(venue: a.name, year: a.year, source: "作者在 arXiv 的说明") }
            else if item.published == nil || items.count == 1 { rest.append(item) }
            else { done.updateValue(item.published, forKey: item.id) }
        }
        await settled(done)

        for item in rest {
            var c = URLComponents(string: "https://api2.openreview.net/notes/search")!
            c.queryItems = ["term": item.title, "type": "terms", "content": "title", "source": "forum", "limit": "10"].map { URLQueryItem(name: $0, value: $1) }
            var p = try await attempt("OpenReview") { try parseOpenReview(try await patient(request(c.url!), every: 3), title: item.title) }
            if p == .some(nil) {  // a publisher's record often comes long before anyone links it to the preprint
                var c = URLComponents(string: "https://api.crossref.org/works")!
                c.queryItems = [URLQueryItem(name: "query.bibliographic", value: item.title), URLQueryItem(name: "rows", value: "5")]
                p = try await attempt("Crossref") { try parseCrossref(try await patient(request(c.url!), every: 1)).hits.lazy.compactMap { Publication($0.item, of: item) }.first }
            }
            if let p { await settled([item.id: p]) }
        }
        if !failed.isEmpty { throw Failure("\(failed.joined(separator: "、")) 没有回应，有些文章可能没核对全，请过一会儿再试。") }
    }
}

extension Array {
    func chunks(of n: Int) -> [ArraySlice<Element>] { stride(from: 0, to: count, by: n).map { self[$0..<Swift.min($0 + n, count)] } }
}
