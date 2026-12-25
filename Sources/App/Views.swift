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
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加 PDF…") { pickPDFs { m.addPDFs($0) } }.keyboardShortcut("o")
                Button("从 Zotero 导入…") { m.importFromZotero() }
                Button("导出 BibTeX…") { m.exportBibTeX() }.keyboardShortcut("e")
                Divider()
                Button("WebDAV 同步") { m.syncNow() }.keyboardShortcut("s")
            }
            CommandMenu("阅读") {
                Button("高亮所选") { m.pdf.highlight() }.keyboardShortcut("h", modifiers: [.command, .shift])
                Button("移除所选高亮") { m.pdf.removeHighlight() }
                Button("翻译所选或本页") { m.translate(m.pdf.textToTranslate) }.keyboardShortcut("t", modifiers: [.command, .shift])
            }
        }
        Settings { SettingsView().environmentObject(m) }
    }
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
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
        NavigationSplitView {
            List(selection: $m.place) {
                Label("全部文献", systemImage: "books.vertical").tag(Place.all)
                Label("在线检索", systemImage: "magnifyingglass").tag(Place.search)
                Section("分类") {
                    ForEach(m.collections, id: \.self) { path in
                        let parts = path.components(separatedBy: "/")
                        Label(parts.last!, systemImage: "folder").padding(.leading, CGFloat(parts.count - 1) * 14).tag(Place.collection(path))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 210)
        } content: {
            Group { if m.place == .search { SearchList() } else { ItemList() } }
                .navigationSplitViewColumnWidth(min: 320, ideal: 480)
        } detail: {
            Group {
                if m.place == .search {
                    if let hit = m.hit { HitDetail(hit: hit) } else { ContentUnavailableView("选择一条检索结果", systemImage: "doc.text") }
                } else if let item = m.current {
                    ItemDetail(item: item)
                } else {
                    ContentUnavailableView(m.selection.count > 1 ? "已选 \(m.selection.count) 篇" : "选择一篇文献", systemImage: "doc.text")
                }
            }
            .translationPresentation(isPresented: $m.translating, text: m.translationText)
        }
        .toolbar {
            if let status = m.status {
                HStack { ProgressView().controlSize(.small); Text(status).font(.callout).monospacedDigit() }.padding(.horizontal, 8)
            }
            Button("同步", systemImage: "arrow.triangle.2.circlepath") { m.syncNow() }.disabled(m.status != nil).help("WebDAV 同步（⌘S）")
        }
        .alert("PaperLite", isPresented: Binding(get: { m.message != nil }, set: { if !$0 { m.message = nil } })) {} message: { Text(m.message ?? "") }
        .alert("确认大量删除？", isPresented: Binding(get: { m.manyDeletions != nil }, set: { if !$0 { m.manyDeletions = nil } })) {
            Button("继续并删除", role: .destructive) { m.syncNow(allowManyDeletions: true) }
            Button("取消", role: .cancel) {}
        } message: { Text("\(m.manyDeletions?.errorDescription ?? "")\n如果你没有主动删过这么多文献，请取消，并检查 WebDAV 地址。") }
        .confirmationDialog("删除所选的 \(m.selection.count) 篇文献？", isPresented: $m.confirmDelete) {
            Button("移到废纸篓", role: .destructive) { m.deleteSelected() }
        } message: { Text("PDF 会一起移到废纸篓，下次同步时也会从 WebDAV 删除。") }
    }
}

struct ItemList: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        Table(m.rows, selection: $m.selection, sortOrder: $m.order) {
            TableColumn("标题", value: \.title) { item in
                HStack(spacing: 5) {
                    Image(systemName: item.files.isEmpty ? "doc" : "doc.richtext.fill")
                        .foregroundStyle(item.files.isEmpty ? .tertiary : .secondary)
                        .accessibilityLabel(item.files.isEmpty ? "没有 PDF" : "有 PDF")
                    Text(item.title)
                }.help(item.title)
            }.width(min: 160, ideal: 270)
            TableColumn("作者", value: \.authors).width(min: 60, ideal: 110)
            TableColumn("年份", value: \.year).width(44)
            TableColumn("添加时间", value: \.added) { Text($0.added, format: .dateTime.year().month().day()) }.width(min: 60, ideal: 90)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if !ids.isEmpty {
                Button("复制 BibTeX") { m.selection = ids; m.copyBibTeX() }
                Button("删除…", role: .destructive) { m.selection = ids; m.confirmDelete = true }
            }
        } primaryAction: { ids in m.selection = ids; m.tab = .pdf }
        .onDeleteCommand { if !m.selection.isEmpty { m.confirmDelete = true } }
        .searchable(text: $m.filter, prompt: "搜索标题、作者、摘要、标签、笔记")
        .dropDestination(for: URL.self) { urls, _ in m.addPDFs(urls); return true }
        .overlay {
            if m.library.items.isEmpty {
                ContentUnavailableView {
                    Label("文献库是空的", systemImage: "books.vertical")
                } description: { Text("拖入 PDF，或从下面开始") } actions: {
                    Button("从 Zotero 导入") { m.importFromZotero() }
                    Button("在线检索") { m.place = .search }
                }
            } else if m.rows.isEmpty { ContentUnavailableView.search }
        }
    }
}

struct SearchList: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("来源", selection: $m.source) { ForEach(Source.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).fixedSize().labelsHidden()
                TextField("关键词、arXiv 编号或 DOI", text: $m.query).textFieldStyle(.roundedBorder).onSubmit { m.search() }
                Button("检索") { m.search() }.disabled(m.status != nil)
            }.padding(10)
            Divider()
            List(selection: $m.hitID) {
                ForEach(m.hits) { hit in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(hit.item.title).fontWeight(.medium)
                            Spacer()
                            if m.library.existing(hit.item) != nil { Text("已在库中").font(.caption).foregroundStyle(.green) }
                        }
                        Text("\(hit.item.authors) · \(hit.item.year) · \(hit.item.venue)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }.padding(.vertical, 3)
                }
                if m.hits.count < m.total, !m.hits.isEmpty { Button("加载更多（\(m.hits.count)/\(m.total)）") { m.search(more: true) }.disabled(m.status != nil) }
            }
        }
    }
}

struct HitDetail: View {
    @EnvironmentObject var m: AppModel
    let hit: Hit

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(hit.item.title).font(.title2.bold())
                Text(hit.item.creators.map(\.full).joined(separator: ", ")).foregroundStyle(.secondary)
                Text([hit.item.venue, hit.item.date, hit.item.doi, hit.item.arxiv].filter { !$0.isEmpty }.joined(separator: " · ")).font(.callout)
                HStack {
                    if m.library.existing(hit.item) != nil { Label("已在库中", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else { Button(hit.pdf == nil ? "导入条目" : "导入条目和 PDF") { m.add(hit) }.buttonStyle(.borderedProminent).disabled(m.status != nil) }
                    WebLink(item: hit.item)
                    Button("翻译", systemImage: "translate") { m.translate([hit.item.title, hit.item.abstract].filter { !$0.isEmpty }.joined(separator: "\n\n")) }
                }
                if hit.pdf == nil { Text("IEEE 的 PDF 需要你自己的订阅权限：在网页下载后，把文件拖到条目的“PDF”页。").font(.caption).foregroundStyle(.secondary) }
                Text(hit.item.abstract.isEmpty ? "这条记录没有提供摘要。" : hit.item.abstract).foregroundStyle(hit.item.abstract.isEmpty ? .secondary : .primary)
            }
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
    }
}

struct WebLink: View {
    let item: Item
    var body: some View {
        // Entries can come from a server, so only ordinary web links are opened.
        if let url = URL(string: item.url.isEmpty && !item.doi.isEmpty ? "https://doi.org/\(item.doi)" : item.url), ["http", "https"].contains(url.scheme?.lowercased()) {
            Link("打开网页", destination: url)
        }
    }
}

struct ItemDetail: View {
    @EnvironmentObject var m: AppModel
    let item: Item

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("视图", selection: $m.tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).fixedSize().labelsHidden()
                Spacer()
                if m.tab == .pdf, m.pdf.file != nil { PDFTools(pdf: m.pdf, item: item).labelStyle(.iconOnly) }
            }.padding(8)
            Divider()
            if m.tab == .info { InfoForm(item: item).id(item.id) }
            else if m.pdf.file != nil { PDFPane(session: m.pdf) }
            else {
                ContentUnavailableView {
                    Label("没有 PDF", systemImage: "doc.badge.plus")
                } description: { Text("把 PDF 拖到这里") } actions: { Button("选择文件…") { pickPDFs { m.addPDFs($0, to: item.id) } } }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in m.addPDFs(urls, to: item.id); return true }
    }
}

struct PDFTools: View {
    @EnvironmentObject var m: AppModel
    @ObservedObject var pdf: PDFSession
    let item: Item

    var body: some View {
        if item.files.count > 1 {
            Menu(pdf.file?.name ?? "") { ForEach(item.files) { f in Button(f.name) { pdf.show(f) } } }.frame(maxWidth: 160)
        }
        TextField("查找", text: $pdf.query).textFieldStyle(.roundedBorder).frame(width: 130).onSubmit { pdf.findNext() }
        Button("缩小", systemImage: "minus.magnifyingglass") { pdf.view.zoomOut(nil) }
        Button("放大", systemImage: "plus.magnifyingglass") { pdf.view.zoomIn(nil) }
        Button("高亮", systemImage: "highlighter") { pdf.highlight() }.help("高亮所选文字（⇧⌘H）")
        Button("移除高亮", systemImage: "eraser") { pdf.removeHighlight() }.help("移除所选文字上的高亮")
        Button("翻译", systemImage: "translate") { m.translate(pdf.textToTranslate) }.help("翻译所选文字，没有选中时翻译本页（⇧⌘T）")
    }
}

struct InfoForm: View {
    @EnvironmentObject var m: AppModel
    let item: Item

    var body: some View {
        Form {
            field("标题", \.title)
            EditField(label: "作者", prompt: "用分号分隔", value: item.creators.map(\.full).joined(separator: "; ")) { text in
                m.edit(item.id) { $0.creators = split(text, ";").map(Creator.init(full:)) }
            }
            field("日期", \.date)
            field("期刊或会议", \.venue)
            field("卷", \.volume)
            field("期", \.issue)
            field("页码", \.pages)
            field("DOI", \.doi)
            field("arXiv", \.arxiv)
            field("网址", \.url)
            EditField(label: "分类", prompt: "用分号分隔，子分类写成 A/B", value: item.collections.joined(separator: "; ")) { text in m.edit(item.id) { $0.collections = split(text, ";") } }
            EditField(label: "标签", prompt: "用逗号分隔", value: item.tags.joined(separator: ", ")) { text in m.edit(item.id) { $0.tags = split(text, ",") } }
            LabeledContent("操作") {
                HStack {
                    WebLink(item: item)
                    Button("复制 BibTeX") { m.copyBibTeX() }
                    Button("翻译标题和摘要") { m.translate([item.title, item.abstract].filter { !$0.isEmpty }.joined(separator: "\n\n")) }
                }
            }
            Section("摘要") { EditField(label: "摘要", long: true, value: item.abstract) { text in m.edit(item.id) { $0.abstract = text } } }
            Section("笔记") { EditField(label: "笔记", long: true, value: item.notes) { text in m.edit(item.id) { $0.notes = text } } }
        }.formStyle(.grouped)
    }

    private func field(_ label: String, _ path: WritableKeyPath<Item, String>) -> some View {
        EditField(label: label, value: item[keyPath: path]) { text in m.edit(item.id) { $0[keyPath: path] = text } }
    }

    private func split(_ text: String, _ separator: Character) -> [String] {
        text.split(separator: separator).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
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
            if long { TextEditor(text: $draft.text).frame(minHeight: 120).accessibilityLabel(label) }
            else { TextField(label, text: $draft.text, prompt: Text(prompt), axis: .vertical) }
        }
        .focused($focused)
        .onAppear { draft.text = value }
        .onChange(of: value) { if !focused { draft.text = value } }
        .onChange(of: focused) { if !focused { draft.text = value } }
        .onChange(of: draft.text) { if focused { commit(draft.text) } }
    }
}

struct SettingsView: View {
    @EnvironmentObject var m: AppModel
    @AppStorage("davServer") private var server = ""
    @AppStorage("davUser") private var user = ""
    @StateObject private var password = Draft()

    var body: some View {
        Form {
            TextField("WebDAV 地址", text: $server, prompt: Text("https://dav.example.com/dav/"))
            TextField("用户名", text: $user)
            SecureField("密码", text: $password.text, prompt: Text("留空表示不修改"))
            Text("可以填 Zotero 用的同一个地址。PaperLite 只使用其中的 paperlite 文件夹，不会碰 zotero 文件夹。密码保存在系统钥匙串。").font(.caption).foregroundStyle(.secondary)
            Button("保存密码并同步") {
                m.attempt {
                    if !password.text.isEmpty { try Keychain.write(password.text); password.text = "" }
                    m.syncNow()
                }
            }.disabled(server.isEmpty || m.status != nil)
        }.formStyle(.grouped).frame(width: 460)
    }
}
