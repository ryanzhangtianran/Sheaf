// Self-checks. Run through test.sh, which supplies the WebDAV server.
@testable import Core
import AppKit
import Foundation
import PDFKit

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1 }
    print(ok ? "  ok   \(what)" : "  FAIL \(what) (line \(line))")
}
let fm = FileManager.default
let work = fm.temporaryDirectory.appendingPathComponent("paperlite-check-\(newID())")

@MainActor func library(_ name: String) throws -> Library {
    let l = try Library(root: work.appendingPathComponent(name))
    let bin = work.appendingPathComponent("\(name)-trash")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    l.trash = { try fm.moveItem(at: $0, to: bin.appendingPathComponent(newID())) }
    return l
}

func makePDF(_ text: String) throws -> URL {
    let url = work.appendingPathComponent("\(newID()).pdf")
    var box = CGRect(x: 0, y: 0, width: 300, height: 200)
    let c = CGContext(url as CFURL, mediaBox: &box, nil)!
    c.beginPDFPage(nil)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 20)])), c)
    c.endPDFPage()
    c.closePDF()
    return url
}

@MainActor func core() throws {
    expect(Layout.isValid("items/AB12.json") && !Layout.isValid("items/../x.json") && !Layout.isValid("files/a/b.pdf"), "server names cannot leave the library")
    expect(arxivID("https://arxiv.org/abs/2407.01812v3") == "2407.01812", "arXiv id from a link")
    expect(arxivID("arXiv:cond-mat/0207270") == "cond-mat/0207270", "old arXiv id")
    expect(arxivID("pages 2407.01812") == nil, "plain number is not an arXiv id")
    expect(plainText("<p>a &lt; b</p><p>c &amp;lt;</p>") == "a < b\nc &lt;", "note HTML to text")
    expect(unwrapped("diffu-\nsion mod\nels") == "diffusion mod els", "PDF lines are joined")
    expect(arxivURL("diffusion policy", start: 0).query!.contains("all:diffusion%20AND%20all:policy"), "arXiv keyword query")
    expect(arxivURL("2407.01812", start: 0).query!.contains("id_list=2407.01812"), "arXiv id query")
    expect(arxivURL("au:chi AND ti:policy", start: 0).query!.contains("au:chi"), "arXiv field query")
    expect(ieeeURL("R&D robots", start: 25).query!.contains("R%26D"), "ampersand is escaped in a query")

    var item = Item()
    item.title = "Q&A: $x_1$ at 5% cost"
    item.creators = [Creator(full: "José García")]
    item.date = "2024-05"
    item.pages = "1-9"
    let bib = bibtex([item, item])
    expect(bib.contains(#"{Q\&A: $x_1$ at 5\% cost}"#), "BibTeX escapes text, not math")
    expect(bib.contains("@article{garcia2024qa,") && bib.contains("@article{garcia2024qa2,"), "BibTeX keys are unique ASCII")
    expect(bib.contains("pages = {1--9}"), "BibTeX page range")

    let says = { (note: String) in acceptance(in: note).map { "\($0.abbr) \($0.year)" } }
    expect(says("Accepted for oral presentation at AAAI-27 (Main Track). 23 pages") == "AAAI 2027" && says("Accepted at ICLR2026") == "ICLR 2026"
        && says("Published in Intelligent Robots and Systems (IROS) 2026. Code: x") == "IROS 2026" && says("the 2024 IEEE International Conference on Robotics and Automation (ICRA)") == "ICRA 2024"
        && says("International Conference on Machine Learning 2026") == "ICML 2026" && says("ICRA 2025 accepted paper. Main Paper 7 pages") == "ICRA 2025", "acceptance is read from authors' notes")
    expect(["Submitted to CoRL 2024", "NeurIPS 2026 Workshop: Post-Training", "Extended version of our CVPR 2024 paper", "ICRA 10 pages", "24 pages, 14 figures", "MIRACL 2025"].allSatisfy { says($0) == nil }, "other notes are not taken for acceptance")
    expect(publication(dblp: "conf/iclr/WangZZCZLCPSH26")?.label == "ICLR 2026" && publication(dblp: "conf/corl/LongCWZ024")?.label == "CoRL 2024" && publication(dblp: "journals/corr/abs-2502-01143") == nil, "DBLP keys give venue and year, preprints do not count")
    func forum(_ venue: String, _ id: String, title: String = "A {B}: c") throws -> String? {
        try parseOpenReview(JSONSerialization.data(withJSONObject: ["notes": [["id": "x", "content": ["title": ["value": title], "venue": ["value": venue], "venueid": ["value": id]]]]]), title: "A B: C")?.label
    }
    expect(try forum("ICLR 2026 Poster", "ICLR.cc/2026/Conference") == "ICLR 2026" && forum("CoRL 2024", "robot-learning.org/CoRL/2024/Conference") == "CoRL 2024"
        && forum("Robotics: Science and Systems 2023", "dblp.org/conf/RSS/2023") == "RSS 2023" && forum("NeurIPS 2025 Datasets and Benchmarks Track poster", "NeurIPS.cc/2025/Datasets_and_Benchmarks_Track") == "NeurIPS 2025"
        && forum("ECCV (42) 2026", "OpenReview.net/Public_Article") == "ECCV 2026", "OpenReview acceptances")
    expect(try forum("ICLR 2027 Conference Submission", "ICLR.cc/2027/Conference/Submission") == nil && forum("Submitted to ICLR 2024", "ICLR.cc/2024/Conference") == nil && forum("ICLR 2025 Conference Rejected Submission", "ICLR.cc/2025/Conference/Rejected_Submission") == nil
        && forum("DM 2024", "roboticsfoundation.org/RSS/2024/Workshop/DM") == nil && forum("CoRR 2025", "dblp.org/journals/CORR/2025") == nil && forum("CoRR 2026", "OpenReview.net/Public_Article") == nil && forum("CoRL 2026 LBR", "robot-learning.org/CoRL/2026/Late_Breaking_Results") == nil && forum("ICLR 2026 Poster", "ICLR.cc/2026/Conference", title: "Another paper") == nil, "submissions, rejections, workshops and other papers do not count")

    var preprint = item
    (preprint.type, preprint.venue, preprint.arxiv, preprint.doi) = ("preprint", "arXiv", "2407.00001", "10.48550/arXiv.2407.00001")
    preprint.published = Publication(venue: "International Conference on Learning Representations", year: "2025", source: "OpenReview")
    let formal = bibtex([preprint]), original = bibtex([preprint], preprint: true)
    expect(formal.hasPrefix("@inproceedings{garcia2025qa,") && formal.contains("booktitle = {International Conference on Learning Representations}") && !formal.lowercased().contains("arxiv"), "BibTeX cites the formal publication")
    expect(original.hasPrefix("@misc{garcia2024qa,") && original.contains("eprint = {2407.00001}"), "BibTeX can still cite the preprint")

    let l = try library("core")
    try l.save(item)
    try l.attach(try makePDF("hello"), name: "x.pdf", to: item.id)
    try Data("{broken".utf8).write(to: l.url("items/BAD1.json"))
    try l.reload()
    expect(l.items[item.id]?.files.count == 1 && l.unreadable == ["BAD1.json"], "reload keeps items and reports a broken file")
    expect((try? l.attach(l.url("items/BAD1.json"), name: "no.pdf", to: item.id)) == nil, "a non-PDF is refused")
    try l.delete(l.items[item.id]!)
    expect(try l.items.isEmpty && fm.contentsOfDirectory(atPath: l.url("files").path).isEmpty, "delete moves the entry and its PDF")
}

@MainActor func webdav(_ server: String, _ user: String, _ password: String, _ folder: URL) async throws {
    let dav = try WebDAV(server: server, user: user, password: password)
    let a = try library("a"), b = try library("b")
    let none = SyncReport()
    /// Apache's tags only change once per second for files of equal size.
    func tick() async throws { try await Task.sleep(for: .seconds(1.1)) }

    var ids: [String] = []
    for n in 1...8 {
        var i = Item()
        i.title = "论文 \(n)"
        try a.save(i)
        ids.append(i.id)
    }
    try a.attach(try makePDF("first"), name: "中文 名.pdf", to: ids[0])
    let pdf = a.items[ids[0]]!.files[0]

    do { _ = try await sync(a, with: try WebDAV(server: server, user: user, password: "wrong")); expect(false, "wrong password") }
    catch { expect(error.localizedDescription.contains("401"), "wrong password is reported") }

    var r = try await sync(a, with: dav)
    expect(r.uploaded == 9 && r.conflicts == 0, "first device uploads everything: \(r)")
    r = try await sync(b, with: dav)
    expect(r.downloaded == 9 && a.items == b.items, "second device gets the same library")
    expect(try Layout.sha(a.url(pdf)) == Layout.sha(b.url(pdf)), "PDF arrives intact")
    let ra = try await sync(a, with: dav), rb = try await sync(b, with: dav)
    expect(ra == none && rb == none, "nothing to do the second time")

    func edit(_ l: Library, _ n: Int, _ title: String) throws { var i = l.items[ids[n]]!; i.title = title; try l.save(i) }
    try await tick()
    try edit(b, 1, "B 改的标题")
    let doc = PDFDocument(url: b.url(pdf))!
    doc.page(at: 0)!.addAnnotation(PDFAnnotation(bounds: CGRect(x: 0, y: 0, width: 50, height: 20), forType: .highlight, withProperties: nil))
    try writePDF(doc, to: b.url(pdf))
    r = try await sync(b, with: dav)
    expect(r.uploaded == 2, "an edit and a highlight upload")
    r = try await sync(a, with: dav)
    expect(r.downloaded == 2 && a.items[ids[1]]!.title == "B 改的标题", "the other device receives the edit")
    expect(PDFDocument(url: a.url(pdf))!.page(at: 0)!.annotations.count == 1, "and the highlight")

    try await tick()
    try edit(a, 2, "A 版本"); try edit(b, 2, "B 版本")
    _ = try await sync(a, with: dav)
    r = try await sync(b, with: dav)
    let kept = try fm.contentsOfDirectory(at: b.url("conflicts"), includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }
    expect(r.conflicts == 1 && b.items[ids[2]]!.title == "A 版本" && kept.count == 1 && kept[0].contains("B 版本"), "a conflict keeps both versions")
    r = try await sync(b, with: dav)
    expect(r == none, "a conflict is settled once")

    try a.delete(a.items[ids[3]]!)
    r = try await sync(a, with: dav)
    expect(r.deletedOnServer == 1, "a deletion reaches the server")
    r = try await sync(b, with: dav)
    expect(r.movedToTrash == 1 && b.items[ids[3]] == nil, "and the other device's trash")

    try a.delete(a.items[ids[4]]!); try edit(b, 4, "还在改")
    _ = try await sync(b, with: dav)
    r = try await sync(a, with: dav)
    expect(a.items[ids[4]]?.title == "还在改", "an edit beats a deletion")

    try await tick()
    try edit(b, 5, "新")
    _ = try await sync(b, with: dav)
    a.hasUnsavedEdits = { _ in true }
    r = try await sync(a, with: dav)
    expect(r.skipped == 1 && a.items[ids[5]]!.title != "新", "a file being edited is not replaced")
    a.hasUnsavedEdits = { _ in false }
    r = try await sync(a, with: dav)
    expect(r.downloaded == 1 && a.items[ids[5]]!.title == "新", "it arrives at the next sync")

    try await tick()
    let path = "items/\(ids[6]).json"
    let stale = try await dav.tag(path)!
    try edit(b, 6, "并发修改")
    _ = try await sync(b, with: dav)
    try await Task.sleep(for: .seconds(1.2))  // Apache's tags are weak for one second
    let refused = try await dav.upload(a.url(path), to: path, replacing: stale.replacingOccurrences(of: "W/", with: ""))
    expect(refused == nil, "an outdated upload is refused by the server")

    try await tick()
    try Data("{half".utf8).write(to: folder.appendingPathComponent("paperlite/\(path)"))
    let before = a.items[ids[6]]
    r = try await sync(a, with: dav)
    expect(r.skipped == 1 && a.items[ids[6]] == before, "a damaged server file does not replace a good one")

    for f in Layout.folders { for n in try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("paperlite/\(f)").path) { try fm.removeItem(at: folder.appendingPathComponent("paperlite/\(f)/\(n)")) } }
    let count = b.items.count
    do { _ = try await sync(b, with: dav); expect(false, "mass deletion") }
    catch { expect(error is ManyDeletions && b.items.count == count, "an emptied server does not empty the library") }

    // Several files travel at once, so stop a sync midway and check that the next one finishes the job.
    let c = try library("c"), d = try library("d")
    for n in 1...40 { var i = Item(); i.title = "并行 \(n)"; try c.save(i); if n <= 10 { try c.attach(try makePDF("\(n)"), name: "\(n).pdf", to: i.id) } }
    var stop: Task<SyncReport, Error>?
    stop = Task { try await sync(c, with: dav) { if $0.contains(" 15/") { stop?.cancel() } } }
    do { _ = try await stop!.value; expect(false, "a cancelled sync stops") } catch { expect(true, "a cancelled sync stops") }
    let arrived = try Layout.folders.flatMap { try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("paperlite/\($0)").path) }.filter { !$0.hasPrefix(".") }.count
    r = try await sync(c, with: dav)
    expect(arrived >= 15 && arrived < 50 && r.conflicts == 0 && r.skipped == 0, "the next sync picks up after \(arrived) of 50: \(r)")
    r = try await sync(d, with: dav)
    expect(r.downloaded == 50 && d.items == c.items, "another device then gets everything")
}

@MainActor func zotero(_ folder: URL) throws {
    let l = try library("zotero")
    let start = Date()
    let r = try importZotero(from: folder, into: l.root)
    try l.reload()
    print("  \(r.items) items, \(r.pdfs) PDFs, \(r.annotations) annotations, \(r.problems.count) notices, \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
    for (text, n) in Dictionary(grouping: r.problems, by: { $0.components(separatedBy: "：")[0] }).mapValues(\.count) { print("  notice: \(text) x\(n)") }
    expect(r.items > 0 && l.items.count == r.items && l.unreadable.isEmpty, "every imported entry reads back")
    let files = l.items.values.flatMap(\.files)
    expect(files.count == r.pdfs && files.allSatisfy { Layout.isPDF(l.url($0)) }, "every PDF is there")
    let again = try importZotero(from: folder, into: l.root)
    expect(again.items == 0 && again.skippedExisting == r.items, "importing again changes nothing")
    let withArxiv = l.items.values.filter { !$0.arxiv.isEmpty }.count
    print("  \(withArxiv) with arXiv id, \(l.items.values.filter { $0.title.isEmpty }.count) without title, \(Set(l.items.values.flatMap(\.collections)).count) collections in use")
}

func live() async throws {
    let a = try await Search.shared.run(.arxiv, "diffusion policy")
    expect(a.hits.count == Search.pageSize && a.total > 100 && a.hits.allSatisfy { !$0.item.title.isEmpty && !$0.item.creators.isEmpty && $0.pdf != nil }, "arXiv keyword search (\(a.total))")
    let one = try await Search.shared.run(.arxiv, "2407.01812")
    expect(one.hits.first?.item.title == "Equivariant Diffusion Policy", "arXiv lookup by id")
    let i = try await Search.shared.run(.ieee, "diffusion policy robot manipulation")
    expect(i.hits.count == Search.pageSize && i.hits.allSatisfy { $0.item.doi.hasPrefix("10.") && !$0.item.year.isEmpty }, "IEEE keyword search (\(i.total))")
    let d = try await Search.shared.run(.ieee, "10.1109/LRA.2023.3330663")
    expect(d.hits.first?.item.title.contains("Diffusion Co-Policy") == true, "IEEE lookup by DOI")
    let pdf = try await Search.shared.downloadPDF(one.hits[0].pdf!)
    expect((PDFDocument(url: pdf)?.pageCount ?? 0) > 5, "arXiv PDF downloads")
    try? FileManager.default.removeItem(at: pdf)
}

@MainActor func published() async throws {
    func paper(_ arxiv: String, _ title: String) -> Item { var i = Item(); (i.type, i.arxiv, i.title) = ("preprint", arxiv, title); return i }
    let papers = [paper("2503.11651", "VGGT: Visual Geometry Grounded Transformer"), paper("2410.24164", "π0: A Vision-Language-Action Flow Model for General Robot Control"),
                  paper("2406.09246", "OpenVLA: An Open-Source Vision-Language-Action Model"), paper("2511.13720", "Back to Basics: Let Denoising Generative Models Denoise")]
    var found: [String: Publication?] = [:]
    do { try await Search.shared.publications(of: papers) { found.merge($0) { $1 } } } catch { print("  note \(error.localizedDescription)") }
    let labels = papers.map { found[$0.id].flatMap { $0 }?.label ?? "-" }
    expect(labels[0] == "CVPR 2025" && labels[1] == "RSS 2025" && labels[2] == "CoRL 2024", "online check finds formal publications (\(labels.joined(separator: ", ")))")
    let vggt = found[papers[0].id].flatMap { $0 }
    expect(vggt?.pages == "5294-5306" && vggt?.doi.isEmpty == false, "with DOI and pages from Crossref")
}

try fm.createDirectory(at: work, withIntermediateDirectories: true)
let args = CommandLine.arguments
do {
    switch args.dropFirst().first {
    case "core": try core()
    case "webdav": try await webdav(args[2], args[3], args[4], URL(fileURLWithPath: args[5]))
    case "zotero": try zotero(URL(fileURLWithPath: args[2]))
    case "live": try await live()
    case "published": try await published()
    default: print("usage: Check core | webdav URL USER PASSWORD FOLDER | zotero FOLDER | live | published"); failures = 1
    }
} catch { print("  FAIL threw: \(error)"); failures += 1 }
try? fm.removeItem(at: work)
exit(failures == 0 ? 0 : 1)
