import Core
import PDFKit
import SwiftUI

/// The single open PDF. Showing another one, or none, frees the previous document.
@MainActor
final class PDFSession: ObservableObject {
    private(set) var view = makeView()
    private var restoring = false
    let library: Library
    @Published private(set) var file: PDFFile?
    @Published var query = ""
    var onError: (Error) -> Void = { _ in }
    private var dirty = false
    private var pendingSave: Task<Void, Never>?
    private var matches: [PDFSelection] = [], matchedQuery = "", matchIndex = 0

    init(_ library: Library) {
        self.library = library
    }

    private static func makeView() -> ReaderView {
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
        guard save() else { return false }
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

    /// The selection as SwiftUI places it in the view (from the top), or the middle of the view.
    var selectionRect: CGRect {
        let middle = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        guard let selected = view.currentSelection, let page = selected.pages.first else { return middle }
        let r = view.convert(selected.bounds(for: page), from: page).intersection(view.bounds)
        if r.isEmpty { return middle }
        return view.isFlipped ? r : CGRect(x: r.minX, y: view.bounds.height - r.maxY, width: r.width, height: r.height)
    }

    func highlight() {
        eachSelectedLine { page, bounds in
            let a = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
            a.color = .systemYellow
            page.addAnnotation(a)
        }
        view.clearSelection()
    }

    func removeHighlight() {
        eachSelectedLine { page, bounds in
            for a in page.annotations where a.type == "Highlight" && a.bounds.intersects(bounds) { page.removeAnnotation(a) }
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
    func save() -> Bool {
        pendingSave?.cancel()
        guard dirty, let file, let doc = view.document else { return true }
        do { try writePDF(doc, to: library.url(file)); dirty = false; return true } catch { onError(error); return false }
    }

    func findNext() {
        guard let doc = view.document, !query.isEmpty else { return }
        if matchedQuery != query { matches = doc.findString(query, withOptions: .caseInsensitive); matchedQuery = query; matchIndex = -1 }
        guard !matches.isEmpty else { NSSound.beep(); return }
        matchIndex = (matchIndex + 1) % matches.count
        view.setCurrentSelection(matches[matchIndex], animate: true)
        view.go(to: matches[matchIndex])
    }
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

struct PDFPane: NSViewRepresentable {
    let session: PDFSession
    func makeNSView(context: Context) -> PDFView { session.view }
    func updateNSView(_ view: PDFView, context: Context) {}
}
