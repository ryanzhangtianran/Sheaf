import Core
import SwiftUI

/// One open PDF. The library itself is the first tab and is not in this list.
struct ReaderTab: Codable, Identifiable, Equatable {
    let item: String, file: String
    var id: String { file }
}

/// The tab bar as it stays after a close with the mouse, until the mouse leaves it: further clicks on the same spot close further tabs.
struct HeldTabs {
    var row: TabRow, count = 0
    /// Whether the bar lies as in the library.
    let inLibrary: Bool
    /// How much of the row is scrolled out of sight to the left. It stays there, or the tabs would move to the right.
    var scrolled: CGFloat = 0
    /// The tab that has moved under the mouse, which only notices once it is moved.
    var under: String?
}

extension AppModel {
    /// Opens the PDF in a tab, or goes to the tab that already shows it.
    func open(_ item: Item, _ file: PDFFile? = nil) {
        guard let file = file ?? library.present(item).first else {
            if let url = webURL(item) { NSWorkspace.shared.open(url) }
            return
        }
        if !tabs.contains(where: { $0.id == file.id }) {
            let here = tabs.firstIndex { $0.id == active }
            tabs.insert(ReaderTab(item: item.id, file: file.id), at: here.map { $0 + 1 } ?? tabs.count)
        }
        select(file.id)
        if inPDFs, active == file.id, foundPDFs.contains(file.id) { pdf.find(filter) }
    }

    /// nil is the library. Only the PDF in front is kept in memory.
    func select(_ id: String?) {
        guard id != active else { return }
        let tab = tabs.first { $0.id == id }
        guard pdf.show(tab.flatMap(file)) else { return }
        translator.close()
        previous = active
        active = tab?.id
    }

    func close(_ id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        if active == id {
            let next = tabs.contains { $0.id == previous && $0.id != id } ? previous : previous == nil ? nil : (tabs.dropFirst(i + 1).first ?? tabs.prefix(i).last)?.id
            select(next)
            guard active != id else { return }  // its highlights could not be saved
        }
        closed.append((tabs.remove(at: i), i))
        if previous == id { previous = nil }
    }

    /// Not once tabs have come or gone in another way.
    var heldTabs: HeldTabs? { held?.count == tabs.count ? held : nil }

    func closeWithMouse(_ id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        let count = tabs.count
        var now = heldTabs ?? HeldTabs(row: TabRow(count: count, room: tabRoom), inLibrary: active == nil)
        close(id)
        guard tabs.count < count else { return }
        now.row.close(i, of: count)
        (now.count, now.scrolled, now.under) = (tabs.count, tabsScrolled, (tabs.dropFirst(i).first ?? tabs.last)?.id)
        (held, hoveredTab) = (tabs.isEmpty ? nil : now, now.under)
    }

    func closeOthers(_ id: String) {
        select(id)
        for tab in tabs where tab.id != id { close(tab.id) }
    }

    func reopenClosed() {
        while let (tab, i) = closed.popLast() {
            guard file(tab) != nil, !tabs.contains(tab) else { continue }
            tabs.insert(tab, at: min(i, tabs.count))
            return select(tab.id)
        }
    }

    func move(_ id: String, to index: Int) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs.indices.contains(index), i != index else { return }
        tabs.insert(tabs.remove(at: i), at: index)
    }

    func cycle(_ step: Int) {
        let all = [nil] + tabs.map { Optional($0.id) }
        let i = all.firstIndex(of: active) ?? 0
        select(all[(i + step + all.count) % all.count])
    }

    /// 1 is the library, 9 is always the last tab.
    func selectNumber(_ n: Int) {
        if n == 9 { select(tabs.last?.id) } else if n == 1 { select(nil) } else if tabs.indices.contains(n - 2) { select(tabs[n - 2].id) }
    }

    func showInLibrary(_ tab: ReaderTab) {
        select(nil)
        guard active == nil else { return }
        filter = ""
        place = .all
        selection = [tab.item]
    }

    func file(_ tab: ReaderTab) -> PDFFile? { library.items[tab.item]?.files.first { $0.id == tab.file } }

    func title(_ tab: ReaderTab) -> String {
        guard let item = library.items[tab.item] else { return "" }
        return (item.files.count > 1 ? file(tab)?.name : nil) ?? item.shownTitle
    }

    /// Entries can disappear by deleting them here or in a sync.
    func dropStaleTabs() {
        guard tabs.contains(where: { file($0) == nil }) else { return }
        if let tab = tabs.first(where: { $0.id == active }), file(tab) == nil { select(nil) }
        tabs.removeAll { file($0) == nil && $0.id != active }
    }
}

// MARK: views

/// Shares the row of the window's close button: the library, the open PDFs, and what is running.
struct TabBar: View {
    @EnvironmentObject var m: AppModel
    @ObservedObject var sheet: SheetEdge

    var body: some View {
        let inLibrary = m.heldTabs?.inLibrary ?? (m.active == nil)
        HStack(spacing: 8) {
            if m.tabs.isEmpty { Spacer() } else { NoWindowDrag { TabStrip().environmentObject(m) } }
            if let text = m.finding { running(text, stop: m.stopSearch) }
            if !m.downloading.isEmpty { running("正在下载 \(m.downloading.count) 个 PDF") }
            if let text = m.status ?? m.note { running(text, stop: m.stop) }
            Button { m.syncNow() } label: {
                if m.status == nil { Image(systemName: "arrow.triangle.2.circlepath") } else { ProgressView().controlSize(.small).scaleEffect(0.7) }
            }.buttonStyle(.plain).imageScale(.small).frame(width: TabBar.button, height: TabBar.button).glass(Circle()).disabled(m.status != nil).help("WebDAV 同步（⌘S）").accessibilityLabel("同步")
        }
        .frame(height: TabBar.height).frame(height: TabBar.row)
        // In line with the sheet of the library, in front of a PDF next to the window's buttons.
        .padding(.leading, inLibrary ? max(94, sheet.x) : 94).padding(.trailing, 10)
        .animation(.easeOut(duration: 0.2), value: inLibrary)
        .background(SidebarShade())  // or the sidebar's edge shows through the glass
    }

    @ViewBuilder private func running(_ text: String, stop: (() -> Void)? = nil) -> some View {
        Text(text).font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
        if let stop { Button("停止", systemImage: "xmark.circle.fill", action: stop).labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary).help("停止，已查到的会保留") }
    }

    static let height: CGFloat = 36, button: CGFloat = 28
    static let row: CGFloat = 52  // centres the close button; the safe area below it is taller on macOS 27
}

extension View {
    @ViewBuilder func glass(_ shape: some Shape) -> some View {
        if #available(macOS 26, *) { glassEffect(.regular.interactive(), in: shape) } else { background(.regularMaterial, in: shape).overlay { shape.stroke(.quaternary) } }
    }
}

/// The sidebar's own colour, so that it and the tab row read as one surface.
struct SidebarShade: NSViewRepresentable {
    /// The split view draws its line above both columns, where it would cut through the space around the floating sheet.
    final class Shade: NSVisualEffectView {
        override func layout() {
            super.layout()
            var parent = superview
            while let v = parent, !(v is NSSplitView) { parent = v.superview }
            parent?.subviews.filter { $0.frame.width <= 1 }.forEach { $0.alphaValue = 0 }  // isHidden is reset when the sidebar is resized
        }
    }
    func makeNSView(context: Context) -> NSVisualEffectView { let v = Shade(); v.material = .sidebar; return v }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// An empty toolbar: the system then gives the window its tall top row and places the close button for it.
struct ToolbarRow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            guard let window, window.toolbar == nil else { return }
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unified
            window.titlebarSeparatorStyle = .none
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) {}
}

final class TabDrag: ObservableObject {
    @Published var id: String?
    @Published var offset: CGFloat = 0
    var start = 0
}

struct TabStrip: View {
    @EnvironmentObject var m: AppModel
    @StateObject private var drag = TabDrag()
    private let library: CGFloat = 40, gap = TabRow.gap, inset: CGFloat = 4

    var body: some View {
        GeometryReader { g in
            let room = g.size.width - library - gap - 2 * inset, row = m.heldTabs?.row ?? TabRow(count: m.tabs.count, room: room), width = row.width
            let total = row.total(m.tabs.count), scrolled = m.heldTabs?.scrolled ?? 0
            HStack(spacing: gap) {
                TabLabel(title: "文献库", icon: "books.vertical", iconOnly: true, on: m.active == nil, select: { m.select(nil) }).frame(width: library).help("回到文献库（⌘1）")
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) {
                        HStack(spacing: gap) {
                            ForEach(Array(m.tabs.enumerated()), id: \.element.id) { i, tab in
                                TabLabel(title: m.title(tab), icon: "doc.text", on: m.active == tab.id, under: m.heldTabs?.under == tab.id, select: { m.select(tab.id) }, close: { m.closeWithMouse(tab.id) })
                                    .frame(width: width).help(m.title(tab)).id(tab.id)
                                    .onHover {
                                        m.hoveredTab = $0 ? tab.id : m.hoveredTab == tab.id ? nil : m.hoveredTab
                                        if $0, m.held?.under != nil { m.held?.under = nil }
                                    }
                                    .contextMenu { menu(tab, i) }
                                    .offset(x: drag.id == tab.id ? drag.offset : 0).zIndex(drag.id == tab.id ? 1 : 0)
                                    .simultaneousGesture(reorder(tab, i, width + gap))
                            }
                        }.frame(minWidth: scrolled > 0 ? scrolled + room : total, alignment: .leading)  // a shorter row would scroll back at once
                        .background(GeometryReader { row in Color.clear.onChange(of: row.frame(in: .named("tabs")).minX, initial: true) { m.tabsScrolled = max(0, -$1) } })
                    }
                    .scrollIndicators(.never).coordinateSpace(name: "tabs")
                    .onChange(of: m.heldTabs == nil ? m.active : nil) { if let id = $1 { scroll.scrollTo(id) } }
                }
                .frame(width: max(0, min(room, total - scrolled))).clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(inset).glass(RoundedRectangle(cornerRadius: 14))  // round like the sheet below, and the tabs inside by as much less as they are inset
            .onHover { over in
                NSApp.windows.first { $0.identifier?.rawValue == "main" }?.isMovable = !over  // a drag here sorts tabs
                if !over, m.held != nil { withAnimation(.easeOut(duration: 0.2)) { m.held = nil } }
            }
            .onChange(of: room, initial: true) { m.tabRoom = room }
            .onDisappear { NSApp.windows.first { $0.identifier?.rawValue == "main" }?.isMovable = true }
        }
    }

    @ViewBuilder private func menu(_ tab: ReaderTab, _ i: Int) -> some View {
        Button("在文献库中显示") { m.showInLibrary(tab) }
        Divider()
        Button("移到最前") { m.move(tab.id, to: 0) }.disabled(i == 0)
        Button("移到最后") { m.move(tab.id, to: m.tabs.count - 1) }.disabled(i == m.tabs.count - 1)
        Divider()
        Button("关闭") { m.close(tab.id) }
        Button("关闭其他标签页") { m.closeOthers(tab.id) }.disabled(m.tabs.count == 1)
        Button("重新打开关闭的标签页") { m.reopenClosed() }.disabled(m.closed.isEmpty)
    }

    private func reorder(_ tab: ReaderTab, _ i: Int, _ step: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { g in
                if drag.id != tab.id { drag.id = tab.id; drag.start = i }
                let target = min(m.tabs.count - 1, max(0, drag.start + Int((g.translation.width / step).rounded())))
                m.move(tab.id, to: target)
                drag.offset = g.translation.width - CGFloat(target - drag.start) * step
            }
            .onEnded { _ in drag.id = nil; drag.offset = 0 }
    }
}

final class Hover: ObservableObject { @Published var on = false }

struct TabLabel: View {
    let title: String, icon: String
    var iconOnly = false
    let on: Bool
    var under = false
    let select: () -> Void
    var close: (() -> Void)?
    @StateObject private var hover = Hover()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let hovered = hover.on || under
        HStack(spacing: 5) {
            Image(systemName: icon).imageScale(iconOnly ? .medium : .small).foregroundStyle(iconOnly && on ? .primary : .secondary)
            if !iconOnly {
                typeset(title).font(.callout).lineLimit(1)
                Spacer(minLength: 0)
            }
            if let close, on || hovered {
                Button("关闭标签页", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.plain).imageScale(.small).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, iconOnly ? 0 : 12).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { RoundedRectangle(cornerRadius: 10).fill(on ? .white.opacity(scheme == .dark ? 0.18 : 1) : .primary.opacity(hovered ? 0.06 : 0)).shadow(color: .black.opacity(on ? 0.12 : 0), radius: 2, y: 0.5) }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hover.on = $0 }
        .accessibilityElement(children: .contain).accessibilityLabel(title).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton).accessibilityAction(.default, select)
    }
}

/// Dragging in the title bar moves the window, except on the tabs in here.
struct NoWindowDrag<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: Content
    final class Host: NSHostingView<Content> { override var mouseDownCanMoveWindow: Bool { false } }
    func makeNSView(context: Context) -> Host { let v = Host(rootView: content); v.sizingOptions = []; v.safeAreaRegions = []; return v }
    func updateNSView(_ v: Host, context: Context) { v.rootView = content }
}

/// Problems stay here until dismissed; nothing covers the page.
struct Banner: View {
    @EnvironmentObject var m: AppModel
    var body: some View {
        if let text = m.message {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Button("关闭提示", systemImage: "xmark") { m.message = nil }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8).background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 16).padding(.top, 12)
        }
    }
}

struct Reader: View {
    @EnvironmentObject var m: AppModel
    @AppStorage("readerInfo") private var showInfo = false
    let tab: ReaderTab

    var body: some View {
        VStack(spacing: 0) {
            Banner()
            ReaderTools(pdf: m.pdf, showInfo: $showInfo)
            Divider()
            HStack(spacing: 0) {
                if m.pdf.file != nil {
                    PDFPane(session: m.pdf).id(ObjectIdentifier(m.pdf.view))
                        .overlay { SelectionCard(translator: m.translator, pdf: m.pdf) }
                } else {
                    ContentUnavailableView("打不开这个 PDF", systemImage: "doc.questionmark").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if showInfo, let item = m.library.items[tab.item] {
                    Divider()
                    InfoPage(item: item).id(item.id).frame(width: 360)
                }
            }
        }
    }
}

struct ReaderTools: View {
    @ObservedObject var pdf: PDFSession
    @Binding var showInfo: Bool

    var body: some View {
        HStack(spacing: 14) {
            Button("缩小", systemImage: "minus.magnifyingglass") { pdf.view.zoomOut(nil) }.help("缩小")
            Button("放大", systemImage: "plus.magnifyingglass") { pdf.view.zoomIn(nil) }.help("放大")
            Button("适合窗口", systemImage: "arrow.left.and.right.square") { pdf.view.autoScales = true }.help("页面宽度适合窗口")
            Spacer()
            BarField(prompt: "在 PDF 中查找", text: $pdf.query, slim: true, note: pdf.findNote).imageScale(.medium).onSubmit { pdf.findNext() }.frame(width: 220)
            Button("信息", systemImage: "sidebar.right") { showInfo.toggle() }.help(showInfo ? "隐藏信息" : "显示信息")
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless).imageScale(.large)
        .padding(.horizontal, 16).frame(height: 40)
    }
}
