import Foundation

public enum Source: String, CaseIterable { case arxiv = "arXiv", ieee = "IEEE" }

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
        case .arxiv: return try parseArxiv(try await arxiv(arxivURL(query, start: start)))
        case .ieee: return try parseCrossref(try await fetch(ieeeURL(query, start: start)))
        }
    }

    /// Downloads to a temporary file that the caller deletes.
    public func downloadPDF(_ url: URL) async throws -> URL {
        try await wait(for: "export.arxiv.org", 3)
        let (temp, response) = try await URLSession.shared.download(for: request(url))
        try check(response)
        guard Layout.isPDF(temp) else { try? FileManager.default.removeItem(at: temp); throw Failure("服务器返回的不是 PDF") }
        return temp
    }

    private func arxiv(_ url: URL) async throws -> Data {
        try await wait(for: "export.arxiv.org", 3)
        return try await fetch(url)
    }

    /// Spaces out calls to one server. arXiv's terms allow one request every three seconds.
    private func wait(for host: String, _ seconds: Double) async throws {
        let at = max(Date(), nextCall[host] ?? .distantPast)
        nextCall[host] = at.addingTimeInterval(seconds)
        try await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
    }

    /// For long jobs: keeps to the pace, and waits when the server still says it is busy.
    func patient(_ r: URLRequest, every seconds: Double) async throws -> Data {
        for attempt in 1... {
            try await wait(for: r.url!.host!, seconds)
            let (data, response) = try await URLSession.shared.data(for: r)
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
        r.setValue("Sheaf/0.2", forHTTPHeaderField: "User-Agent")
        return r
    }

    private func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request(url))
        try check(response)
        return data
    }

    private func check(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429 || code == 503 { throw Failure(Search.busy) }
        guard code == 200 else { throw Failure("服务器返回错误 \(code)") }
    }
}

extension Item {
    public var arxivPDF: URL? { arxiv.isEmpty ? nil : arxivID("arxiv:" + arxiv).flatMap { URL(string: "https://arxiv.org/pdf/\($0)") } }
}

public func arxivURL(_ query: String, start: Int) -> URL {
    var c = URLComponents(string: "https://export.arxiv.org/api/query")!
    let page = [URLQueryItem(name: "start", value: "\(start)"), URLQueryItem(name: "max_results", value: "\(Search.pageSize)")]
    if let id = arxivID(query) ?? arxivID("arxiv:" + query) {
        c.queryItems = [URLQueryItem(name: "id_list", value: id)] + page
    } else {
        // arXiv field syntax such as "ti:diffusion AND au:chi" goes through unchanged.
        let raw = query.range(of: #"\b(ti|au|abs|cat|all|jr|co):"#, options: .regularExpression) != nil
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
        item.creators = try e.nodes(forXPath: "*[local-name()='author']/*[local-name()='name']").map { Creator(full: $0.stringValue ?? "") }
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
    let doi = query.range(of: #"10\.\d{4,9}/[^\s,]+"#, options: .regularExpression).map { String(query[$0]) }
    if let doi { filter = "doi:\(doi)" }
    c.queryItems = [URLQueryItem(name: "filter", value: filter), URLQueryItem(name: "rows", value: "\(Search.pageSize)"), URLQueryItem(name: "offset", value: "\(start)")]
    if doi == nil { c.queryItems!.append(URLQueryItem(name: "query.bibliographic", value: query)) }
    return c.url!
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
