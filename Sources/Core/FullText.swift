import CoreServices
import Foundation

/// The ids of the PDFs that contain every word, or a word that starts with it. Spotlight already keeps an index of their
/// text, so the app needs none of its own. nil: Spotlight does not know the PDFs in this folder.
public func pdfs(in folder: URL, containing text: String) -> Set<String>? {
    func ask(_ query: String) -> Set<String>? {
        guard let q = MDQueryCreate(nil, query as CFString, nil, nil) else { return nil }
        MDQuerySetSearchScope(q, [folder.path] as CFArray, 0)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return nil }
        return Set((0..<MDQueryGetResultCount(q)).compactMap { i in
            guard let file = MDQueryGetResultAtIndex(q, i) else { return nil }
            let path = MDItemCopyAttribute(Unmanaged<MDItem>.fromOpaque(file).takeUnretainedValue(), kMDItemPath) as? String
            return path.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        })
    }
    guard let query = spotlightQuery(text) else { return [] }
    guard let found = ask(query) else { return nil }
    return found.isEmpty && ask(#"kMDItemContentType == "com.adobe.pdf""#)?.isEmpty != false ? nil : found
}

func spotlightQuery(_ text: String) -> String? {
    let words = text.precomposedStringWithCompatibilityMapping.split(whereSeparator: \.isWhitespace)
        .map { $0.replacingOccurrences(of: #"([\\"*])"#, with: #"\\$1"#, options: .regularExpression) }
    return words.isEmpty ? nil : words.map { #"kMDItemTextContent == "\#($0)*"cdw"# }.joined(separator: " && ")
}
