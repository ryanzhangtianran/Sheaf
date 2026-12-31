import Core
import SwiftUI

@main
struct SheafApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject var m = AppModel()

    /// With a mouse connected macOS shows wide scroll bars all the time. In this app they are thin and only there while scrolling.
    init() { UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars") }

    var body: some Scene {
        Window("Sheaf", id: "main") {
            ContentView().environmentObject(m).onAppear { delegate.model = m }
        }
        .windowStyle(.hiddenTitleBar)  // the tabs take its place
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加 PDF…") { pickPDFs { m.addPDFs($0) } }.keyboardShortcut("o")
                Button("导出 BibTeX…") { m.exportBibTeX(m.batch) }.keyboardShortcut("e")
                Button("查询录用情况") { m.checkPublished(m.batch) }.keyboardShortcut("k").disabled(m.status != nil)
                Divider()
                Button("WebDAV 同步") { m.syncNow() }.keyboardShortcut("s")
            }
            SidebarCommands()
            CommandMenu("标签页") {
                Button("下一个标签页") { m.cycle(1) }.keyboardShortcut(.tab, modifiers: .control)
                Button("上一个标签页") { m.cycle(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                Button("关闭标签页") { if let id = m.active { m.close(id) } }.disabled(m.active == nil)
                Button("重新打开关闭的标签页") { m.reopenClosed() }.keyboardShortcut("t", modifiers: [.command, .shift])
            }
            CommandMenu("阅读") {
                Button("查找下一处") { m.pdf.findNext() }.keyboardShortcut("g").disabled(m.active == nil)
                Button("查找上一处") { m.pdf.findNext(-1) }.keyboardShortcut("g", modifiers: [.command, .shift]).disabled(m.active == nil)
                Button("高亮所选") { m.pdf.highlight() }.keyboardShortcut("h", modifiers: [.command, .shift])
                Button("翻译所选或本页") { m.translatePDF() }.keyboardShortcut("t", modifiers: [.command, .control])
            }
        }
        Settings {
            AsHighAsNeeded(limit: (NSScreen.main?.visibleFrame.height ?? 800) - 60) { SettingsView() }.frame(width: 500).fixedSize(horizontal: false, vertical: true).environmentObject(m)
        }
    }
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    /// ⌘W closes the tab in front, and the window only from the library. ⌘1 to ⌘9 pick a tab, a middle click closes one.
    func applicationDidFinishLaunching(_ note: Notification) {
        applyAppearance(UserDefaults.standard.string(forKey: "appearance") ?? "")
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseUp]) { [weak self] event in
            guard let m = self?.model, event.window?.identifier?.rawValue == "main" else { return event }
            if event.type == .otherMouseUp {
                guard event.buttonNumber == 2, let id = m.hoveredTab else { return event }
                m.closeWithMouse(id)
                return nil
            }
            guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, let key = event.charactersIgnoringModifiers else { return event }
            if key == "w", let id = m.active { m.close(id); return nil }
            if let n = Int(key), n > 0 { m.selectNumber(n); return nil }
            return event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        model?.pdf.rememberPage()
        return model?.pdf.saveOrGiveUp() == false ? .terminateCancel : .terminateNow
    }
}

@MainActor
func pickPDFs(_ use: ([URL]) -> Void) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.pdf]
    panel.allowsMultipleSelection = true
    if panel.runModal() == .OK { use(panel.urls) }
}

struct ContentView: View {
    @EnvironmentObject var m: AppModel
    @StateObject private var sheet = SheetEdge()

    var body: some View {
        ZStack(alignment: .top) {
            // Stays in place behind a PDF, so the list is where it was on return.
            LibraryPage(sheet: sheet).opacity(m.active == nil ? 1 : 0).disabled(m.active != nil).accessibilityHidden(m.active != nil)
            if let tab = m.tabs.first(where: { $0.id == m.active }) { Reader(tab: tab).belowTabs().background(Color(nsColor: .windowBackgroundColor)) }
        }
        .overlay(alignment: .top) { TabBar(sheet: sheet).ignoresSafeArea(edges: .top) }
        .background(ToolbarRow())
        .frame(minWidth: 820, minHeight: 480)
        .navigationTitle(m.tabs.first { $0.id == m.active }.map(m.title) ?? "Sheaf")
        .alert("确认大量删除？", isPresented: Binding(get: { m.manyDeletions != nil }, set: { if !$0 { m.manyDeletions = nil } })) {
            Button("继续并删除", role: .destructive) { m.syncNow(allowManyDeletions: true) }
            Button("取消", role: .cancel) {}
        } message: { Text("\(m.manyDeletions?.errorDescription ?? "")\n如果你没有主动删过这么多文献，请取消，并检查 WebDAV 地址。") }
        .confirmationDialog("删除所选的 \(m.selection.count) 篇文献？", isPresented: $m.confirmDelete) {
            Button("移到废纸篓", role: .destructive) { m.deleteSelected() }
        } message: { Text("PDF 会一起移到废纸篓，下次同步时也会从 WebDAV 删除。") }
    }
}

/// Where the sheet of the library starts, in the window: the tabs line up with it.
final class SheetEdge: ObservableObject { @Published var x: CGFloat = 220 }

struct LibraryPage: View {
    @EnvironmentObject var m: AppModel
    let sheet: SheetEdge
    @AppStorage("libraryInfo") private var showInfo = false

    var body: some View {
        NavigationSplitView {
            Sidebar().scrollContentBackground(.hidden).belowTabs().background(SidebarShade().ignoresSafeArea()).toolbar(removing: .sidebarToggle).navigationSplitViewColumnWidth(min: 200, ideal: 210)
        } detail: {
            VStack(spacing: 0) {
                Banner()
                if m.place != .search {
                    HStack(spacing: 12) {
                        BarField(prompt: m.inPDFs ? "搜索文献信息和 PDF 全文" : "搜索标题、作者、摘要", text: $m.filter).frame(maxWidth: 420)
                        Toggle("PDF 全文", isOn: $m.inPDFs).fixedSize().help("同时搜索 PDF 里的文字")
                        Spacer(minLength: 0)
                        let what = m.selection.count > 1 ? "所选的 \(m.selection.count) 篇" : "列表里的全部文献"
                        Button("导出 BibTeX", systemImage: "square.and.arrow.up") { m.exportBibTeX(m.batch) }.help("导出\(what)，已录用的用正式发表版")
                        Button("信息", systemImage: "sidebar.right") { showInfo.toggle() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).imageScale(.large).help(showInfo ? "隐藏信息" : "显示信息")
                    }.padding(.horizontal, 16).padding(.vertical, 12)  // in line with the rows, which start 10 in
                }
                HStack(spacing: 0) {
                    if m.place == .search {
                        SearchList().frame(maxWidth: m.hit == nil ? .infinity : 380)
                        if let hit = m.hit {
                            Divider()
                            VStack(spacing: 0) {
                                HitTools(hit: hit).padding(.horizontal, 16).frame(height: 54)  // in line with the search field
                                Divider()
                                Group { if hit.pdf == nil { HitDetail(hit: hit) } else { HitPDF(hit: hit) } }.id(hit.id).frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    } else {
                        ItemList(showInfo: $showInfo).padding(.horizontal, 6)
                        if showInfo {
                            Divider()
                            Group {
                                if let item = m.current {
                                    InfoPage(item: item).id(item.id)
                                        .dropDestination(for: URL.self) { urls, _ in guard m.active == nil else { return false }; m.addPDFs(urls, to: item.id); return true }
                                } else {
                                    ContentUnavailableView(m.selection.count > 1 ? "已选 \(m.selection.count) 篇" : "选择一篇文献", systemImage: "book.pages")
                                }
                            }.frame(width: 360).frame(maxHeight: .infinity)
                        }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { sheet.x = $0 }
            .floating()
        }
    }
}

extension View {
    /// Right under the tab row; the system's safe area ends lower.
    func belowTabs() -> some View { padding(.top, TabBar.row).ignoresSafeArea(edges: .top) }

    /// A rounded sheet that floats on the colour of the sidebar.
    func floating() -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        return clipShape(shape)
            .background { shape.fill(Color(nsColor: .textBackgroundColor)).shadow(color: .black.opacity(0.14), radius: 8, y: 2) }
            .overlay { shape.strokeBorder(.separator.opacity(0.6)).allowsHitTesting(false) }  // the shadow alone does not show in dark mode
            .padding(.horizontal, 10).padding(.bottom, 10).belowTabs()
            .background(SidebarShade().ignoresSafeArea())
    }
}

struct Sidebar: View {
    /// The row in which a new collection is being named, under `parent` or "" for the top level.
    struct NewRow: Equatable { let parent: String, id = UUID() }
    final class Naming: ObservableObject { @Published var row: NewRow? }
    @EnvironmentObject var m: AppModel
    @StateObject private var naming = Naming()

    var body: some View {
        let counts = m.collectionCounts
        List(selection: $m.place) {
            Label("全部文献", systemImage: "books.vertical").badge(m.library.items.count).padding(.vertical, 3).tag(Place.all)
            Label("在线检索", systemImage: "globe").padding(.vertical, 3).tag(Place.search)
            Section {
                newRow(in: "")
                ForEach(m.collections, id: \.self) { path in
                    CollectionRow(path: path).badge(counts[path] ?? 0).tag(Place.collection(path))
                        .contextMenu {
                            Button("新建子分类") { naming.row = NewRow(parent: path) }
                            if counts[path] == 0 { Button("删除分类") { m.removeCollection(path) } }
                        }
                    newRow(in: path)
                }
            } header: {
                HStack {
                    Text("分类")
                    Spacer()
                    Button("新建分类", systemImage: "plus") { naming.row = NewRow(parent: "") }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("新建分类").offset(y: -0.5)
                }.padding(.trailing, 17.5)  // in line with the numbers
            }
        }
    }

    @ViewBuilder private func newRow(in parent: String) -> some View {
        if let row = naming.row, row.parent == parent {
            NewCollection(depth: parent.isEmpty ? 0 : parent.components(separatedBy: "/").count) { name in
                guard naming.row == row else { return }  // a closed row still loses the focus, sometimes only when the next one opens
                naming.row = nil
                m.makeCollection(name, in: parent)
            }.id(row.id)
        }
    }
}

/// The row in which a new collection gets its name. Return or a click elsewhere makes it, Esc does not.
struct NewCollection: View {
    let depth: Int, done: (String) -> Void
    @StateObject private var name = Draft()
    @FocusState private var focused: Bool

    var body: some View {
        Label { TextField("新分类的名称", text: $name.text, prompt: Text(verbatim: "")).textFieldStyle(.plain).focused($focused) } icon: { Image(systemName: "folder") }
            .padding(.vertical, 3).padding(.leading, CGFloat(depth) * 14)
            .onAppear { DispatchQueue.main.async { focused = true } }
            .onSubmit { done(name.text) }
            .onExitCommand { done("") }
            .onChange(of: focused) { if !focused { done(name.text) } }
    }
}

struct CollectionRow: View {
    @EnvironmentObject var m: AppModel
    @StateObject private var target = Hover()
    let path: String

    var body: some View {
        let parts = path.components(separatedBy: "/")
        Label(parts.last!, systemImage: "folder").padding(.vertical, 3).padding(.leading, CGFloat(parts.count - 1) * 14)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .background { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(target.on ? 0.3 : 0)).padding(.horizontal, -4) }
            .dropDestination(for: Dropped.self) { dropped, _ in guard m.active == nil else { return false }; m.drop(dropped, into: path); return true } isTargeted: { target.on = $0 }
    }
}

/// Puts entries into collections and takes them out again; a tick shows where all of them are.
struct CollectionMenu: View {
    @EnvironmentObject var m: AppModel
    let ids: Set<String>

    var body: some View {
        Menu("添加到分类", systemImage: "folder.badge.plus") {
            ForEach(m.collections, id: \.self) { path in
                Toggle(path, isOn: Binding { ids.allSatisfy { m.library.items[$0]?.collections.contains(path) == true } } set: { on in
                    if on { return m.file(ids, into: path) }
                    for id in ids { m.edit(id) { $0.collections.removeAll { $0 == path } } }
                    m.flash("\(ids.count) 篇已移出“\(path.components(separatedBy: "/").last!)”")
                })
            }
        }.disabled(m.collections.isEmpty)
    }
}

/// What a collection accepts.
enum Dropped: Transferable {
    case file(URL), entry(String)
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation { (url: URL) in Dropped.file(url) }
        ProxyRepresentation { (id: String) in Dropped.entry(id) }
    }
}

// MARK: shared pieces

/// The rounded text field at the top of both lists.
struct BarField: View {
    let prompt: String
    @Binding var text: String
    var slim = false, note = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 6) {
            // Of all these fields only the one in front is enabled, so the shortcut goes to that one.
            Button("查找", systemImage: "magnifyingglass") { focused = true }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut("f").help("⌘F")
            TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
            if !note.isEmpty { Text(note).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
            if !text.isEmpty { Button("清空", systemImage: "xmark.circle.fill") { text = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, slim ? 8 : 10).padding(.vertical, slim ? 5 : 7)
        .well()
    }
}

extension View {
    /// The grey that text fields and quotations lie on. Rounded by 8 like the rows of the lists; what floats is rounded by 14.
    func well() -> some View { background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8)) }
}

struct PaperRow<Mark: View>: View {
    let item: Item
    @ViewBuilder let mark: Mark

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            typeset(item.shownTitle).lineLimit(2)
            HStack(spacing: 6) {
                Text(byline).lineLimit(1)
                Spacer(minLength: 0)
                mark
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 8).padding(.horizontal, 4).help(item.shownTitle)
    }

    private var byline: String {
        [item.byline, item.year, item.venue].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension Item {
    var shownTitle: String { title.isEmpty ? "（无标题）" : readable(title) }
    var byline: String { creators.prefix(2).map(\.last).joined(separator: ", ") + (creators.count > 2 ? " 等" : "") }
}

/// A page of text at a comfortable reading width.
struct ReadingPage<Content: View>: View {
    var compact = false
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content }
                .frame(maxWidth: 680, alignment: .leading).padding(.horizontal, compact ? 20 : 32).padding(.vertical, compact ? 16 : 24).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

/// The small label above a part of a page.
struct Heading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.subheadline.weight(.medium)).foregroundStyle(.secondary) }
}

/// Entries can come from a server, so only ordinary web links are opened.
func webURL(_ item: Item) -> URL? {
    URL(string: item.url.isEmpty && !item.doi.isEmpty ? "https://doi.org/\(item.doi)" : item.url).flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil }
}

struct WebLink: View {
    let item: Item
    var body: some View {
        if let url = webURL(item) {
            Button("网页", systemImage: "safari") { NSWorkspace.shared.open(url) }.help(url.absoluteString)
        }
    }
}

// MARK: library

struct ItemList: View {
    @EnvironmentObject var m: AppModel
    @Binding var showInfo: Bool

    var body: some View {
        GeometryReader { space in
            ItemTable(m: m, rows: m.rows, selection: m.selection, sort: m.sort, isEmpty: m.library.items.isEmpty, filtered: !m.filter.isEmpty,
                      hidden: m.active != nil, height: space.size.height, showInfo: $showInfo).equatable().background(ColumnWidths())
        }.padding(.bottom, 5)  // as above the first row
    }
}

/// Shares out the width of the list behind which it lies. SwiftUI itself gives every column the same part of what is left over.
struct ColumnWidths: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Sharer() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Sharer: NSView {
        private weak var table: NSTableView?

        override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); share() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); DispatchQueue.main.async { [weak self] in self?.share() } }  // the table is not there before

        private func share() {
            func find(_ v: NSView) -> NSTableView? { (v as? NSTableView).flatMap { $0.tableColumns.count == 5 ? $0 : nil } ?? v.subviews.lazy.compactMap(find).first }
            if table == nil { table = sequence(first: self as NSView, next: \.superview).lazy.compactMap(find).first }
            guard let table else { return }
            table.columnAutoresizingStyle = .noColumnAutoresizing
            let columns = table.tableColumns, gap = table.intercellSpacing.width
            var shown = Set(columns.indices)
            func room() -> CGFloat { bounds.width - CGFloat(shown.count) * gap - 15 }  // the rows start and end a little inside
            for i in [4, 2, 3, 1] where shown.reduce(0, { $0 + columns[$1].minWidth }) > room() { shown.remove(i) }  // rather than cut off at the edge
            for (i, column) in columns.enumerated() where column.isHidden == shown.contains(i) { column.isHidden.toggle() }
            let room = room()
            var left = room
            for (column, part) in zip(columns.dropFirst(), [0.16, 0.055, 0.125, 0.11]) where !column.isHidden {
                column.width = max(column.minWidth, (room * part).rounded())
                left -= column.width
            }
            columns[0].width = left
        }
    }
}

/// Drawing the table is the slowest thing in the app, so it is only done when what it shows has changed, and not for
/// every progress message or while a PDF is in front.
struct ItemTable: View, Equatable {
    let m: AppModel  // not observed
    let rows: [Item], selection: Set<String>, sort: [KeyPathComparator<Item>], isEmpty: Bool, filtered: Bool, hidden: Bool
    let height: CGFloat
    @Binding var showInfo: Bool

    static func == (a: Self, b: Self) -> Bool {
        a.hidden && b.hidden || a.height == b.height && a.isEmpty == b.isEmpty && a.filtered == b.filtered && a.selection == b.selection && a.sort == b.sort && a.rows == b.rows
    }

    var body: some View {
        // Rows of 40 or a little more, so that the last one in sight ends at the bottom edge and is not cut. The header takes 28 and the gap below it 5.
        let room = height - 33, count = max(1, (room / 40).rounded(.down)), rowHeight = max(40, (room / count * 2).rounded(.down) / 2)
        let taller = Set(rows.prefix(max(0, Int((room - count * rowHeight) * 2))).map(\.id))  // the system rounds up to half points: what is left goes to the first ones
        Table(of: Item.self, selection: Binding { m.selection } set: { m.selection = $0 }, sortOrder: Binding { m.sort } set: { m.sort = $0 }) {
            TableColumn("标题", value: \.shownTitle, comparator: .localizedStandard) { item in
                HStack(spacing: 6) {
                    Image(systemName: "doc.text.fill").imageScale(.small).foregroundStyle(.secondary).opacity(item.files.isEmpty ? 0 : 1).accessibilityLabel("有 PDF").accessibilityHidden(item.files.isEmpty)
                    typeset(item.shownTitle).lineLimit(1)
                }.frame(minHeight: rowHeight - 8 + (taller.contains(item.id) ? 0.5 : 0)).help(item.shownTitle)  // sets the height of the row
            }.width(min: 180, ideal: 200)
            TableColumn("作者", value: \.authors, comparator: .localizedStandard) { Text($0.byline).lineLimit(1).font(.callout).foregroundStyle(.secondary) }.width(min: 80, ideal: 80)
            TableColumn("年份", value: \.year) { Text($0.year).monospacedDigit().font(.callout).foregroundStyle(.secondary) }.width(min: 44, ideal: 44)
            TableColumn("出处", value: \.outletLabel, comparator: .localizedStandard) { item in
                HStack(spacing: 4) {  // the names start under the column's title
                    if !item.outlet.name.isEmpty {
                        Text(item.outlet.name).lineLimit(1)  // a long one is cut, not its year
                        Text(item.outlet.year).monospacedDigit().fixedSize()
                    }
                    if item.published != nil { Image(systemName: "checkmark.seal.fill").imageScale(.small).foregroundStyle(.green).accessibilityLabel("已录用") }
                }.font(.callout).foregroundStyle(.secondary).help(item.published?.venue ?? item.venue)
            }.width(min: 104, ideal: 104)
            TableColumn("添加日期", value: \.added) { Text($0.added, format: Date.ISO8601FormatStyle(timeZone: .current).year().month().day()).monospacedDigit().lineLimit(1).font(.callout).foregroundStyle(.secondary) }.width(min: 88, ideal: 88)
        } rows: { ForEach(rows) { TableRow($0).draggable($0.id) } }
        .environment(\.defaultMinListRowHeight, rowHeight)  // the stripes below the last entry follow this
        .contextMenu(forSelectionType: String.self) { ids in
            if !ids.isEmpty {
                if ids.count == 1, let item = m.library.items[ids.first!] {
                    if m.library.present(item).isEmpty { Button("添加 PDF…") { pickPDFs { m.addPDFs($0, to: item.id) } } } else { Button("打开 PDF") { m.open(item) } }
                    Button("显示信息") { m.selection = ids; showInfo = true }
                    Divider()
                }
                CollectionMenu(ids: ids)
                Button("查询录用情况") { m.selection = ids; m.checkPublished(m.selected) }
                if ids.contains(where: { m.library.items[$0]?.canBeCompleted == true }) { Button("补全文献信息") { m.selection = ids; m.identify(m.selected) } }
                Divider()
                Button("复制 BibTeX") { m.selection = ids; m.copyBibTeX(m.selected) }
                Button("导出 BibTeX…") { m.selection = ids; m.exportBibTeX(m.selected) }
                Divider()
                Button("移到废纸篓…", role: .destructive) { m.selection = ids; m.confirmDelete = true }
            }
        } primaryAction: { ids in for id in ids { if let item = m.library.items[id] { m.open(item) } } }
        .onDeleteCommand { if m.active == nil, !m.selection.isEmpty { m.confirmDelete = true } }
        .overlay {
            if isEmpty {
                ContentUnavailableView {
                    Label("文献库是空的", systemImage: "books.vertical")
                } description: { Text("拖入 PDF，或在设置里导入") } actions: {
                    SettingsLink { Text("打开设置…") }
                    Button("在线检索") { m.place = .search }
                }
            } else if rows.isEmpty {
                if filtered { ContentUnavailableView.search } else { ContentUnavailableView("分类是空的", systemImage: "folder", description: Text("把文献或 PDF 拖到左侧的分类上")) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in guard m.active == nil else { return false }; m.addPDFs(urls); return true }
    }
}

/// The column beside the list or an open PDF. The title and collections are edited in place, the rest behind the pencil.
struct InfoPage: View {
    @EnvironmentObject var m: AppModel
    @StateObject private var editing = Hover()
    let item: Item

    var body: some View {
        let files = m.library.present(item)
        ReadingPage(compact: true) {
            VStack(alignment: .leading, spacing: 10) {
                EditField(label: "标题", prompt: "标题", value: item.title, shown: readable(item.title)) { text in m.edit(item.id) { $0.title = text } }.font(.title3.weight(.semibold))
                HStack(spacing: 14) {
                    if let found = item.published {
                        Label(found.label, systemImage: "checkmark.seal.fill").fontWeight(.medium).foregroundStyle(.green)
                            .contextMenu { Button("不是这篇") { m.edit(item.id) { $0.dismissPublication() } } }
                    } else { Text(item.outletLabel).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                    Group {
                        WebLink(item: item)
                        Button("编辑信息", systemImage: "square.and.pencil") { editing.on = true }.help("修改作者、会议、日期、DOI 等")
                            .popover(isPresented: $editing.on, arrowEdge: .bottom) { details.presentationBackground(Color(nsColor: .windowBackgroundColor)) }
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).imageScale(.large)
                }.lineLimit(1)
                if files.isEmpty {
                    HStack(spacing: 8) {
                        if item.arxivPDF != nil { Button("下载 PDF", systemImage: "arrow.down.doc") { m.downloadPDF(item) }.disabled(m.downloading.contains(item.id)).help("从 arXiv 下载") }
                        Button("添加 PDF…", systemImage: "doc.badge.plus") { pickPDFs { m.addPDFs($0, to: item.id) } }.help("添加本机上的 PDF")
                    }
                }
                else if files.count > 1 { Menu("打开 PDF", systemImage: "book") { ForEach(files) { f in Button(f.name) { m.open(item, f) } } }.fixedSize() }
                else if m.active == nil { Button("打开 PDF", systemImage: "book") { m.open(item) }.buttonStyle(.borderedProminent) }
            }
            Divider()
            section("作者") {} content: {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading), count: 2), alignment: .leading, spacing: 6) {
                    ForEach(Array(item.creators.prefix(30).enumerated()), id: \.offset) { Text($1.full) }
                    if item.creators.count > 30 { Text("等 \(item.creators.count) 人").foregroundStyle(.secondary) }
                }.textSelection(.enabled)
            }
            section("分类") {
                CollectionMenu(ids: [item.id]).labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.plain).foregroundStyle(.secondary).menuIndicator(.hidden).fixedSize().help("添加到分类")
            } content: {
                EditField(label: "分类", prompt: "用分号分隔，子分类写成 A/B", value: item.collections.joined(separator: "; ")) { text in
                    m.edit(item.id) { $0.collections = collectionPaths(text) }
                }
            }
            section("BibTeX") {
                if item.published != nil { Button("复制预印本版") { m.copyBibTeX([item], preprint: true) } }
                Button("复制") { m.copyBibTeX([item]) }
            } content: {
                Text(m.bibtex([item]).trimmingCharacters(in: .newlines)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12).well()
            }
        }
    }

    private func section(_ title: String, @ViewBuilder buttons: () -> some View, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) { Heading(title); Spacer(); buttons().buttonStyle(.borderless).font(.subheadline) }
            content()
        }
    }

    /// Only for putting right what an import got wrong or left out.
    private var details: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
            row("作者") {
                box(EditField(label: "作者", prompt: "用分号分隔", value: item.creators.map(\.full).joined(separator: "; ")) { text in m.edit(item.id) { $0.creators = Creator.list(text, keeping: $0.creators) } }).lineLimit(4, reservesSpace: true)
            }
            row("期刊或会议") { boxed("期刊或会议", \.venue) }
            row("日期") { boxed("日期", \.date) }
            row("卷 / 期 / 页码") { HStack { boxed("卷", \.volume); boxed("期", \.issue); boxed("页码", \.pages) } }
            row("DOI") { boxed("DOI", \.doi) }
            row("arXiv") { boxed("arXiv", \.arxiv) }
            row("网址") { boxed("网址", \.url) }
        }.padding(16).frame(width: 400)
    }

    private func row(_ label: String, @ViewBuilder _ content: () -> some View) -> some View {
        GridRow { Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing); content() }
    }

    private func boxed(_ label: String, _ path: WritableKeyPath<Item, String>) -> some View {
        box(EditField(label: label, value: item[keyPath: path]) { text in m.edit(item.id) { $0[keyPath: path] = text } })
    }

    private func box(_ field: EditField) -> some View {
        field.padding(.horizontal, 8).padding(.vertical, 5).well()
    }
}

// MARK: online search

struct SearchList: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        VStack(spacing: 0) {
            BarField(prompt: "关键词、arXiv 编号或 DOI", text: $m.query).onSubmit { m.search() }.frame(maxWidth: 348).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 12)
            if m.hits.isEmpty { ContentUnavailableView("检索 arXiv 和 IEEE", systemImage: "globe").frame(maxHeight: .infinity) }
            else {
                ScrollViewReader { list in
                    List(selection: $m.hitID) {
                        ForEach(m.hits) { hit in
                            PaperRow(item: hit.item) { if m.library.existing(hit.item) != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("已在库中").accessibilityLabel("已在库中") } }
                        }
                        if m.moreHits { Button("加载更多") { m.search(more: true) }.buttonStyle(.link).disabled(m.finding != nil).frame(maxWidth: .infinity).padding(.vertical, 8) }
                    }
                    .scrollContentBackground(.hidden).padding(.horizontal, 6)
                    .onChange(of: m.hit == nil) { if let id = m.hitID { Task { list.scrollTo(id) } } }  // titles wrap in the narrow list and push the row away
                }
            }
        }
    }
}

/// The paper itself, from arXiv or from the library.
struct HitPDF: View {
    final class Loading: ObservableObject {
        @Published var file: URL?
        @Published var progress: Progress?
        @Published var problem: String?
        @Published var attempt = 0
    }
    @EnvironmentObject var m: AppModel
    @StateObject private var loading = Loading()
    let hit: Hit

    var body: some View {
        Group {
            if let file = loading.file { PDFPreview(file: file) }
            else if let problem = loading.problem {
                ContentUnavailableView { Label("PDF 没有下载成功", systemImage: "doc.questionmark") } description: { Text(problem) } actions: { Button("重试") { loading.attempt += 1 } }
            } else {
                VStack(spacing: 8) {
                    if let progress = loading.progress { ProgressView(progress).labelsHidden().frame(width: 160) } else { ProgressView().controlSize(.small) }
                    Text("正在下载 PDF").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: loading.attempt) {
            loading.problem = nil
            if let mine = m.library.existing(hit.item).flatMap({ m.library.present($0).first }) { return loading.file = m.library.url(mine) }
            try? await Task.sleep(for: .milliseconds(300))  // while going through the list with the arrow keys
            guard !Task.isCancelled else { return }
            do {
                loading.file = try await withTaskCancellationHandler {
                    try await m.pdf(of: hit.item) { progress in Task { @MainActor in loading.progress = progress } }
                } onCancel: { Task { @MainActor in m.stopLooking(at: hit.item) } }
            } catch { if !Task.isCancelled { loading.problem = error.localizedDescription } }
        }
    }
}

struct HitTools: View {
    @EnvironmentObject var m: AppModel
    let hit: Hit

    var body: some View {
        HStack(spacing: 8) {
            if m.library.existing(hit.item) != nil { Label("已在库中", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            else {
                let counts = m.collectionCounts
                Button(hit.pdf == nil ? "导入条目" : "导入条目和 PDF", systemImage: "square.and.arrow.down") { m.add(hit) }.buttonStyle(.borderedProminent)
                Picker("导入到分类", selection: Binding { counts[m.importInto] == nil ? "" : m.importInto } set: { m.importInto = $0 }) {
                    Text("不分类").tag("")
                    Divider()
                    ForEach(m.collections, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().fixedSize().help("导入到这个分类")
            }
            WebLink(item: hit.item)
            Spacer(minLength: 0)
            Button("关闭", systemImage: "xmark") { m.hitID = nil }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("关闭")
        }
    }
}

/// For a result without a PDF.
struct HitDetail: View {
    let hit: Hit

    var body: some View {
        ReadingPage {
            VStack(alignment: .leading, spacing: 10) {
                typeset(hit.item.shownTitle).font(.title2.weight(.semibold))
                Text(hit.item.creators.map(\.full).joined(separator: ", ")).foregroundStyle(.secondary)
                Text([hit.item.venue, hit.item.date, hit.item.doi, hit.item.arxiv].filter { !$0.isEmpty }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                Text("PDF 需要自己从网页下载，导入条目后拖到它的信息栏里。").font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Heading("摘要")
                typeset(hit.item.abstract.isEmpty ? "没有摘要" : readable(hit.item.abstract)).lineSpacing(4).foregroundStyle(hit.item.abstract.isEmpty ? .secondary : .primary)
            }
        }.textSelection(.enabled)
    }
}

/// The colours offered for highlights, by the name kept in the settings.
let highlightColors: [(id: String, name: String, color: NSColor)] = [("yellow", "黄色", .systemYellow), ("green", "绿色", .systemGreen), ("blue", "蓝色", .systemCyan), ("pink", "粉色", .systemPink), ("purple", "紫色", .systemPurple)]

/// "" follows the system.
func applyAppearance(_ name: String) { NSApp.appearance = ["light": NSAppearance.Name.aqua, "dark": .darkAqua][name].flatMap(NSAppearance.init(named:)) }

struct SettingsView: View {
    final class Update: ObservableObject {
        static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        @Published var note = version
        @Published var found: Release?
        @Published var checking = false

        @MainActor func check() async {
            (checking, note) = (true, "正在检查…")
            do {
                let latest = try await Release.latest()
                if latest.isNewer(than: Self.version) { found = latest }
                note = found.map { "\(Self.version)，有新版 \($0.version)" } ?? "\(Self.version)，已是最新"
            } catch { note = error.localizedDescription }
            checking = false
        }
    }
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = ""
    @AppStorage("highlightColor") private var highlight = "yellow"
    @AppStorage("davServer") private var server = ""
    @AppStorage("davUser") private var user = ""
    @AppStorage("syncAtLaunch") private var syncAtLaunch = false
    @AppStorage("translateSelection") private var translateSelection = true
    @AppStorage("translateWith") private var translateWith = "volcano"
    @AppStorage("chatAddress") private var chatAddress = ""
    @AppStorage("chatModel") private var chatModel = ""
    @StateObject private var chatKey = Draft()
    @StateObject private var chatNote = Draft()
    @StateObject private var password = Draft()
    @StateObject private var size = Draft()
    @StateObject private var update = Update()

    var body: some View {
        Form {
            Section("通用") {
                Picker("外观", selection: $appearance) { Text("跟随系统").tag(""); Text("浅色").tag("light"); Text("深色").tag("dark") }
                    .onChange(of: appearance) { applyAppearance(appearance) }
                LabeledContent("高亮颜色") {
                    HStack(spacing: 10) {
                        ForEach(highlightColors, id: \.id) { c in
                            Button { highlight = c.id } label: {
                                Circle().fill(Color(nsColor: c.color)).frame(width: 16, height: 16)
                                    .padding(3).overlay { Circle().strokeBorder(Color.primary.opacity(highlight == c.id ? 0.6 : 0), lineWidth: 1.5) }
                            }.buttonStyle(.plain).help(c.name).accessibilityLabel(c.name).accessibilityAddTraits(highlight == c.id ? .isSelected : [])
                        }
                    }
                }
                LabeledContent("版本") {
                    HStack {
                        Text(update.note)
                        if let new = update.found { Button("更新并重新打开") { dismiss(); m.install(new) }.disabled(m.status != nil) }
                        else { Button("检查更新") { Task { await update.check() } }.disabled(update.checking) }
                    }
                }
            }
            Section {
                Toggle("选中文字后自动翻译", isOn: $translateSelection)
                Picker("翻译服务", selection: $translateWith) { ForEach(FreeTranslation.allCases, id: \.rawValue) { Text($0.name).tag($0.rawValue) }; Text("大模型").tag("chat") }
                if translateWith == "chat" {
                    TextField("接口地址", text: $chatAddress, prompt: Text(verbatim: "https://api.deepseek.com"))
                    TextField("模型", text: $chatModel, prompt: Text(verbatim: "deepseek-chat"))
                    SecureField("API Key", text: $chatKey.text, prompt: Text("留空表示不修改"))
                    LabeledContent(chatNote.text) {
                        Button("保存并测试") {
                            m.attempt { if !chatKey.text.isEmpty { try Keychain.write(chatKey.text, .translation); chatKey.text = ""; Translator.forgetKey() } }
                            chatNote.text = "正在测试…"
                            Task { do { chatNote.text = "可以用：robot → " + (try await translate("robot", with: Translator.service())).text } catch { chatNote.text = error.localizedDescription } }
                        }.disabled(chatAddress.isEmpty || chatModel.isEmpty)
                    }
                }
            } header: { Text("翻译") } footer: {
                note(translateWith == "chat" ? "接口需要兼容 OpenAI 格式。选中的文字会发给这个服务。" : "选中的文字会发给所选的服务，它不可用时换成另外两家；单词还会发给有道词典。")
            }
            Section {
                LabeledContent("位置") {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([m.library.root]) }.help((m.library.root.path as NSString).abbreviatingWithTildeInPath)
                }
                LabeledContent("内容", value: "\(m.library.items.count) 篇文献，\(m.library.items.values.reduce(0) { $0 + $1.files.count }) 个 PDF\(size.text)")
                LabeledContent("从 Zotero 导入") { Button("导入…") { dismiss(); m.importFromZotero() }.disabled(m.status != nil) }
            } header: { Text("文献库") } footer: { note("导入不会改动 Zotero 的数据，也不会覆盖已经导入过的条目。") }
            Section {
                TextField("WebDAV 地址", text: $server, prompt: Text(verbatim: "https://dav.example.com/dav/"))
                TextField("用户名", text: $user)
                SecureField("密码", text: $password.text, prompt: Text("留空表示不修改"))
                Toggle("打开应用时自动同步", isOn: $syncAtLaunch).disabled(server.isEmpty)
                LabeledContent("上次同步：" + (m.lastSync?.formatted(date: .abbreviated, time: .shortened) ?? "还没有记录")) {
                    Button("保存并同步") {
                        m.attempt {
                            if !password.text.isEmpty { try Keychain.write(password.text); password.text = "" }
                            dismiss()  // progress and results show in the main window
                            m.syncNow()
                        }
                    }.disabled(server.isEmpty || m.status != nil)
                }
            } header: { Text("同步") }
        }
        .formStyle(.grouped)
        .task(id: m.library.items.count) {
            let folder = m.library.url("files")
            let bytes = await Task.detached { ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } }.value
            size.text = "，占用 " + Int64(bytes).formatted(.byteCount(style: .file))
        }
    }

    private func note(_ text: String) -> some View { Text(text).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading) }
}
