import CoreGraphics
import Foundation

/// A character as the page draws it. PDFKit says where it is, but not that its font is one for formulas.
struct Glyph {
    let x, baseline, width, size: CGFloat
    let math, italic: Bool
    /// The large signs hang from their baseline.
    let hangs: Bool
    var foot: CGFloat { baseline - size * (hangs ? 1.2 : 0.25) }
    var head: CGFloat { baseline + size * (hangs ? 0.05 : 0.75) }
}

/// Files from anywhere can name places so far off that they fit in no whole number, which would end the app.
func isOnPaper(_ x: CGFloat) -> Bool { abs(x) < 100_000 }

/// Follows the drawing of a page as far as text goes.
// shortcut: only simple fonts, and not inside forms, that is what LaTeX makes; formulas from Word would need the widths of composite fonts
final class GlyphReader {
    private struct Font { var math = false, italic = false, hangs = false, simple = true, first = 0, widths: [CGFloat] = [] }
    private struct State { var ctm = CGAffineTransform.identity, font = Font(), size: CGFloat = 0, chars: CGFloat = 0, words: CGFloat = 0, stretch: CGFloat = 1, leading: CGFloat = 0, rise: CGFloat = 0 }
    private var now = State(), saved: [State] = [], line = CGAffineTransform.identity, at = CGAffineTransform.identity
    private var fonts: [String: Font] = [:], glyphs: [Glyph] = []

    static func glyphs(on page: CGPDFPage) -> [Glyph] {
        guard let table = CGPDFOperatorTableCreate() else { return [] }
        let reader = GlyphReader(), stream = CGPDFContentStreamCreateWithPage(page)
        for (name, callback) in operators { CGPDFOperatorTableSetCallback(table, name, callback) }
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(reader).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner); CGPDFContentStreamRelease(stream); CGPDFOperatorTableRelease(table)
        return reader.glyphs
    }

    private static let mathFont = try! NSRegularExpression(pattern: "CMMI|CMSY|CMEX|CMBSY|MSBM|MSAM|MATH|EU[FS]M|RSFS|STMARY|WASY|DSROM|BBM|BBOLD|FDSYMBOL|MT(MI|SY|EX)|(TX|PX)-?(MI|SY|EX)", options: .caseInsensitive)

    private func font(_ name: String, _ scanner: CGPDFScannerRef) -> Font {
        if let known = fonts[name] { return known }
        var font = Font(), dict: CGPDFDictionaryRef?, base: UnsafePointer<CChar>?, kind: UnsafePointer<CChar>?, list: CGPDFArrayRef?, first = 0
        if let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "Font", name), CGPDFObjectGetValue(object, .dictionary, &dict), let dict {
            if CGPDFDictionaryGetName(dict, "BaseFont", &base), let base {
                let name = String(cString: base)
                font.math = Self.mathFont.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                font.hangs = name.range(of: "CMEX|TXEX|PXEX|MTEX|MathExt", options: [.regularExpression, .caseInsensitive]) != nil
                font.italic = name.range(of: "ital|obli|slant|CMTI|CMBXTI|-(bold)?it", options: [.regularExpression, .caseInsensitive]) != nil
            }
            if CGPDFDictionaryGetName(dict, "Subtype", &kind), let kind { font.simple = ["Type1", "TrueType", "MMType1"].contains(String(cString: kind)) }
            if CGPDFDictionaryGetInteger(dict, "FirstChar", &first) { font.first = first }
            if CGPDFDictionaryGetArray(dict, "Widths", &list), let list {
                font.widths = (0..<CGPDFArrayGetCount(list)).map { var w: CGPDFReal = 0; CGPDFArrayGetNumber(list, $0, &w); return w / 1000 }
            }
        }
        fonts[name] = font
        return font
    }

    private func show(_ string: CGPDFStringRef) {
        guard now.font.simple, let bytes = CGPDFStringGetBytePtr(string) else { return }
        for i in 0..<CGPDFStringGetLength(string) {
            let code = Int(bytes[i]), w = now.font.widths.indices.contains(code - now.font.first) ? now.font.widths[code - now.font.first] : 0
            let place = at.concatenating(now.ctm), start = CGPoint(x: 0, y: now.rise).applying(place)
            let g = Glyph(x: start.x, baseline: start.y, width: w * now.size * now.stretch * place.a, size: abs(now.size * place.d), math: now.font.math, italic: now.font.italic, hangs: now.font.hangs)
            if g.size > 0, [g.x, g.baseline, g.width, g.size].allSatisfy(isOnPaper) { glyphs.append(g) }
            move((w * now.size + now.chars + (code == 32 ? now.words : 0)) * now.stretch)
        }
    }

    private func move(_ x: CGFloat) { at = at.translatedBy(x: x, y: 0) }
    private func nextLine(_ x: CGFloat, _ y: CGFloat) { line = line.translatedBy(x: x, y: y); at = line }

    private typealias Callback = CGPDFOperatorCallback
    private static let operators: [(String, Callback)] = [
        ("q", { _, r in with(r) { $0.saved.append($0.now) } }),
        ("Q", { _, r in with(r) { if let last = $0.saved.popLast() { $0.now = last } } }),
        ("cm", { s, r in with(r) { if let m = matrix(s) { $0.now.ctm = m.concatenating($0.now.ctm) } } }),
        ("BT", { _, r in with(r) { $0.line = .identity; $0.at = .identity } }),
        ("Tm", { s, r in with(r) { if let m = matrix(s) { $0.line = m; $0.at = m } } }),
        ("Td", { s, r in with(r) { let y = number(s), x = number(s); $0.nextLine(x, y) } }),
        ("TD", { s, r in with(r) { let y = number(s), x = number(s); $0.now.leading = -y; $0.nextLine(x, y) } }),
        ("T*", { _, r in with(r) { $0.nextLine(0, -$0.now.leading) } }),
        ("TL", { s, r in with(r) { $0.now.leading = number(s) } }),
        ("Tc", { s, r in with(r) { $0.now.chars = number(s) } }),
        ("Tw", { s, r in with(r) { $0.now.words = number(s) } }),
        ("Tz", { s, r in with(r) { $0.now.stretch = number(s) / 100 } }),
        ("Ts", { s, r in with(r) { $0.now.rise = number(s) } }),
        ("Tf", { s, r in with(r) {
            $0.now.size = number(s)
            var name: UnsafePointer<CChar>?
            if CGPDFScannerPopName(s, &name), let name { $0.now.font = $0.font(String(cString: name), s) }
        } }),
        ("Tj", { s, r in with(r) { if let text = string(s) { $0.show(text) } } }),
        ("'", { s, r in with(r) { $0.nextLine(0, -$0.now.leading); if let text = string(s) { $0.show(text) } } }),
        ("\"", { s, r in with(r) {
            let text = string(s)
            $0.now.chars = number(s); $0.now.words = number(s)
            $0.nextLine(0, -$0.now.leading)
            if let text { $0.show(text) }
        } }),
        ("TJ", { s, r in with(r) {
            var list: CGPDFArrayRef?
            guard CGPDFScannerPopArray(s, &list), let list else { return }
            for i in 0..<CGPDFArrayGetCount(list) {
                var text: CGPDFStringRef?, back: CGPDFReal = 0
                if CGPDFArrayGetString(list, i, &text), let text { $0.show(text) }
                else if CGPDFArrayGetNumber(list, i, &back) { $0.move(-back / 1000 * $0.now.size * $0.now.stretch) }
            }
        } }),
    ]

    private static func with(_ pointer: UnsafeMutableRawPointer?, _ body: (GlyphReader) -> Void) { body(Unmanaged<GlyphReader>.fromOpaque(pointer!).takeUnretainedValue()) }
    private static func number(_ s: CGPDFScannerRef) -> CGFloat { var n: CGPDFReal = 0; CGPDFScannerPopNumber(s, &n); return n }
    private static func string(_ s: CGPDFScannerRef) -> CGPDFStringRef? { var t: CGPDFStringRef?; CGPDFScannerPopString(s, &t); return t }
    private static func matrix(_ s: CGPDFScannerRef) -> CGAffineTransform? {
        let n = (0..<6).map { _ in number(s) }  // the last one first
        return CGAffineTransform(a: n[5], b: n[4], c: n[3], d: n[2], tx: n[1], ty: n[0])
    }
}
