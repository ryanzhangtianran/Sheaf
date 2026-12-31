import PDFKit

/// A piece of a page that is shown as it is instead of being translated.
public struct Formula {
    let page: PDFPage
    var rect: CGRect
    /// Of the text around it.
    let baseline: CGFloat, body: CGFloat
    /// Stands on lines of its own.
    public var block = false
    public var text: String
}

/// Selected text with its formulas taken out: "a sample {v1} is", which translation services leave alone.
public struct Passage {
    /// Joined lines, as PDFKit reads them. Formulas come out garbled.
    public let plain: String
    public private(set) var marked = ""
    public private(set) var formulas: [Formula] = []

    public init(_ selection: PDFSelection) {
        plain = unwrapped(selection.string ?? "")
        var out = ""
        for page in selection.pages {
            guard let text = page.string.map({ $0 as NSString }) else { continue }
            let glyphs = page.rotation == 0 ? page.pageRef.map(GlyphReader.glyphs) ?? [] : []  // on a turned page formulas are not found, only its text
            for i in 0..<selection.numberOfTextRanges(on: page) {
                let range = NSIntersectionRange(selection.range(at: i, on: page), NSRange(location: 0, length: text.length))
                var from = range.location
                for (place, formula) in glyphs.contains { $0.math || $0.italic } ? Line(page, text, range, glyphs).formulas() : [] where place.lowerBound >= from {  // a space can fall inside a formula
                    out += text.substring(with: NSRange(location: from, length: place.lowerBound - from))
                    if let formula { formulas.append(formula); out += " {v\(formulas.count)} " } else { out += " " }
                    from = place.upperBound
                }
                out += text.substring(with: NSRange(location: from, length: NSMaxRange(range) - from)) + "\n"
            }
        }
        marked = formulas.isEmpty ? plain : unwrapped(out).replacingOccurrences(of: " +", with: " ", options: .regularExpression)
    }

    /// Whether anything but formulas is left to translate.
    public var hasWords: Bool { marked.replacingOccurrences(of: Self.mark, with: "", options: .regularExpression).contains(where: \.isLetter) }

    static let mark = "[{｛]\\s*[vV]\\s*(\\d+)\\s*[}｝]"

    public enum Part { case text(String), formula(Int) }

    /// A translation cut at its formulas, with a space on both sides of them but not at punctuation. nil when some got lost on the way.
    public func parts(of translation: String) -> [Part]? {
        let s = translation as NSString
        var parts: [Part] = [], from = 0, seen = Set<Int>()
        for m in try! NSRegularExpression(pattern: Self.mark).matches(in: translation, range: NSRange(location: 0, length: s.length)) {
            guard let n = Int(s.substring(with: m.range(at: 1))), formulas.indices.contains(n - 1) else { return nil }
            parts += [.text(spaced(s.substring(with: NSRange(location: from, length: m.range.location - from)), after: from > 0, before: true)), .formula(n - 1)]
            seen.insert(n)
            from = NSMaxRange(m.range)
        }
        parts.append(.text(spaced(s.substring(from: from), after: from > 0, before: false)))
        return seen.count == formulas.count ? parts : nil
    }

    private func spaced(_ s: String, after: Bool, before: Bool) -> String {
        let text = s.trimmingCharacters(in: .whitespaces)
        guard let first = text.first, let last = text.last else { return after && before ? " " : "" }
        return (after && !first.isNewline && !"，。、；：！？）」』”’》,.;:!?)]".contains(first) ? " " : "") + text + (before && !last.isNewline && !"，。、；：！？（「『“‘《([".contains(last) ? " " : "")
    }
}

/// A formula cut out of its page: only where there is ink, to be shown in the colour of the text.
public struct Picture {
    public let image: NSImage
    /// How far it reaches below the line of text.
    public let drop: CGFloat
}

extension Passage {
    /// Next to text of this size, no wider than `limit`. Small: one byte for each pixel.
    public func pictures(size: CGFloat = 14, limit: CGFloat) -> [Picture?] {
        var out = [Picture?](repeating: nil, count: formulas.count)
        for (page, those) in Dictionary(grouping: formulas.indices, by: { ObjectIdentifier(formulas[$0].page) }).values.map({ (formulas[$0[0]].page, $0) }) {
            let area = those.reduce(CGRect.null) { $0.union(formulas[$1].rect) }.insetBy(dx: -1, dy: -1)
            let scale = min(2 * size / formulas[those[0]].body, sqrt(8_000_000 / (area.width * area.height)))
            let w = Int(area.width * scale), h = Int(area.height * scale)
            // The page is drawn once for all its formulas, without its annotations, or a highlight would show.
            guard w > 0, h > 0, let drawn = page.pageRef, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue), let ink = c.data?.assumingMemoryBound(to: UInt8.self) else { continue }
            c.setFillColor(gray: 1, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.scaleBy(x: scale, y: scale); c.translateBy(x: -area.minX, y: -area.minY)
            c.drawPDFPage(drawn)
            for i in those {
                let f = formulas[i], left = max(0, Int((f.rect.minX - area.minX) * scale)), right = min(w, Int((f.rect.maxX - area.minX) * scale))
                var top = max(0, Int((area.maxY - f.rect.maxY) * scale)), bottom = min(h, Int((area.maxY - f.rect.minY) * scale))
                guard left < right, top < bottom else { continue }
                // Ink at the very edge, with a gap after it, belongs to the line above or below.
                func blank(_ y: Int) -> Bool { (left..<right).allSatisfy { ink[y * w + $0] >= 200 } }
                let edge = (bottom - top) / 4
                if !blank(top), let gap = (top..<top + edge).first(where: blank) { top = gap }
                if !blank(bottom - 1), let gap = (bottom - edge..<bottom).last(where: blank) { bottom = gap }
                var x0 = right, x1 = left, y0 = bottom, y1 = top
                for y in top..<bottom { for x in left..<right where ink[y * w + x] < 200 { x0 = min(x0, x); x1 = max(x1, x + 1); y0 = min(y0, y); y1 = max(y1, y + 1) } }
                guard x0 < x1, y0 < y1 else { continue }
                let wide = x1 - x0, high = y1 - y0
                guard let mask = CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue), let alpha = mask.data?.assumingMemoryBound(to: UInt8.self) else { continue }
                for y in 0..<high { for x in 0..<wide { alpha[y * wide + x] = 255 - ink[(y0 + y) * w + x0 + x] } }
                guard let cut = mask.makeImage() else { continue }
                let points = size / f.body / scale, fit = min(1, limit / (CGFloat(wide) * points)) * points
                let image = NSImage(cgImage: cut, size: NSSize(width: CGFloat(wide) * fit, height: CGFloat(high) * fit))
                image.isTemplate = true
                out[i] = Picture(image: image, drop: max(0, CGFloat(y1) - (area.maxY - f.baseline) * scale) * fit)
            }
        }
        return out
    }
}

/// Finds the formulas in a stretch of a page: characters in a font for formulas, and what belongs to them in other fonts, such as digits, brackets and "log".
private struct Line {
    struct Char {
        let index: Int, s: String, line: Int
        let x0, x1, baseline, size, foot, head: CGFloat, italic: Bool
        var inside: Bool
        /// Next to another letter.
        var word = false
        var letter: Bool { s.first!.isLetter }
        var digit: Bool { s.first!.isNumber }
    }
    let page: PDFPage, text: NSString, glyphs: [Glyph]
    let chars: [Char], body: CGFloat, rows: [Int: CGFloat]

    init(_ page: PDFPage, _ text: NSString, _ range: NSRange, _ glyphs: [Glyph]) {
        (self.page, self.text, self.glyphs) = (page, text, glyphs)
        var chars: [Char] = [], row = 0
        let near = Dictionary(grouping: glyphs) { Int($0.x.rounded()) }
        text.enumerateSubstrings(in: range, options: .byComposedCharacterSequences) { s, r, _, _ in
            if s == "\n" { row += 1 }
            guard let s, s.contains(where: { !$0.isWhitespace }), let at = page.selection(for: r)?.bounds(for: page), at.width > 0, isOnPaper(at.minX), isOnPaper(at.maxX), isOnPaper(at.minY) else { return }
            // PDFKit shares the space between two words out to the letters beside it.
            let x = Int(at.minX.rounded()), foot = at.minY + at.height * 0.25
            func distance(_ g: Glyph) -> CGFloat { abs(g.baseline - foot) + abs(g.x - at.minX) + 3 * abs(g.width - at.width) }
            let here = (x - 2...x + 2).flatMap { near[$0] ?? [] }.filter { abs($0.baseline - foot) < at.height }
            let glyph = here.min { distance($0) < distance($1) }
            // The second letter of a ligature has no glyph of its own.
            let baseline = glyph?.baseline ?? chars.last?.baseline ?? foot, size = glyph?.size ?? chars.last?.size ?? 10
            chars.append(Char(index: r.location, s: s, line: row, x0: glyph?.x ?? at.minX, x1: glyph.map { $0.x + $0.width } ?? at.maxX, baseline: baseline, size: size, foot: glyph?.foot ?? baseline - size * 0.25, head: glyph?.head ?? baseline + size * 0.75, italic: glyph?.italic ?? false,
                                   inside: glyph?.math == true && !"•◦▪†‡§¶∗⋆✓▷►■□".contains(s)))
        }
        self.chars = chars
        let sizes = chars.filter { $0.letter && !$0.inside }.map(\.size).sorted()
        body = sizes.isEmpty ? 10 : sizes[sizes.count / 2]
        rows = Dictionary(grouping: chars, by: \.line).mapValues { $0.map(\.size).max()! }
    }

    private static let functions: Set = ["log", "exp", "ln", "min", "max", "arg", "argmin", "argmax", "sin", "cos", "tan", "tanh", "sup", "inf", "lim", "det", "diag", "softmax", "sign", "Var", "Pr", "tr"]

    /// Whether the outsider `o` belongs to its neighbour `f` in a formula.
    private func belongs(_ o: Char, to f: Char, after: Bool, gap: CGFloat) -> Bool {
        let gap = gap / body
        guard gap > -1.5, gap < 0.6, abs(o.baseline - f.baseline) < body * 0.9 else { return false }
        if o.size < max(f.size, rows[o.line]!) * 0.86 { return gap < 0.15 }
        let tied = "=+−×<>≤≥∼≈∈/|∥→←:·([{,".contains(f.s)
        switch o.s {
        case _ where o.letter: return gap < 0.08 || (tied && f.s != "," && o.italic && !o.word)
        case _ where o.digit: return gap < 0.1 || (tied && f.s != ",") || gap < 0.2
        case "=", "+", "−", "<", ">", "/", "|", "*", "'", "′", "%", "!": return true
        case ":": return f.s == "=" && !after
        case "(", "[", "{": return gap < 0.12 || (after && tied && f.s != ",")
        case ")", "]", "}": return gap < 0.2
        case ",", ".": return gap < (after ? 0.1 : 0.22)
        default: return false
        }
    }

    /// In the order of the text. Without a formula, a space takes the place: of what an earlier one already shows, or of nothing.
    func formulas() -> [(Range<Int>, Formula?)] {
        var c = chars
        for i in c.indices {
            func joins(_ j: Int) -> Bool { c.indices.contains(j) && c[j].letter && max(c[j].x0 - c[i].x1, c[i].x0 - c[j].x1) < body * 0.08 && c[j].size == c[i].size && c[j].line == c[i].line }
            func dotted(_ step: Int) -> Bool { c.indices.contains(i + 2 * step) && c[i + step].s == "." && c[i + 2 * step].letter && abs(c[i + 2 * step].x0 - c[i].x0) < body * 1.2 }  // e.g.
            c[i].word = joins(i - 1) || joins(i + 1) || dotted(1) || dotted(-1)
            // Some papers set variables in the italics of their text.
            let index = i + 1 < c.count && c[i + 1].size < c[i].size * 0.86 && c[i + 1].x0 - c[i].x1 < body * 0.1
            if c[i].letter, c[i].italic, !c[i].word, index || !["a", "A", "I"].contains(c[i].s) { c[i].inside = true }
        }
        guard c.contains(where: \.inside) else { return [] }
        // "log" before a formula, one space away.
        for i in c.indices where c[i].inside && i > 0 && !c[i - 1].inside && c[i - 1].letter && c[i].x0 - c[i - 1].x1 < body * 0.3 {
            var j = i - 1
            while j > 0, c[j - 1].letter, !c[j - 1].inside, c[j].x0 - c[j - 1].x1 < body * 0.08 { j -= 1 }
            if Self.functions.contains(c[j..<i].map(\.s).joined()) { for k in j..<i { c[k].inside = true } }
        }
        for _ in 0..<2 {
            var open = 0  // brackets: what follows is still in the formula, such as the I of N(0, I)
            for i in c.indices {
                if !c[i].inside, i > 0, c[i - 1].inside {
                    // An index and an exponent stand above each other, the wider one counts.
                    let stacked = i > 1 && c[i - 2].inside && abs(c[i - 2].baseline - c[i - 1].baseline) < body && abs(c[i - 2].x0 - c[i - 1].x0) < body * 2
                    let gap = c[i].x0 - max(c[i - 1].x1, stacked ? c[i - 2].x1 : 0)
                    c[i].inside = belongs(c[i], to: c[i - 1], after: true, gap: gap) || (open > 0 && abs(c[i].baseline - c[i - 1].baseline) < body && gap > -body && gap < body * 0.24)
                }
                if !c[i].inside { open = 0 } else if c[i].s == "(" { open += 1 } else if c[i].s == ")" { open -= 1 }
            }
            for i in c.indices.dropLast().reversed() where !c[i].inside && c[i + 1].inside && belongs(c[i], to: c[i + 1], after: false, gap: c[i + 1].x0 - c[i].x1) { c[i].inside = true }
        }
        var runs: [Range<Int>] = []
        for i in c.indices where c[i].inside {
            if let last = runs.last, last.upperBound == i, touch(box(c[last]), box(c[i..<i + 1])) { runs[runs.count - 1] = last.lowerBound..<i + 1 } else { runs.append(i..<i + 1) }
        }
        // The parts of a fraction are apart, with plain digits between them.
        var whole: [Range<Int>] = []
        for run in runs {
            if let last = whole.last, c[last.upperBound..<run.lowerBound].allSatisfy({ !$0.letter && $0.s != "," && $0.s != "." }), touch(box(c[last]), box(c[run])),
               last.upperBound == run.lowerBound || touch(box(c[last]), box(c[last.upperBound..<run.lowerBound])) { whole[whole.count - 1] = last.lowerBound..<run.upperBound } else { whole.append(run) }
        }
        func alone(_ run: Range<Int>) -> Bool {
            let r = box(c[run]).insetBy(dx: -body * 3, dy: 0)
            return r.width > body * 9 && !c.indices.contains { !run.contains($0) && c[$0].letter && !c[$0].inside && c[$0].baseline > r.minY && c[$0].baseline < r.maxY && c[$0].x0 < r.maxX && c[$0].x1 > r.minX }
        }
        // Several lines of equations, with a brace in front.
        var lines: [Range<Int>] = []
        for run in whole {
            if let last = lines.last, c[last.upperBound..<run.lowerBound].allSatisfy(\.digit), alone(last) || alone(run), box(c[last]).insetBy(dx: -body * 0.65, dy: -body * 0.9).intersects(box(c[run])) { lines[lines.count - 1] = last.lowerBound..<run.upperBound } else { lines.append(run) }
        }
        var found: [(Range<Int>, Formula?)] = [], shown: [Formula] = []
        for run in lines.compactMap({ trimmed($0, c) }) {
            let part = c[run], end = c[run.upperBound - 1], rect = box(part)
            // The line it stands on is that of the text next to it, not that of an exponent.
            let main = part.filter { $0.size > body * 0.86 }.map(\.baseline).sorted()
            var f = Formula(page: page, rect: rect, baseline: main.isEmpty ? part.first!.baseline : main[main.count / 2], body: body, text: "")
            let range = part.first!.index..<end.index + (end.s as NSString).length
            f.text = unwrapped(text.substring(with: NSRange(location: range.lowerBound, length: range.count)))
            f.block = alone(run)
            f.rect = room(for: f)
            shown.append(f)
            found.append((range, f))
        }
        // The limits of a sum and parts of a fraction come before or after it.
        func covered(_ r: CGRect) -> Bool { shown.contains { $0.block && $0.rect.contains(CGPoint(x: r.midX, y: r.midY)) && $0.rect.width > r.width } }
        found = found.map { covered($0.1!.rect) ? ($0.0, nil) : $0 }
        for i in c.indices where !found.contains(where: { $0.0.contains(c[i].index) }) && shown.contains(where: { $0.rect.contains(CGPoint(x: (c[i].x0 + c[i].x1) / 2, y: (c[i].foot + c[i].head) / 2)) }) { found.append((c[i].index..<c[i].index + (c[i].s as NSString).length, nil)) }
        // PDFKit misses the spaces of a tightly set line.
        for i in c.indices.dropFirst() where !c[i].inside && !c[i - 1].inside && c[i].letter && c[i].index == c[i - 1].index + (c[i - 1].s as NSString).length && c[i].baseline == c[i - 1].baseline && c[i].x0 - c[i - 1].x1 > body * 0.17 {
            found.append((c[i].index..<c[i].index, nil))
        }
        return found.sorted { $0.0.lowerBound < $1.0.lowerBound }
    }

    /// Without the punctuation around it, and brackets that only open or only close.
    private func trimmed(_ run: Range<Int>, _ c: [Char]) -> Range<Int>? {
        var run = run
        while !run.isEmpty {
            let first = c[run.lowerBound].s, last = c[run.upperBound - 1].s
            func count(_ s: String) -> Int { c[run].filter { $0.s == s }.count }
            let pairs = ["(": ")", "[": "]", "{": "}"], closers = [")": "(", "]": "[", "}": "{"]
            if ",.:;".contains(last) || pairs[last] != nil || closers[last].map({ count(last) > count($0) }) == true { run = run.dropLast() }
            else if ",.:;".contains(first) || closers[first] != nil || pairs[first].map({ count(first) > count($0) }) == true { run = run.dropFirst() }
            else { break }
        }
        return run.contains { c[$0].letter || c[$0].digit || c[$0].inside } ? run : nil
    }

    private func box(_ c: ArraySlice<Char>) -> CGRect {
        c.reduce(.null) { $0.union(CGRect(x: $1.x0, y: $1.foot, width: $1.x1 - $1.x0, height: $1.head - $1.foot)) }
    }

    private func touch(_ a: CGRect, _ b: CGRect) -> Bool { a.insetBy(dx: -body * 0.65, dy: -body * 0.25).intersects(b) }

    /// Signs like a large sum reach far below the line they are set on: up to the text above and below may belong to the formula.
    private func room(for f: Formula) -> CGRect {
        let reach = f.block ? body * 2 : body * 0.25
        var low = f.rect.minY - reach, high = f.rect.maxY + reach
        for g in glyphs where g.width > 0 && g.x < f.rect.maxX && g.x + g.width > f.rect.minX {
            if g.head <= f.rect.minY + 1 { low = max(low, min(g.head, f.rect.minY)) } else if g.foot >= f.rect.maxY - 1 { high = min(high, max(g.foot, f.rect.maxY)) }
        }
        return CGRect(x: f.rect.minX - 0.5, y: low, width: f.rect.width + 1, height: high - low)
    }
}
