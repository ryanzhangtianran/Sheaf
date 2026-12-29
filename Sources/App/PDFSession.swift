import Core
import PDFKit
import SwiftUI

/// The single open PDF. Showing another one, or none, frees the previous document.
@MainActor
final class PDFSession: ObservableObject {
    private(set) var view = makeView()
    private var restoring = false
    private let links = LinkStyle()
    let library: Library
    @Published private(set) var file: PDFFile?
    @Published var query = ""
    var onError: (Error) -> Void = { _ in }
    private var dirty = false
    private var pendingSave: Task<Void, Never>?
    private var matches: [PDFSelection] = [], matchedQuery = "", matchIndex = 0

    /// Called when text has been selected by hand, and with nil when it no longer is.
    var onSelection: (String?) -> Void = { _ in }
    var onScroll: () -> Void = {}
    private var selecting: Task<Void, Never>?, watching: [NSObjectProtocol] = [], finding = false

    init(_ library: Library) {
        self.library = library
        watching = [
            NotificationCenter.default.addObserver(forName: .PDFViewSelectionChanged, object: nil, queue: .main) { [weak self] note in
                let from = note.object as? PDFView
                MainActor.assumeIsolated { if let self, from === self.view { self.selectionChanged() } }
            },
            NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: nil, queue: .main) { [weak self] note in
                let from = note.object as? NSClipView
                MainActor.assumeIsolated { if let self, let from, from === self.view.documentView?.enclosingScrollView?.contentView { self.onScroll() } }
            },
        ]
    }

    private func selectionChanged() {
        selecting?.cancel()
        guard !finding, !restoring, let now = view.currentSelection?.string, now.contains(where: { !$0.isWhitespace }) else { return onSelection(nil) }
        selecting = Task { [weak self] in
            // It changes with every move of the mouse: wait until the button is up and nothing follows.
            repeat { try? await Task.sleep(for: .milliseconds(300)) } while !Task.isCancelled && NSEvent.pressedMouseButtons & 1 != 0
            guard !Task.isCancelled, let self, let text = self.view.currentSelection?.string else { return }
            self.onSelection(unwrapped(text))
        }
    }

    static func makeView() -> ReaderView {
        let view = ReaderView()
        view.autoScales = true
        view.displaysPageBreaks = true
        return view
    }

    /// PDFKit looks for text inside the pictures of every page. That takes hundreds of MB and keeps closed documents
    /// alive, so it only runs for scans, which have no other text. The switch is not public; without it nothing changes.
    private func readPictures(of doc: PDFDocument) {
        guard view.responds(to: Selector(("setDocumentAnalysisEnabled:"))) else { return }
        let isScan = [0, doc.pageCount / 2].contains { (doc.page(at: $0)?.string ?? "").isEmpty }
        view.setValue(isScan, forKey: "documentAnalysisEnabled")
    }

    func hasUnsavedEdits(_ path: String) -> Bool { dirty && path == file.map { "files/\($0.id).pdf" } }

    /// False when the open document could not be saved: it stays open rather than lose its highlights.
    @discardableResult
    func show(_ new: PDFFile?) -> Bool {
        guard new?.id != file?.id else { return true }
        rememberPage()
        guard saveOrGiveUp() else { return false }
        load(new)
        return true
    }

    func fileWasReplaced(_ path: String) {
        guard let file, path == "files/\(file.id).pdf" else { return }
        rememberPage()
        load(FileManager.default.fileExists(atPath: library.url(file).path) ? file : nil)
    }

    private func load(_ new: PDFFile?) {
        matches = []; matchedQuery = ""
        let doc = new.flatMap { PDFDocument(url: library.url($0)) }
        doc?.delegate = links
        if let doc { readPictures(of: doc) }
        view.document = doc
        if doc == nil { view = Self.makeView() }  // an empty view still holds the last pages it drew
        file = view.document == nil ? nil : new
        if let new, view.document == nil { onError(Failure("打不开 PDF：\(new.name)")) }
        restoring = file != nil
        guard restoring, let new else { return }
        view.whenLaidOut { [weak self, view] in
            guard let self, self.file?.id == new.id, self.view === view else { return }
            self.returnToPage(new)
            self.restoring = false
        }
    }

    /// Page, the point at the top left of the window, and the zoom (0: fit the width).
    func rememberPage() {
        guard !restoring, let file, let at = view.currentDestination, let page = at.page, let n = view.document?.index(for: page) else { return }
        UserDefaults.standard.set([Double(n), at.point.x, at.point.y, view.autoScales ? 0 : view.scaleFactor], forKey: "page.\(file.id)")
    }

    private func returnToPage(_ file: PDFFile) {
        let saved = UserDefaults.standard.object(forKey: "page.\(file.id)")
        let at = saved as? [Double] ?? []
        if at.count == 4, at[3] > 0 { view.scaleFactor = at[3] } else { view.autoScales = true }
        view.layoutDocumentView()
        guard let page = view.document?.page(at: at.first.map { Int($0) } ?? saved as? Int ?? 0) else { return }
        if at.count == 4 { view.go(to: PDFDestination(page: page, at: CGPoint(x: at[1], y: at[2]))) } else { view.go(to: page) }
    }

    /// The selected text, or the whole current page.
    var textToTranslate: String {
        let selected = view.currentSelection?.string ?? ""
        return unwrapped(selected.isEmpty ? view.currentPage?.string ?? "" : selected)
    }

    /// The selection as SwiftUI places it in the view, from the top. It may have been scrolled out of sight.
    var selectionRect: CGRect? {
        guard let selected = view.currentSelection, let first = selected.pages.first, let last = selected.pages.last else { return nil }
        let r = view.convert(selected.bounds(for: first), from: first).union(view.convert(selected.bounds(for: last), from: last))
        return view.isFlipped ? r : CGRect(x: r.minX, y: view.bounds.height - r.maxY, width: r.width, height: r.height)
    }

    var selectionIsHighlighted: Bool {
        (view.currentSelection?.selectionsByLine() ?? []).contains { line in
            line.pages.contains { page in page.annotations.contains { $0.type == "Highlight" && covers($0.bounds, line.bounds(for: page)) } }
        }
    }

    func highlight() {
        let chosen = UserDefaults.standard.string(forKey: "highlightColor"), color = highlightColors.first { $0.id == chosen }?.color ?? .systemYellow
        eachSelectedLine { page, bounds in
            let a = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
            a.color = color
            page.addAnnotation(a)
        }
        view.clearSelection()
    }

    func removeHighlight() {
        eachSelectedLine { page, bounds in
            for a in page.annotations where a.type == "Highlight" && covers(a.bounds, bounds) { page.removeAnnotation(a) }
        }
        view.clearSelection()
    }

    private func eachSelectedLine(_ body: (PDFPage, CGRect) -> Void) {
        guard let lines = view.currentSelection?.selectionsByLine(), !lines.isEmpty else { return }
        for line in lines { for page in line.pages { body(page, line.bounds(for: page)); view.annotationsChanged(on: page) } }
        dirty = true
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.save() }
        }
    }

    @discardableResult
    func save(quietly: Bool = false) -> Bool {
        pendingSave?.cancel()
        guard dirty, let file, let doc = view.document else { return true }
        do { try writePDF(doc, to: library.url(file)); dirty = false; return true } catch { if !quietly { onError(error) }; return false }
    }

    /// Before the document goes away. Without a way out, a full disk would keep the app from quitting.
    func saveOrGiveUp() -> Bool {
        while !save(quietly: true) {
            let alert = NSAlert()
            alert.messageText = "这个 PDF 的高亮没能保存"
            alert.informativeText = "可能是磁盘已满，或者文件夹不能写入。放弃的话，上次保存之后加上或移除的高亮会丢失。"
            for title in ["再试一次", "取消", "放弃这些高亮"] { alert.addButton(withTitle: title) }
            alert.buttons[2].hasDestructiveAction = true
            switch alert.runModal() {
            case .alertFirstButtonReturn: continue
            case .alertThirdButtonReturn: dirty = false
            default: return false
            }
        }
        return true
    }

    func findNext() {
        guard let doc = view.document, !query.isEmpty else { return }
        if matchedQuery != query { matches = doc.findString(query, withOptions: .caseInsensitive); matchedQuery = query; matchIndex = -1 }
        guard !matches.isEmpty else { NSSound.beep(); return }
        matchIndex = (matchIndex + 1) % matches.count
        finding = true
        view.setCurrentSelection(matches[matchIndex], animate: true)
        finding = false
        view.go(to: matches[matchIndex])
    }
}

/// Gives links a look of their own, on screen only: without the coloured box of some papers, and with a light tint
/// while pressed, where the system covers the words.
final class LinkStyle: NSObject, PDFDocumentDelegate {
    final class Link: PDFAnnotation {
        override func draw(with box: PDFDisplayBox, in context: CGContext) {
            guard isHighlighted else { return }
            context.saveGState()
            defer { context.restoreGState() }
            if let page { context.concatenate(page.transform(for: box)) }
            context.setFillColor(NSColor.systemBlue.withAlphaComponent(0.22).cgColor)
            context.addPath(CGPath(roundedRect: bounds.insetBy(dx: -1, dy: -0.5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            context.fillPath()
        }
    }
    func `class`(forAnnotationType type: String) -> AnyClass { type.hasSuffix("Link") ? Link.self : PDFAnnotation.self }
}

/// A page position only holds once the view has its size.
final class ReaderView: PDFView {
    private var waiting: (() -> Void)?

    func whenLaidOut(_ body: @escaping () -> Void) {
        if window != nil, bounds.width > 0 { body() } else { waiting = body }
    }

    override func layout() {
        super.layout()
        guard let body = waiting, window != nil, bounds.width > 0 else { return }
        waiting = nil
        DispatchQueue.main.async { body(); self.window?.makeFirstResponder(self) }  // so the arrow keys scroll the page
    }
}

/// A PDF that is only looked at: no highlights, no remembered page.
struct PDFPreview: NSViewRepresentable {
    let file: URL
    func makeCoordinator() -> LinkStyle { LinkStyle() }
    func makeNSView(context: Context) -> PDFView {
        let view = PDFSession.makeView(), doc = PDFDocument(url: file)
        if view.responds(to: Selector(("setDocumentAnalysisEnabled:"))) { view.setValue(false, forKey: "documentAnalysisEnabled") }  // see readPictures
        doc?.delegate = context.coordinator
        view.document = doc
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {}
}

struct PDFPane: NSViewRepresentable {
    let session: PDFSession
    func makeNSView(context: Context) -> PDFView { session.view }
    func updateNSView(_ view: PDFView, context: Context) {}
}
