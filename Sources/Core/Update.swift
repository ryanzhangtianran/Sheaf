import CryptoKit
import Foundation
import Security

/// A published version of the app.
public struct Release: Sendable {
    public let version: String
    let url: URL, sha: String

    public func isNewer(than old: String) -> Bool { version.compare(old, options: .numeric) == .orderedDescending }

    public static func latest() async throws -> Release {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/ryanzhangtianran/Sheaf/releases/latest")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.setValue("Sheaf", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: r)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Failure(code == 403 || code == 429 ? "GitHub 限制了请求频率，过一会儿再试" : "GitHub 返回错误 \(code)") }
        return try Release(data)
    }

    init(_ data: Data) throws {
        struct Reply: Decodable { var tag_name: String, assets: [Asset] }
        struct Asset: Decodable { var name: String, digest: String?, browser_download_url: URL }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let dmg = reply.assets.first(where: { $0.name.hasSuffix(".dmg") }), let digest = dmg.digest, digest.hasPrefix("sha256:"), dmg.browser_download_url.scheme == "https" else { throw Failure("最新的发布里没有可用的安装包") }
        (version, url, sha) = (String(reply.tag_name.drop { $0 == "v" }), dmg.browser_download_url, String(digest.dropFirst(7)))
    }

    /// Downloads this version and puts it in the place of `app`, which may be running.
    public func install(over app: URL) async throws {
        let (dmg, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: dmg) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("新版没有下载成功，请稍后再试") }
        try await Task.detached { try self.install(dmg, over: app) }.value
    }

    /// Everything is checked before the old app is touched.
    func install(_ dmg: URL, over app: URL) throws {
        guard try Layout.sha(dmg) == sha else { throw Failure("下载的安装包不完整，没有安装") }
        let files = FileManager.default
        let mount = files.temporaryDirectory.appendingPathComponent(newID())
        // On the same disk as the app, so that the exchange is a single step.
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? files.removeItem(at: folder) }
        let new = folder.appendingPathComponent("Sheaf.app")
        try files.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: mount) }
        // A busy system refuses this now and then: "Resource temporarily unavailable".
        try patiently { try run("/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount.path, dmg.path) }
        do { defer { try? run("/usr/bin/hdiutil", "detach", "-force", mount.path) }; try files.copyItem(at: mount.appendingPathComponent("Sheaf.app"), to: new) }
        func info(_ app: URL, _ key: String) -> String? { NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?[key] as? String }
        guard info(new, "CFBundleShortVersionString") == version, info(new, "CFBundleIdentifier") == "local.paperlite" else { throw Failure("安装包里不是 Sheaf \(version)，没有安装") }
        // The keychain hands saved passwords only to an app with the same signature, or else asks each time.
        if let signer = signer(of: app) { try? run("/usr/bin/codesign", "-f", "--timestamp=none", "-s", signer, new.path) }
        try run("/usr/bin/codesign", "--verify", "--strict", new.path)
        _ = try files.replaceItemAt(app, withItemAt: new)
    }
}

/// The certificate an app is signed with, as codesign wants it named. nil for published ones, which have none.
private func signer(of app: URL) -> String? {
    var code: SecStaticCode?, info: CFDictionary?
    guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let own = ((info as? [CFString: Any])?[kSecCodeInfoCertificates] as? [SecCertificate])?.first else { return nil }
    return Insecure.SHA1.hash(data: SecCertificateCopyData(own) as Data).map { String(format: "%02X", $0) }.joined()
}

/// Tries up to four times, waiting longer each time. Blocks its thread.
func patiently(pause: TimeInterval = 1, _ action: () throws -> Void) throws {
    for tried in 1...3 {
        do { return try action() } catch { Thread.sleep(forTimeInterval: pause * Double(tried)) }
    }
    try action()
}

private func run(_ tool: String, _ arguments: String...) throws {
    let p = Process(), errors = Pipe()
    (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: tool), arguments, FileHandle.nullDevice, errors)
    try p.run()
    let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw Failure("新版没有装上：\(said.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))") }
}
