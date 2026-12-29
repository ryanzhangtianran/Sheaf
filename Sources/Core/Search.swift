import Foundation

public enum Source: String { case arxiv = "arXiv", ieee = "IEEE" }

public struct Hit: Identifiable {
    public var item: Item
    /// Only arXiv has a freely downloadable PDF.
    public var pdf: URL?
    public var id: String { item.doi + item.arxiv + item.title }
}

public actor Search {
    public static let shared = Search()
    public static let pageSize = 25
    static let busy = "请求太频繁，请过一会儿再试"
    private var nextCall: [String: Date] = [:]

    public func run(_ source: Source, _ query: String, start: Int = 0) async throws -> (hits: [Hit], total: Int) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        switch source {
        case .arxiv: return try parseArxiv(try await patient(request(arxivURL(query, start: start)), every: 3))
        case .ieee:
            var found = try parseCrossref(try await patient(request(ieeeURL(query, start: start)), every: 1))
            await addAbstracts(&found.hits)
            return found
        }
    }

    /// Both sites at once, or the only one that knows what was typed. A site that fails is named, and only when none answers is it an error.
    /// arXiv takes a second and Crossref often ten, so `early` gets what arXiv has while the other is still searching.
    public func everywhere(_ query: String, page: Int, early: @escaping @MainActor @Sendable ([Hit]) -> Void = { _ in }) async throws -> (hits: [Hit], more: Bool, failed: [Source]) {
        let wanted = sources(for: query)
        @Sendable func ask(_ s: Source) async -> Result<(hits: [Hit], total: Int), Error>? {
            guard wanted.contains(s) else { return nil }
            do {
                let found = try await run(s, query, start: page * Search.pageSize)
                if s == .arxiv, wanted.count > 1 { await early(found.hits) }
                return .success(found)
            } catch { return .failure(error) }
        }
        async let a = ask(.arxiv), i = ask(.ieee)
        let answers = await [(Source.arxiv, a), (.ieee, i)]
        try Task.checkCancellation()
        let failed = answers.filter { if case .failure = $0.1 { true } else { false } }.map(\.0)
        if failed.count == wanted.count, case .failure(let error)? = answers.first(where: { $0.0 == failed[0] })?.1 { throw error }
        let found = answers.map { try? $0.1?.get() }
        return (merged(arxiv: found[0]?.hits ?? [], ieee: found[1]?.hits ?? []), found.contains { $0.map { $0.total > (page + 1) * Search.pageSize } ?? false }, failed)
    }

    /// The results are useful without abstracts too, so a problem here is not reported.
    func addAbstracts(_ hits: inout [Hit]) async {
        let abstracts = await (try? abstracts(of: hits.filter { $0.item.abstract.isEmpty }.map(\.item.doi))) ?? [:]
        for i in hits.indices { if let text = abstracts[hits[i].item.doi.lowercased()] { hits[i].item.abstract = text } }
    }

    /// IEEE does not deposit abstracts with Crossref. OpenAlex has nearly all of them, and allows 1000 requests a day without a key.
    private func abstracts(of dois: [String]) async throws -> [String: String] {
        let dois = dois.filter { !$0.contains(",") && !$0.contains("|") }  // these separate the values of a filter
        guard !dois.isEmpty else { return [:] }
        var c = URLComponents(string: "https://api.openalex.org/works")!
        c.queryItems = ["filter": "doi:" + dois.joined(separator: "|"), "select": "doi,abstract_inverted_index", "per-page": "\(Search.pageSize)"].map { URLQueryItem(name: $0, value: $1) }
        var r = request(c.url!)
        r.timeoutInterval = 8  // the results wait for this
        let (data, response) = try await URLSession.shared.data(for: r)
        try check(response)
        return try parseOpenAlex(data)
    }

    /// Downloads to a temporary file that the caller moves or deletes.
    public func downloadPDF(_ url: URL, started: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> URL {
        try await wait(for: url.host!, 3)  // only the start: several can be on their way
        let (temp, response) = try await retrying { try await URLSession.shared.download(for: request(url), delegate: Starting(started)) }
        try check(response)
        guard Layout.isPDF(temp) else { try? FileManager.default.removeItem(at: temp); throw Failure("服务器返回的不是 PDF") }
        return temp
    }

    /// Spaces out calls to one server. arXiv's terms allow one request every three seconds.
    private func wait(for host: String, _ seconds: Double) async throws {
        while let left = nextCall[host]?.timeIntervalSinceNow, left > 0 { try await Task.sleep(for: .seconds(left)) }  // one that is cancelled here takes no turn
        nextCall[host] = Date().addingTimeInterval(seconds)
    }

    /// Keeps to the pace, and waits when the server still says it is busy: searches and the check in the background can meet.
    func patient(_ r: URLRequest, every seconds: Double) async throws -> Data {
        for attempt in 1... {
            try await wait(for: r.url!.host!, seconds)
            let (data, response) = try await retrying { try await URLSession.shared.data(for: r) }
            let http = response as? HTTPURLResponse
            if attempt < 6, http?.statusCode == 429 || http?.statusCode == 503 {
                let asked = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 0
                try await Task.sleep(for: .seconds(min(60, max(asked, Double(attempt) * 3))))
                continue
            }
            try check(response)
            return data
        }
        fatalError("unreachable")
    }

    func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 60)
        r.setValue("Sheaf", forHTTPHeaderField: "User-Agent")
        return r
    }

    private func check(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429 || code == 503 { throw Failure(Search.busy) }
        guard code == 200 else { throw Failure("服务器返回错误 \(code)") }
    }
}

private final class Starting: NSObject, URLSessionTaskDelegate, Sendable {
    let started: @Sendable (Progress) -> Void
    init(_ started: @escaping @Sendable (Progress) -> Void) { self.started = started }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { started(task.progress) }
}

extension Item {
    public var arxivPDF: URL? { arxiv.isEmpty ? nil : arxivID("arxiv:" + arxiv).flatMap { URL(string: "https://arxiv.org/pdf/\($0)") } }
}

/// Numbers and arXiv's field syntax only mean something to one of the sites.
func sources(for query: String) -> [Source] {
    if (arxivID(query) ?? arxivID("arxiv:" + query)) != nil { return [.arxiv] }
    if query.range(of: doiPattern, options: .regularExpression) != nil { return [.ieee] }
    return query.range(of: arxivFields, options: .regularExpression) != nil ? [.arxiv] : [.ieee, .arxiv]
}
private let doiPattern = #"10\.\d{4,9}/[^\s,]+"#, arxivFields = #"\b(ti|au|abs|cat|all|jr|co):"#

func isDOI(_ s: String) -> Bool { s.range(of: "^\(doiPattern)$", options: .regularExpression) != nil }

extension URLComponents {
    /// URLComponents leaves a plus as it is, and servers read it as a space.
    var address: URL {
        var c = self
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
}

/// Takes turns, as each site has its best match first. A paper that is on both is shown once, from arXiv, which has the PDF.
/// shortcut: only within one page of results, compare with the earlier pages when doubles turn up there.
func merged(arxiv: [Hit], ieee: [Hit]) -> [Hit] {
    let ieee = ieee.filter { i in !arxiv.contains { sameTitle($0.item.title, i.item.title) } }
    return (0..<max(arxiv.count, ieee.count)).flatMap { n in [arxiv, ieee].compactMap { n < $0.count ? $0[n] : nil } }
}

public func arxivURL(_ query: String, start: Int) -> URL {
    var c = URLComponents(string: "https://export.arxiv.org/api/query")!
    let page = [URLQueryItem(name: "start", value: "\(start)"), URLQueryItem(name: "max_results", value: "\(Search.pageSize)")]
    if let id = arxivID(query) ?? arxivID("arxiv:" + query) {
        c.queryItems = [URLQueryItem(name: "id_list", value: id)] + page
    } else {
        // arXiv field syntax such as "ti:diffusion AND au:chi" goes through unchanged.
        let raw = query.range(of: arxivFields, options: .regularExpression) != nil
        let words = query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        c.queryItems = [URLQueryItem(name: "search_query", value: raw ? query : words.map { "all:\($0)" }.joined(separator: " AND ")),
                        URLQueryItem(name: "sortBy", value: "relevance")] + page
    }
    return c.url!
}

public func parseArxiv(_ data: Data) throws -> (hits: [Hit], total: Int) {
    let xml = try XMLDocument(data: data)
    func text(_ n: XMLNode, _ path: String) -> String {
        ((try? n.nodes(forXPath: path))?.first?.stringValue ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    let hits = try xml.nodes(forXPath: "//*[local-name()='entry']").compactMap { e -> Hit? in
        let link = text(e, "*[local-name()='id']")
        guard let id = arxivID(link) else { return nil }
        var item = Item()
        item.type = "preprint"
        item.title = text(e, "*[local-name()='title']")
        item.creators = try e.nodes(forXPath: "*[local-name()='author']/*[local-name()='name']").compactMap(\.stringValue).filter { $0.contains(where: \.isLetter) }.map { Creator(full: $0) }  // "NVIDIA, :, Jane Doe" has a colon for an author
        item.date = String(text(e, "*[local-name()='published']").prefix(10))
        item.venue = "arXiv"
        item.arxiv = id
        item.doi = text(e, "*[local-name()='doi']")
        item.url = "https://arxiv.org/abs/\(id)"
        item.abstract = text(e, "*[local-name()='summary']")
        item.tags = try e.nodes(forXPath: "*[local-name()='category']/@term").compactMap(\.stringValue)
        return Hit(item: item, pdf: item.arxivPDF)
    }
    return (hits, Int(text(xml, "//*[local-name()='totalResults']")) ?? hits.count)
}

/// IEEE Xplore's own API needs a key, so this reads the records IEEE (member 263) deposits with Crossref.
public func ieeeURL(_ query: String, start: Int) -> URL {
    var c = URLComponents(string: "https://api.crossref.org/works")!
    var filter = "member:263,type:journal-article,type:proceedings-article"
    let doi = query.range(of: doiPattern, options: .regularExpression).map { String(query[$0]) }
    if let doi { filter = "doi:\(doi)" }
    c.queryItems = [URLQueryItem(name: "filter", value: filter), URLQueryItem(name: "rows", value: "\(Search.pageSize)"), URLQueryItem(name: "offset", value: "\(start)")]
    if doi == nil { c.queryItems!.append(URLQueryItem(name: "query.bibliographic", value: query)) }
    return c.address
}

public func parseCrossref(_ data: Data) throws -> (hits: [Hit], total: Int) {
    struct Reply: Decodable { var message: Message }
    struct Message: Decodable {
        var items: [Work]; var total: Int
        enum CodingKeys: String, CodingKey { case items, total = "total-results" }
    }
    struct Name: Decodable { var given: String?, family: String?, name: String? }
    struct When: Decodable {
        var parts: [[Int?]]
        enum CodingKeys: String, CodingKey { case parts = "date-parts" }
    }
    struct Work: Decodable {
        var DOI: String, type: String?, title: [String]?, container: [String]?, author: [Name]?, issued: When?
        var page: String?, volume: String?, issue: String?, abstract: String?
        enum CodingKeys: String, CodingKey { case DOI, type, title, container = "container-title", author, issued, page, volume, issue, abstract }
    }
    let m = try JSONDecoder().decode(Reply.self, from: data).message
    return (m.items.map { w in
        var item = Item()
        // Springer books of proceedings have the series first and the conference last.
        let container = plainText((w.type == "book-chapter" ? w.container?.last : w.container?.first) ?? "")
        item.type = w.type == "posted-content" ? "preprint" : w.type == "proceedings-article" || w.type == "book-chapter" ? "conferencePaper" : "journalArticle"
        item.title = plainText(w.title?.first ?? "（无标题）")
        item.creators = (w.author ?? []).map { Creator(first: $0.given ?? "", last: $0.family ?? $0.name ?? "") }
        item.date = (w.issued?.parts.first ?? []).compactMap { $0 }.map { String(format: "%02d", $0) }.joined(separator: "-")
        item.venue = container
        item.volume = w.volume ?? ""
        item.issue = w.issue ?? ""
        item.pages = w.page ?? ""
        item.doi = w.DOI
        item.url = "https://doi.org/\(w.DOI)"
        item.abstract = plainText(w.abstract ?? "")
        return Hit(item: item, pdf: nil)
    }, m.total)
}

/// Lowercase DOI -> abstract, which OpenAlex gives as the positions of each word.
func parseOpenAlex(_ data: Data) throws -> [String: String] {
    struct Reply: Decodable { var results: [Work] }
    struct Work: Decodable { var doi: String?, abstract_inverted_index: [String: [Int]]? }
    var out: [String: String] = [:]
    for w in try JSONDecoder().decode(Reply.self, from: data).results {
        guard let doi = w.doi?.lowercased().replacingOccurrences(of: "https://doi.org/", with: ""), let index = w.abstract_inverted_index, !index.isEmpty else { continue }
        out[doi] = plainText(index.flatMap { word, at in at.map { ($0, word) } }.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: " "))
    }
    return out
}
