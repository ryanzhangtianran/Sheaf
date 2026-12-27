import Core
import SwiftUI
import Translation

@main
struct PaperLiteApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject var m = AppModel()

    var body: some Scene {
        Window("PaperLite", id: "main") {
            ContentView().environmentObject(m).onAppear { delegate.model = m }
        }
        .windowStyle(.hiddenTitleBar)  // the tabs take its place
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加 PDF…") { pickPDFs { m.addPDFs($0) } }.keyboardShortcut("o")
                Button("导出 BibTeX…") { m.exportBibTeX(m.batch) }.keyboardShortcut("e")
                Button("联网核对录用") { m.checkPublished(m.batch) }.keyboardShortcut("k").disabled(m.status != nil)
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
                Button("高亮所选") { m.pdf.highlight() }.keyboardShortcut("h", modifiers: [.command, .shift])
                Button("移除所选高亮") { m.pdf.removeHighlight() }
                Button("翻译所选或本页") { m.translatePDF() }.keyboardShortcut("t", modifiers: [.command, .control])
            }
        }
        Settings { SettingsView().environmentObject(m) }
    }
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    /// ⌘W closes the tab in front, and the window only from the library. ⌘1 to ⌘9 pick a tab, a middle click closes one.
    func applicationDidFinishLaunching(_ note: Notification) {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseUp]) { [weak self] event in
            guard let m = self?.model, event.window?.identifier?.rawValue == "main" else { return event }
            if event.type == .otherMouseUp {
                guard event.buttonNumber == 2, let id = m.hoveredTab else { return event }
                m.close(id)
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
        return model?.pdf.save() == false ? .terminateCancel : .terminateNow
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

    var body: some View {
        ZStack(alignment: .top) {
            // Stays in place behind a PDF, so the list is where it was on return.
            LibraryPage().opacity(m.active == nil ? 1 : 0).disabled(m.active != nil).accessibilityHidden(m.active != nil)
            if let tab = m.tabs.first(where: { $0.id == m.active }) { Reader(tab: tab).background(Color(nsColor: .windowBackgroundColor)) }
        }
        .overlay(alignment: .top) { TabBar().ignoresSafeArea(edges: .top) }
        .background(ToolbarRow())
        .frame(minWidth: 820, minHeight: 480)
        .navigationTitle(m.tabs.first { $0.id == m.active }.map(m.title) ?? "PaperLite")
        .alert("确认大量删除？", isPresented: Binding(get: { m.manyDeletions != nil }, set: { if !$0 { m.manyDeletions = nil } })) {
            Button("继续并删除", role: .destructive) { m.syncNow(allowManyDeletions: true) }
            Button("取消", role: .cancel) {}
        } message: { Text("\(m.manyDeletions?.errorDescription ?? "")\n如果你没有主动删过这么多文献，请取消，并检查 WebDAV 地址。") }
        .confirmationDialog("删除所选的 \(m.selection.count) 篇文献？", isPresented: $m.confirmDelete) {
            Button("移到废纸篓", role: .destructive) { m.deleteSelected() }
        } message: { Text("PDF 会一起移到废纸篓，下次同步时也会从 WebDAV 删除。") }
    }
}

struct LibraryPage: View {
    @EnvironmentObject var m: AppModel
    @AppStorage("libraryInfo") private var showInfo = false

    var body: some View {
        NavigationSplitView {
            Sidebar().scrollContentBackground(.hidden).background(SidebarShade().ignoresSafeArea()).toolbar(removing: .sidebarToggle).navigationSplitViewColumnWidth(min: 200, ideal: 210)
        } detail: {
            VStack(spacing: 0) {
                Banner()
                if m.place != .search {
                    HStack(spacing: 12) {
                        BarField(prompt: "搜索标题、作者、摘要、标签、笔记", text: $m.filter).frame(maxWidth: 420)
                        Spacer(minLength: 0)
                        let what = m.selection.count > 1 ? "所选的 \(m.selection.count) 篇" : "列表里的全部文献"
                        Button("核对录用", systemImage: "checkmark.seal") { m.checkPublished(m.batch) }.disabled(m.status != nil).help("联网查\(what)有没有正式发表")
                        Button("导出 BibTeX", systemImage: "square.and.arrow.up") { m.exportBibTeX(m.batch) }.help("导出\(what)，已录用的用正式发表版")
                        Button("信息和笔记", systemImage: "sidebar.right") { showInfo.toggle() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).imageScale(.large).help(showInfo ? "隐藏信息和笔记" : "显示信息和笔记")
                    }.padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 12)  // in line with the rows, which start 10 in
                }
                HStack(spacing: 0) {
                    if m.place == .search {
                        SearchList().frame(width: 380)
                        Divider()
                        Group {
                            if let hit = m.hit { HitDetail(hit: hit) } else { ContentUnavailableView("选择一条检索结果", systemImage: "text.magnifyingglass") }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
            .background(Color(nsColor: .textBackgroundColor))
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        let counts = m.collectionCounts
        List(selection: $m.place) {
            Label("全部文献", systemImage: "books.vertical").badge(m.library.items.count).padding(.vertical, 3).tag(Place.all)
            Label("在线检索", systemImage: "globe").padding(.vertical, 3).tag(Place.search)
            Section("分类") {
                ForEach(counts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { path in
                    let parts = path.components(separatedBy: "/")
                    Label(parts.last!, systemImage: "folder").badge(counts[path] ?? 0).padding(.vertical, 3).padding(.leading, CGFloat(parts.count - 1) * 14).tag(Place.collection(path))
                }
            }
        }
    }
}

// MARK: shared pieces

/// The rounded text field at the top of both lists.
struct BarField: View {
    let prompt: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain)
            if !text.isEmpty { Button("清空", systemImage: "xmark.circle.fill") { text = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct PaperRow<Mark: View>: View {
    let item: Item
    @ViewBuilder let mark: Mark

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title.isEmpty ? "（无标题）" : item.title).fontWeight(.medium).lineLimit(2)
            HStack(spacing: 6) {
                Text(byline).lineLimit(1)
                Spacer(minLength: 0)
                mark
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 9).help(item.title)
    }

    private var byline: String {
        [item.byline, item.year, item.venue].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension Item {
    var byline: String { creators.prefix(2).map(\.last).joined(separator: ", ") + (creators.count > 2 ? " 等" : "") }
}

/// A page of text at a comfortable reading width.
struct ReadingPage<Content: View>: View {
    var compact = false
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) { content }
                .frame(maxWidth: 680, alignment: .leading).padding(.horizontal, compact ? 22 : 36).padding(.vertical, compact ? 22 : 32).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

struct Heading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.headline) }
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

struct TranslateButton: View {
    let item: Item
    @StateObject private var panel = Panel()
    final class Panel: ObservableObject { @Published var shown = false }
    var body: some View {
        let text = [item.title, item.abstract].filter { !$0.isEmpty }.joined(separator: "\n\n")
        Button("翻译", systemImage: "translate") { panel.shown = true }.disabled(text.isEmpty)
            .help("翻译标题和摘要")
            .translationPresentation(isPresented: $panel.shown, text: text, arrowEdge: .bottom)
    }
}

// MARK: library

struct ItemList: View {
    @EnvironmentObject var m: AppModel
    @Binding var showInfo: Bool

    var body: some View {
        let rows = m.rows  // filtered and sorted on every read
        GeometryReader { space in
            let wide = space.size.width > 1310  // then titles have room enough, and the other columns share the rest
            Table(rows, selection: $m.selection, sortOrder: $m.sort) {
                TableColumn("标题", value: \.title, comparator: .localizedStandard) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.fill").imageScale(.small).foregroundStyle(.secondary).opacity(item.files.isEmpty ? 0 : 1).accessibilityLabel("有 PDF").accessibilityHidden(item.files.isEmpty)
                        Text(item.title.isEmpty ? "（无标题）" : item.title).lineLimit(1)
                    }.frame(minHeight: 28).help(item.title)  // sets the height of the row
                }.width(min: 200, ideal: 220, max: wide ? 860 : nil)
                TableColumn("作者", value: \.authors, comparator: .localizedStandard) { Text($0.byline).lineLimit(1).foregroundStyle(.secondary) }.width(min: 80, ideal: 130, max: wide ? 240 : 170)  // the tight limits leave spare width to the title
                TableColumn("年份", value: \.year) { Text($0.year).foregroundStyle(.secondary) }.width(min: 44, ideal: 50, max: wide ? 80 : 52)
                TableColumn("出处", value: \.outlet, comparator: .localizedStandard) { item in
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.seal.fill").imageScale(.small).foregroundStyle(.green).opacity(item.published == nil ? 0 : 1).accessibilityLabel("已录用").accessibilityHidden(item.published == nil)
                        if let p = item.published {
                            Text(p.short).lineLimit(1).frame(width: 48, alignment: .leading)  // so the years line up too
                            Text(p.year).monospacedDigit().fixedSize()
                        } else { Text(item.outlet).lineLimit(1).foregroundStyle(.secondary) }
                    }.font(.subheadline).help(item.published?.venue ?? item.venue)
                }.width(min: 104, ideal: 106, max: wide ? 140 : 110)
                TableColumn("添加日期", value: \.added) { Text($0.added, format: Date.ISO8601FormatStyle(timeZone: .current).year().month().day()).monospacedDigit().lineLimit(1).foregroundStyle(.secondary) }.width(min: 88, ideal: 90, max: wide ? 130 : 92)
            }
            .environment(\.defaultMinListRowHeight, 36)  // the stripes below the last entry follow this
            .contextMenu(forSelectionType: String.self) { ids in
                if !ids.isEmpty {
                    if ids.count == 1, let item = m.library.items[ids.first!] {
                        if item.files.isEmpty { Button("添加 PDF…") { pickPDFs { m.addPDFs($0, to: item.id) } } } else { Button("阅读 PDF") { m.open(item) } }
                        Button("信息和笔记") { m.selection = ids; showInfo = true }
                        Divider()
                    }
                    Button("核对录用") { m.selection = ids; m.checkPublished(m.selected) }.disabled(m.status != nil)
                    Button("复制 BibTeX") { m.selection = ids; m.copyBibTeX(m.selected) }
                    Button("导出 BibTeX…") { m.selection = ids; m.exportBibTeX(m.selected) }
                    Button("删除…", role: .destructive) { m.selection = ids; m.confirmDelete = true }
                }
            } primaryAction: { ids in for id in ids { if let item = m.library.items[id] { m.open(item) } } }
            .onDeleteCommand { if m.active == nil, !m.selection.isEmpty { m.confirmDelete = true } }
            .overlay {
                if m.library.items.isEmpty {
                    ContentUnavailableView {
                        Label("文献库是空的", systemImage: "books.vertical")
                    } description: { Text("拖入 PDF，或在设置里从 Zotero 导入") } actions: {
                        SettingsLink { Text("打开设置…") }
                        Button("在线检索") { m.place = .search }
                    }
                } else if rows.isEmpty { ContentUnavailableView.search }
            }
            .dropDestination(for: URL.self) { urls, _ in guard m.active == nil else { return false }; m.addPDFs(urls); return true }
        }
    }
}

/// The column beside the list or an open PDF. Every text on it can be edited in place.
struct InfoPage: View {
    @EnvironmentObject var m: AppModel
    @StateObject private var editing = Hover()
    let item: Item

    var body: some View {
        ReadingPage(compact: true) {
            VStack(alignment: .leading, spacing: 10) {
                field("标题", \.title).font(.title3.weight(.semibold))
                EditField(label: "作者", prompt: "作者，用分号分隔", value: item.creators.map(\.full).joined(separator: "; ")) { text in
                    m.edit(item.id) { $0.creators = split(text, ";").map(Creator.init(full:)) }
                }.foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if item.files.isEmpty { Button("添加 PDF…", systemImage: "doc.badge.plus") { pickPDFs { m.addPDFs($0, to: item.id) } } }
                    else if item.files.count > 1 { Menu("阅读 PDF", systemImage: "book") { ForEach(item.files) { f in Button(f.name) { m.open(item, f) } } }.fixedSize() }
                    else if m.active == nil { Button("阅读 PDF", systemImage: "book") { m.open(item) }.buttonStyle(.borderedProminent) }
                    Group {
                        WebLink(item: item)
                        TranslateButton(item: item)
                        Button("编辑信息", systemImage: "pencil") { editing.on = true }.help("修改会议、日期、DOI 等")
                            .popover(isPresented: $editing.on, arrowEdge: .bottom) { details.presentationBackground(Color(nsColor: .windowBackgroundColor)) }
                    }.labelStyle(.iconOnly)
                }.controlSize(.regular).padding(.top, 6)
            }
            PublishedCard(item: item)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Heading("BibTeX")
                    Spacer()
                    if item.published != nil { Button("复制预印本版") { m.copyBibTeX([item], preprint: true) } }
                    Button("复制") { m.copyBibTeX([item]) }
                }.controlSize(.small)
                Text(bibtex([item]).trimmingCharacters(in: .newlines)).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 8) {
                Heading("笔记")
                EditField(label: "笔记", prompt: "写点什么…", long: true, value: item.notes) { text in m.edit(item.id) { $0.notes = text } }
                    .padding(12).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
                row("分类") { EditField(label: "分类", prompt: "用分号分隔，子分类写成 A/B", value: item.collections.joined(separator: "; ")) { text in m.edit(item.id) { $0.collections = split(text, ";") } } }
                row("标签") { EditField(label: "标签", prompt: "用逗号分隔", value: item.tags.joined(separator: ", ")) { text in m.edit(item.id) { $0.tags = split(text, ",") } } }
            }
        }
    }

    /// Only for putting right what an import got wrong or left out.
    private var details: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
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
        field(label, path, prompt: "").padding(.horizontal, 8).padding(.vertical, 5).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func field(_ label: String, _ path: WritableKeyPath<Item, String>, prompt: String? = nil) -> some View {
        EditField(label: label, prompt: prompt ?? label, value: item[keyPath: path]) { text in m.edit(item.id) { $0[keyPath: path] = text } }
    }

    private func split(_ text: String, _ separator: Character) -> [String] {
        text.split(separator: separator).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

struct PublishedCard: View {
    @EnvironmentObject var m: AppModel
    let item: Item

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if let p = item.published {
                    Label(p.label, systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
                    Text(p.venue).font(.callout)
                    HStack(spacing: 4) {
                        Text("依据：\(p.source)")
                        if let url = URL(string: p.url), url.scheme == "https" { Link("查看", destination: url) }
                    }.font(.caption).foregroundStyle(.secondary)
                } else if let date = m.checked[item.id] {
                    Text("没有查到录用记录").font(.headline)
                    Text("\(date.formatted(.dateTime.month().day())) 核对过。刚录用的文章，各网站可能还没更新。").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("还没核对是否录用").font(.headline)
                }
            }
            Spacer(minLength: 0)
            Button(m.checked[item.id] == nil ? "核对" : "重新核对") { m.checkPublished([item]) }.controlSize(.small).disabled(m.status != nil)
        }
        .padding(12).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

final class Draft: ObservableObject { @Published var text = "" }

/// Saves on every keystroke but keeps showing what was typed, so "a; " is not tidied away mid-word.
struct EditField: View {
    let label: String
    var prompt = ""
    var long = false
    let value: String
    let commit: (String) -> Void
    @StateObject private var draft = Draft()
    @FocusState private var focused: Bool

    var body: some View {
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
            } else { TextField(label, text: $draft.text, prompt: Text(prompt), axis: .vertical).textFieldStyle(.plain) }
        }
        .focused($focused)
        .onAppear { draft.text = value }
        .onChange(of: value) { if !focused { draft.text = value } }
        .onChange(of: focused) { if !focused { draft.text = value } }
        .onChange(of: draft.text) { if focused { commit(draft.text) } }
    }
}

// MARK: online search

struct SearchList: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                BarField(prompt: "关键词、arXiv 编号或 DOI，按回车检索", text: $m.query).onSubmit { m.search() }
                Picker("来源", selection: $m.source) { ForEach(Source.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).frame(maxWidth: .infinity, alignment: .leading).labelsHidden()
            }.padding(.horizontal, 16).padding(.vertical, 12)
            List(selection: $m.hitID) {
                ForEach(m.hits) { hit in
                    PaperRow(item: hit.item) { if m.library.existing(hit.item) != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("已在库中").accessibilityLabel("已在库中") } }
                }
                if m.hits.count < m.total, !m.hits.isEmpty { Button("加载更多（\(m.hits.count)/\(m.total)）") { m.search(more: true) }.buttonStyle(.link).disabled(m.status != nil).frame(maxWidth: .infinity).padding(.vertical, 8) }
            }
            .padding(.horizontal, 6)
            .overlay { if m.hits.isEmpty, m.status == nil { ContentUnavailableView("检索 arXiv 和 IEEE", systemImage: "globe", description: Text("找到后可以直接导入文献库")) } }
        }
    }
}

struct HitDetail: View {
    @EnvironmentObject var m: AppModel
    let hit: Hit

    var body: some View {
        ReadingPage {
            VStack(alignment: .leading, spacing: 10) {
                Text(hit.item.title).font(.title.weight(.semibold))
                Text(hit.item.creators.map(\.full).joined(separator: "; ")).foregroundStyle(.secondary)
                Text([hit.item.venue, hit.item.date, hit.item.doi, hit.item.arxiv].filter { !$0.isEmpty }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if m.library.existing(hit.item) != nil { Label("已在库中", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else { Button(hit.pdf == nil ? "导入条目" : "导入条目和 PDF", systemImage: "square.and.arrow.down") { m.add(hit) }.buttonStyle(.borderedProminent).disabled(m.status != nil) }
                    WebLink(item: hit.item)
                    TranslateButton(item: hit.item)
                }.controlSize(.large).padding(.top, 6)
                if hit.pdf == nil { Text("IEEE 的 PDF 需要你自己的订阅权限：在网页下载后，把文件拖到条目的“PDF”页。").font(.caption).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 8) {
                Heading("摘要")
                Text(hit.item.abstract.isEmpty ? "这条记录没有提供摘要。" : hit.item.abstract).lineSpacing(4).foregroundStyle(hit.item.abstract.isEmpty ? .secondary : .primary)
            }
        }.textSelection(.enabled)
    }
}

struct SettingsView: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("davServer") private var server = ""
    @AppStorage("davUser") private var user = ""
    @StateObject private var password = Draft()

    var body: some View {
        Form {
            Section {
                TextField("WebDAV 地址", text: $server, prompt: Text("https://dav.example.com/dav/"))
                TextField("用户名", text: $user)
                SecureField("密码", text: $password.text, prompt: Text("留空表示不修改"))
                LabeledContent("") {
                    Button("保存密码并同步") {
                        m.attempt {
                            if !password.text.isEmpty { try Keychain.write(password.text); password.text = "" }
                            dismiss()  // progress and results show in the main window
                            m.syncNow()
                        }
                    }.disabled(server.isEmpty || m.status != nil)
                }
            } header: { Text("同步") } footer: {
                Text("可以和 Zotero 用同一个服务器。Zotero 会自动在地址后加 /zotero，这里需要自己写全。PaperLite 只使用这个地址下的 paperlite 文件夹。密码保存在系统钥匙串。")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                LabeledContent("从 Zotero 导入") { Button("导入…") { dismiss(); m.importFromZotero() }.disabled(m.status != nil) }
            } header: { Text("导入") } footer: {
                Text("导入条目、分类、标签、笔记、PDF 和批注。只读取 Zotero 的数据，不会改动它；已经导入过的条目不会覆盖。")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.formStyle(.grouped).frame(width: 480).fixedSize(horizontal: false, vertical: true)
    }
}
