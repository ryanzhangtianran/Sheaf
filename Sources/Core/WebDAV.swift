import Foundation

/// The server turned down one file. The others may still go through.
struct Refused: LocalizedError {
    let code: Int, errorDescription: String?
}

/// Talks to one folder, `<server>/paperlite/`, and touches nothing else on the server.
public final class WebDAV: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public let base: URL
    private let user: String, password: String
    private lazy var session: URLSession = {
        // A cached old copy would look like "the server did not change" and overwrite another device's edit.
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    public init(server: String, user: String, password: String) throws {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else {
            throw Failure("WebDAV 地址无效，需要以 https:// 开头")
        }
        base = url.appendingPathComponent("paperlite", isDirectory: true)
        self.user = user
        self.password = password
    }

    public func close() { session.finishTasksAndInvalidate() }

    /// Creates the folders when missing.
    func prepare() async throws {
        for folder in [base] + Layout.folders.map({ base.appendingPathComponent($0, isDirectory: true) }) {
            let code = try await send("MKCOL", folder).code
            guard [200, 201, 405].contains(code) else { throw failure(code, "创建文件夹") }  // 405: already there
        }
    }

    /// Path -> change tag, for every valid file.
    func list() async throws -> [String: String] {
        var out: [String: String] = [:]
        for folder in Layout.folders {
            for (name, tag) in try await propfind(base.appendingPathComponent(folder, isDirectory: true), depth: "1") ?? [:] where Layout.isValid("\(folder)/\(name)") {
                out["\(folder)/\(name)"] = tag
            }
        }
        return out
    }

    /// nil when the file is not there.
    func tag(_ path: String) async throws -> String? {
        try await propfind(base.appendingPathComponent(path), depth: "0")?[(path as NSString).lastPathComponent]
    }

    func download(_ path: String) async throws -> URL {
        let (file, response) = try await retrying { try await session.download(for: request("GET", base.appendingPathComponent(path))) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { try? FileManager.default.removeItem(at: file); throw failure(code, "下载 \(path)") }
        return file
    }

    /// Returns the new tag ("" if the server did not say), or nil if the server's file is not the `replacing` version.
    func upload(_ file: URL, to path: String, replacing: String?) async throws -> String? {
        if let replacing, try await isOutdated(path, replacing) { return nil }
        var r = request("PUT", base.appendingPathComponent(path))
        if let replacing { ifMatch(&r, replacing) } else { r.setValue("*", forHTTPHeaderField: "If-None-Match") }
        let (_, response) = try await retrying { [r] in try await session.upload(for: r, fromFile: file) }
        let http = response as? HTTPURLResponse
        if http?.statusCode == 412 { return nil }
        guard let http, [200, 201, 204].contains(http.statusCode) else { throw failure(http?.statusCode ?? 0, "上传 \(path)") }
        return http.value(forHTTPHeaderField: "ETag") ?? ""
    }

    /// False if the server's file changed in the meantime.
    func delete(_ path: String, tag: String) async throws -> Bool {
        if try await isOutdated(path, tag) { return false }
        let code = try await send("DELETE", base.appendingPathComponent(path)) { self.ifMatch(&$0, tag) }.code
        if code == 412 { return false }
        guard [200, 204, 404].contains(code) else { throw failure(code, "删除 \(path)") }
        return true
    }

    // shortcut: trusts the server's tags; Apache gives two same-size versions written within one second the same tag, compare hashes if that ever matters
    static func same(_ a: String?, _ b: String?) -> Bool {
        func clean(_ s: String?) -> String? { s.map { $0.replacingOccurrences(of: "W/", with: "").replacingOccurrences(of: "\"", with: "") } }
        return clean(a) == clean(b)
    }

    // MARK: plumbing

    /// Weak tags and the date fallback are not valid in If-Match.
    private func ifMatch(_ r: inout URLRequest, _ tag: String) {
        if tag.hasPrefix("\"") { r.setValue(tag, forHTTPHeaderField: "If-Match") }
    }

    /// Where If-Match cannot be used, the server is asked right before a change. That leaves another device only a moment.
    private func isOutdated(_ path: String, _ tag: String) async throws -> Bool { tag.hasPrefix("\"") ? false : try await !Self.same(self.tag(path), tag) }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 120)
        r.httpMethod = method
        return r
    }

    private func send(_ method: String, _ url: URL, _ edit: (inout URLRequest) -> Void = { _ in }) async throws -> (code: Int, data: Data) {
        var r = request(method, url)
        edit(&r)
        let (data, response) = try await retrying { [r] in try await session.data(for: r) }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func propfind(_ url: URL, depth: String) async throws -> [String: String]? {
        let (code, data) = try await send("PROPFIND", url) {
            $0.setValue(depth, forHTTPHeaderField: "Depth")
            $0.setValue("application/xml", forHTTPHeaderField: "Content-Type")
            $0.httpBody = Data(#"<?xml version="1.0"?><propfind xmlns="DAV:"><prop><getetag/><getlastmodified/><getcontentlength/></prop></propfind>"#.utf8)
        }
        if code == 404 { return nil }
        guard code == 207 else { throw failure(code, "读取目录") }
        var out: [String: String] = [:]
        for r in try XMLDocument(data: data).nodes(forXPath: "//*[local-name()='response']") {
            func text(_ name: String) -> String { ((try? r.nodes(forXPath: ".//*[local-name()='\(name)']"))?.first?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let href = text("href")
            guard !href.hasSuffix("/") else { continue }
            let etag = text("getetag")
            out[(href as NSString).lastPathComponent] = etag.isEmpty ? "\(text("getlastmodified"))|\(text("getcontentlength"))" : etag
        }
        return out
    }

    /// What concerns the whole server is a `Failure` and ends the sync.
    private func failure(_ code: Int, _ action: String) -> Error {
        switch code {
        case 401: return Failure("WebDAV 登录失败，请检查用户名和密码（401）")
        case 403: return Refused(code: code, errorDescription: "WebDAV 没有权限（403）")
        case 404, 409: return Refused(code: code, errorDescription: "WebDAV 地址不存在，请检查网址（\(code)）")
        case 429, 503: return Failure("服务器限制了请求频率，过一会儿再同步即可接着传（\(code)）")
        case 507: return Failure("WebDAV 空间不足")
        default: return Refused(code: code, errorDescription: "\(action)失败（\(code)）")
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(space.authenticationMethod) else { return (.performDefaultHandling, nil) }
        // Never hand the password to a host we were redirected to, and do not retry a wrong one.
        guard space.host == base.host, space.`protocol` == base.scheme, challenge.previousFailureCount == 0 else { return (.rejectProtectionSpace, nil) }
        return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
    }

    /// Some servers hand downloads to a CDN. Any other redirect would silently change the method.
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? {
        task.originalRequest?.httpMethod == "GET" ? newRequest : nil
    }
}
