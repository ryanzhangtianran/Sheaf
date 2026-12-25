import Core
import PDFKit
import SwiftUI

/// The single open PDF. Showing another one, or none, frees the previous document.
@MainActor
final class PDFSession: ObservableObject {
    let view = PDFView()
    let library: Library
    @Published private(set) var file: PDFFile?
    @Published var query = ""
    var onError: (Error) -> Void = { _ in }
    private var dirty = false
    private var pendingSave: Task<Void, Never>?
    private var matches: [PDFSelection] = [], matchedQuery = "", matchIndex = 0

    init(_ library: Library) {
        self.library = library
        view.autoScales = true
        view.displaysPageBreaks = true
    }

    func hasUnsavedEdits(_ path: String) -> Bool { dirty && path == file.map { "files/\($0.id).pdf" } }

    func show(_ new: PDFFile?) {
        guard new?.id != file?.id else { return }
        rememberPage()
        guard save() else { return }  // keep the document open rather than drop unsaved highlights
        load(new)
    }

    func fileWasReplaced(_ path: String) {
        guard let file, path == "files/\(file.id).pdf" else { return }
        rememberPage()
        load(FileManager.default.fileExists(atPath: library.url(file).path) ? file : nil)
    }

    private func load(_ new: PDFFile?) {
        matches = []; matchedQuery = ""
        view.document = new.flatMap { PDFDocument(url: library.url($0)) }
        file = view.document == nil ? nil : new
        if let new, view.document == nil { onError(Failure("打不开 PDF：\(new.name)")) }
        if let new, let page = view.document?.page(at: UserDefaults.standard.integer(forKey: "page.\(new.id)")) { view.go(to: page) }
    }

    func rememberPage() {
        if let file, let page = view.currentPage, let n = view.document?.index(for: page) { UserDefaults.standard.set(n, forKey: "page.\(file.id)") }
    }

    /// The selected text, or the whole current page.
    var textToTranslate: String {
        let selected = view.currentSelection?.string ?? ""
        return unwrapped(selected.isEmpty ? view.currentPage?.string ?? "" : selected)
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

struct PDFPane: NSViewRepresentable {
    let session: PDFSession
    func makeNSView(context: Context) -> PDFView { session.view }
    func updateNSView(_ view: PDFView, context: Context) {}
}
