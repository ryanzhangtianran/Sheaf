import SwiftUI

public final class Draft: ObservableObject {
    @Published public var text = ""
    public init() {}
}

/// There is no small period to go with the small digits of "π₀.₅": this makes one.
public func typeset(_ s: String) -> Text {
    let parts = s.replacingOccurrences(of: "(?<=[₀-₉])\\.(?=[₀-₉])", with: "\0", options: .regularExpression).components(separatedBy: "\0")
    return parts.dropFirst().reduce(Text(verbatim: parts[0])) { $0 + Text(verbatim: ".").textScale(.secondary).baselineOffset(-1) + Text(verbatim: $1) }
}

/// Saves on every keystroke but keeps showing what was typed, so "a; " is not tidied away mid-word.
public struct EditField: View {
    let label: String, prompt: String, long: Bool, value: String, shown: String
    let commit: (String) -> Void
    @StateObject private var draft = Draft()
    @FocusState private var focused: Bool

    public init(label: String, prompt: String = "", long: Bool = false, value: String, shown: String? = nil, commit: @escaping (String) -> Void) {
        (self.label, self.prompt, self.long, self.value, self.shown, self.commit) = (label, prompt, long, value, shown ?? value, commit)
    }

    /// Call when a sync has replaced the entry being edited: the next keystroke would save the old text over the new one.
    @MainActor
    public static func endEditing() { for window in NSApp.windows { window.makeFirstResponder(nil) } }

    public var body: some View {
        Group {
            if long {
                // The hidden copy of the text gives the editor its height, so the page scrolls and not the editor.
                Text(draft.text.isEmpty ? prompt : draft.text + " ").foregroundStyle(.tertiary).opacity(draft.text.isEmpty ? 1 : 0)
                    .lineSpacing(5)  // the editor sets its lines a little further apart
                    .frame(maxWidth: .infinity, alignment: .topLeading).accessibilityHidden(true)
                    .overlay {
                        TextEditor(text: $draft.text).scrollContentBackground(.hidden).scrollDisabled(true)
                            .lineSpacing(4).padding(.horizontal, -5).padding(.bottom, -20).accessibilityLabel(label)
                    }
                    .font(.body)
            } else {
                let covered = !focused && shown != value  // `shown` lies over the real text until it is edited
                TextField(label, text: $draft.text, prompt: Text(prompt), axis: .vertical).textFieldStyle(.plain)
                    .overlay { if covered { typeset(shown).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color(nsColor: .textBackgroundColor)).allowsHitTesting(false).accessibilityHidden(true) } }
            }
        }
        .focused($focused)
        .onAppear { draft.text = value }
        .onChange(of: value) { if !focused { draft.text = value } }
        .onChange(of: focused) { if !focused { draft.text = value } }
        .onChange(of: draft.text) { if focused { commit(draft.text) } }
    }
}
