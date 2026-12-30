import Core
import SwiftUI

/// The card at the selected text: highlighting, and a translation. Separate from AppModel, so that nothing else is redrawn for it.
@MainActor
final class Translator: ObservableObject {
    /// nil when nothing is to be translated.
    @Published private(set) var passage: Passage?
    @Published private(set) var result: Result?
    @Published private(set) var problem: String?
    /// What the card points at, measured from the top left of the PDF. nil: no card.
    @Published var anchor: CGRect?
    /// False for the translation of a whole page: nothing to highlight. Set before `start`.
    var selected = false
    private var task: Task<Void, Never>?
    private static var known: [String: Translated] = [:]  // this session's, so selecting something again costs nothing
    private static var key: String?

    static func forgetKey() { key = nil }

    static func service() throws -> TranslationService {
        let d = UserDefaults.standard
        let with = d.string(forKey: "translateWith") ?? ""
        guard with == "chat" else { return .free(FreeTranslation(rawValue: with) ?? .volcano) }
        if key == nil { key = try Keychain.read(.translation) }
        return .chat(address: d.string(forKey: "chatAddress") ?? "", model: d.string(forKey: "chatModel") ?? "", key: key ?? "")
    }

    struct Result {
        /// With the formulas as pictures, and as PDFKit reads them.
        let shown: Text, plain: String
        let source: String
    }

    func start(_ passage: Passage?, at rect: CGRect) {
        task?.cancel()
        let passage = passage?.hasWords == true ? passage : nil
        (self.passage, result, problem, anchor) = (passage, nil, nil, rect)
        guard let passage else { return }
        task = Task {
            do {
                let service = try Self.service()
                var found = try await Self.translated(passage.marked, with: service), parts = passage.parts(of: found.text)
                if parts == nil {  // the service has dropped a formula
                    found = try await Self.translated(passage.plain, with: service)
                    parts = [.text(found.text)]
                }
                guard !Task.isCancelled, let parts else { return }
                result = Self.compose(parts, passage, source: found.source)
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private static func translated(_ text: String, with service: TranslationService) async throws -> Translated {
        let id = "\(service) \(text)"
        if let old = known[id] { return old }
        let found = try await translate(text, with: service)
        if known.count > 300 { known = [:] }
        known[id] = found
        return found
    }

    private static func compose(_ parts: [Passage.Part], _ passage: Passage, source: String) -> Result {
        let pictures = passage.formulas.isEmpty ? [] : passage.pictures(limit: 360)
        var shown = Text(verbatim: ""), plain = "", afterBlock = false
        for part in parts {
            switch part {
            case var .text(s):
                if afterBlock {  // the full stop and the number of an equation stay on its line
                    let end = s.range(of: "^\\s*[,.，。;；]?\\s*([(（]\\d+[)）])?\\s*[,.，。;；]?\\s*", options: .regularExpression)?.upperBound ?? s.startIndex
                    let rest = s[end...]
                    s = "  " + s[..<end].filter { !$0.isWhitespace } + (rest.isEmpty ? "" : "\n" + rest)
                }
                shown = shown + Text(verbatim: s)
                plain += s
                afterBlock = false
            case let .formula(i):
                let f = passage.formulas[i]
                if f.block, !plain.isEmpty, !plain.hasSuffix("\n") { shown = shown + Text(verbatim: "\n"); plain += "\n" }
                shown = shown + (pictures[i].map { Text(Image(nsImage: $0.image)).baselineOffset(-$0.drop) } ?? Text(verbatim: f.text))
                plain += f.text
                afterBlock = f.block
            }
        }
        return Result(shown: shown, plain: plain, source: source)
    }

    /// Lets go of the pictures too.
    func close() {
        guard anchor != nil else { return }
        task?.cancel()
        (anchor, result, passage) = (nil, nil, nil)
    }
}

struct SelectionContent: View {
    @ObservedObject var translator: Translator
    let pdf: PDFSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let result = translator.result {
                AsHighAsNeeded(limit: 300) {
                    ScrollView { result.shown.font(.custom("SheafMaple-Regular", size: 12)).lineSpacing(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.scrollBounceBehavior(.basedOnSize)
                }
            } else if let problem = translator.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if translator.passage != nil {
                    if let result = translator.result { Text(result.source).font(.caption).foregroundStyle(.tertiary) }
                    else if translator.problem != nil { Button("重试") { if let at = translator.anchor { translator.start(translator.passage, at: at) } }.buttonStyle(.bordered).controlSize(.small) }
                    else { ProgressView().controlSize(.small); Text("正在翻译…").foregroundStyle(.secondary) }
                    Spacer()
                }
                if let result = translator.result {
                    Button("复制译文", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.plain, forType: .string)
                    }.help("复制译文")
                }
                if translator.selected { Button("高亮", systemImage: "highlighter") { pdf.highlight() }.help("高亮所选文字（⇧⌘H）") }
            }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }
}

/// `frame(maxHeight:)` would always take the whole height.
struct AsHighAsNeeded: SwiftUI.Layout {
    let limit: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: min(size.height, limit))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The card next to the selected text: below it, or above where there is more room.
struct SelectionCard: View {
    @ObservedObject var translator: Translator
    let pdf: PDFSession

    var body: some View {
        GeometryReader { space in
            if let at = translator.anchor {
                let width = min(400, space.size.width - 24), below = space.size.height - at.maxY > min(260, at.minY)
                let inside = max(space.size.height - at.maxY, at.minY) < 70 && at.maxY > 0 && at.minY < space.size.height  // the selection fills the view
                SelectionContent(translator: translator, pdf: pdf)
                    .padding(translator.passage == nil ? 8 : 16)
                    .frame(width: translator.passage == nil ? nil : width)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary) }
                    .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
                    .frame(width: width, height: space.size.height, alignment: below ? .top : .bottom)
                    .offset(x: min(max(12, at.midX - width / 2), space.size.width - width - 12), y: inside ? (below ? 12 : -12) : below ? at.maxY + 8 : at.minY - 8 - space.size.height)
            }
        }.clipped()
    }
}
