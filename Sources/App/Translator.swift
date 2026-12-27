import Core
import SwiftUI

/// One translation and the card that shows it. Separate from AppModel, so that nothing else is redrawn for it.
@MainActor
final class Translator: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var result: Translated?
    @Published private(set) var problem: String?
    /// What the card points at, measured from the top left of the PDF. nil: no card.
    @Published var anchor: CGRect?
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

    func start(_ text: String, at rect: CGRect) {
        task?.cancel()
        (self.text, result, problem, anchor) = (text, nil, nil, rect)
        task = Task {
            do {
                let service = try Self.service(), id = "\(service) \(text)"
                let found: Translated
                if let old = Self.known[id] { found = old } else { found = try await translate(text, with: service) }
                guard !Task.isCancelled else { return }
                if Self.known.count > 300 { Self.known = [:] }
                Self.known[id] = found
                result = found
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    func close() {
        guard anchor != nil else { return }
        task?.cancel()
        anchor = nil
    }
}

struct TranslationText: View {
    @ObservedObject var translator: Translator

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let result = translator.result {
                AsHighAsNeeded(limit: 300) {
                    ScrollView { Text(result.text).lineSpacing(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.scrollBounceBehavior(.basedOnSize)
                }
                HStack {
                    Text(result.source).font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    Button("复制译文", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.text, forType: .string)
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).help("复制译文")
                }
            } else if let problem = translator.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                Button("重试") { if let at = translator.anchor { translator.start(translator.text, at: at) } }.controlSize(.small)
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在翻译…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(14)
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
struct TranslationCard: View {
    @ObservedObject var translator: Translator

    var body: some View {
        GeometryReader { space in
            if let at = translator.anchor {
                let width = min(400, space.size.width - 24), below = space.size.height - at.maxY > min(260, at.minY)
                TranslationText(translator: translator)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary) }
                    .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
                    .frame(width: width)
                    .frame(width: width, height: space.size.height, alignment: below ? .top : .bottom)
                    .offset(x: min(max(12, at.midX - width / 2), space.size.width - width - 12), y: below ? at.maxY + 8 : at.minY - 8 - space.size.height)
            }
        }.clipped()
    }
}
