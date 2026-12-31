// Self-checks. Run through test.sh, which supplies the WebDAV server.
@testable import Core
import AppKit
import Foundation
import Network
import PDFKit
import SQLite3
import SwiftUI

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

/// One line with a formula, "A sample zₜ = 1 is e.g. fine.", in the font LaTeX has for them.
func makeFormula(and more: String = "") -> PDFDocument {
    let widths = Array(repeating: "500", count: 95).joined(separator: " ")
    let draw = "BT /T 10 Tf 20 100 Td (A sample ) Tj /M 10 Tf (z) Tj /M 7 Tf -1.5 Ts (t) Tj 0 Ts /T 10 Tf [( = 1 is e.g.) -500 (fine.)] TJ ET" + more
    func font(_ name: String) -> String { "<</Type/Font/Subtype/Type1/BaseFont/\(name)/Encoding/WinAnsiEncoding/FirstChar 32/LastChar 126/Widths[\(widths)]/FontDescriptor<</Type/FontDescriptor/FontName/\(name)/Flags 32/FontBBox[0 -200 500 700]/ItalicAngle 0/Ascent 700/Descent -200/CapHeight 700/StemV 80>>>>" }
    let objects = ["<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R]/Count 1>>",
                   "<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 200]/Contents 4 0 R/Resources<</Font<</T \(font("Times-Roman"))/M \(font("CMMI10"))>>>>>>",
                   "<</Length \(draw.count)>>stream\n\(draw)\nendstream"]
    var out = "%PDF-1.4\n", at: [Int] = []
    for (i, object) in objects.enumerated() { at.append(out.count); out += "\(i + 1) 0 obj\n\(object)\nendobj\n" }
    let xref = out.count
    out += "xref\n0 5\n0000000000 65535 f \n" + at.map { String(format: "%010d 00000 n \n", $0) }.joined() + "trailer<</Size 5/Root 1 0 R>>\nstartxref\n\(xref)\n%%EOF"
    return PDFDocument(data: Data(out.utf8))!
}

func makePDF(_ text: String) throws -> URL {
    let url = work.appendingPathComponent("\(newID()).pdf")
    var box = CGRect(x: 0, y: 0, width: 300, height: 200)
    let c = CGContext(url as CFURL, mediaBox: &box, nil)!
    c.beginPDFPage(nil)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont(name: "Helvetica", size: 20)!])), c)
    c.endPDFPage()
    c.closePDF()
    return url
}

@MainActor func core() throws {
    expect(Layout.isValid("items/AB12.json") && !Layout.isValid("items/../x.json") && !Layout.isValid("files/a/b.pdf"), "server names cannot leave the library")
    expect(arxivID("https://arxiv.org/abs/2407.01812v3") == "2407.01812", "arXiv id from a link")
    let stamped = clues(in: try makePDF("arXiv:2407.01812v3 [cs.RO]"), name: "paper.pdf"), other = clues(in: try makePDF("Tiny Robots 10.1109/AB.1."), name: "2401.00001v2.pdf")
    expect(stamped.stamp == "2407.01812" && stamped.arxivIDs == ["2407.01812"], "arXiv's stamp on a page")
    expect(other.stamp == nil && other.arxivIDs == ["2401.00001"] && other.dois == ["10.1109/ab.1"], "arXiv id in a file name, DOI on a page")
    expect(other.mentions("Tiny $\\textit{Robots}$") && !other.mentions("Huge Robots") && !other.mentions(""), "another paper's title is not accepted")
    var hit = Item()
    (hit.title, hit.creators) = ("Tiny Robots", [Creator(full: "Ada Doe"), Creator(full: "Bo Fox")])
    let page = Clues(text: "tinyrobotsadadoe")
    expect(page.isTitled("Tiny robots", as: hit) && !page.isTitled("Tiny robots II", as: hit) && !Clues(text: "tinyrobotscyray").isTitled("Tiny Robots", as: hit), "a title counts only when it is the same and the authors are there")
    expect(other.titles.count == 1 && other.titles[0].hasPrefix("Tiny Robots") && stamped.titles.isEmpty, "the title is the largest text, not the stamp")
    var paper = Item()
    paper.files = [PDFFile(name: "x.pdf")]
    let unknown = paper.isDue(lastChecked: nil)
    paper.creators = [Creator(full: "A B")]
    expect(!unknown && paper.isDue(lastChecked: nil) && paper.isDue(lastChecked: Date(timeIntervalSinceNow: -8 * 86400)) && !paper.isDue(lastChecked: Date()), "a paper is checked once it is known, and again after a week")
    paper.published = Publication(venue: "V", year: "2026", doi: "10.1/x", source: "Crossref")
    expect(!paper.isDue(lastChecked: nil), "but not when it is settled")
    var dropped = Item(), record = Item()
    (dropped.title, dropped.files, dropped.date) = ("2407.01812v3", [PDFFile(name: "2407.01812v3.pdf")], "2020")
    (record.title, record.creators, record.date, record.venue, record.type) = ("Real", [Creator(full: "A B")], "2024", "arXiv", "preprint")
    let isNew = dropped.isUnidentified
    dropped.complete(from: record)
    expect(isNew && !dropped.isUnidentified && dropped.title == "Real" && dropped.venue == "arXiv" && dropped.type == "preprint" && dropped.date == "2020", "an entry is completed, what was typed stays")
    (dropped.title, record.title) = ("Mine", "Other")
    dropped.complete(from: record)
    expect(dropped.title == "Mine", "also a title")
    (dropped.date, dropped.venue, dropped.type) = ("", "", "journalArticle")
    let half = dropped.canBeCompleted
    dropped.complete(from: record)
    expect(half && !dropped.canBeCompleted && dropped.date == "2024" && dropped.type == "preprint", "an entry with only title and authors is completed too")
    (dropped.venue, dropped.arxiv) = ("", "2407.01812")
    expect(dropped.outletLabel == "arXiv 2024", "a preprint without a venue is from arXiv")
    dropped.date = ""
    let noYear = dropped.isUndated
    dropped.published = Publication(venue: "V", year: "2026", source: "DBLP")
    expect(noYear && !dropped.isUndated && dropped.year == "2026", "a paper without a date has the year it was published")
    let atom = #"<feed><entry><id>http://arxiv.org/abs/2606.02800v1</id><title>T</title><author><name>NVIDIA</name></author><author><name>:</name></author><author><name>Jane Doe</name></author></entry></feed>"#
    expect(try parseArxiv(Data(atom.utf8)).hits.first?.item.creators.map(\.full) == ["NVIDIA", "Jane Doe"], "a colon is not an author")
    expect(arxivID("arXiv:cond-mat/0207270") == "cond-mat/0207270", "old arXiv id")
    expect(arxivID("pages 2407.01812") == nil, "plain number is not an arXiv id")
    expect(plainText("<p>a &lt; b</p><p>c &amp;lt;</p>") == "a < b\nc &lt;", "note HTML to text")
    expect(unwrapped("diffu-\nsion mod\nels") == "diffusion mod els", "PDF lines are joined")
    expect(arxivURL("diffusion policy", start: 0).query!.contains("all:diffusion%20AND%20all:policy"), "arXiv keyword query")
    expect(arxivURL("2407.01812", start: 0).query!.contains("id_list=2407.01812"), "arXiv id query")
    expect(arxivURL("au:chi AND ti:policy", start: 0).query!.contains("au:chi"), "arXiv field query")
    expect(ieeeURL("R&D robots", start: 25).query!.contains("R%26D"), "ampersand is escaped in a query")

    expect(spotlightQuery(#" a"b  π₀* "#) == #"kMDItemTextContent == "a\"b*"cdw && kMDItemTextContent == "π0\**"cdw"# && spotlightQuery(" ") == nil, "a search for text in PDFs is quoted")
    expect(pdfs(in: work, containing: "robot") == nil, "a folder that Spotlight does not index is reported")
    expect(try parseOpenAlex(Data(#"{"results":[{"doi":"https://doi.org/10.1109/AB.1","abstract_inverted_index":{"robot":[1,3],"A":[0],"meets":[2]}},{"doi":"https://doi.org/10.1109/x","abstract_inverted_index":null}]}"#.utf8)) == ["10.1109/ab.1": "A robot meets robot"], "an abstract is put back in order")

    var item = Item()
    item.title = "Q&A: $x_1$ at 5% cost"
    item.creators = [Creator(full: "José García")]
    item.date = "2024-05"
    item.pages = "1-9"
    var twin = item
    (twin.id, twin.added) = (newID(), item.added.addingTimeInterval(60))
    let bib = bibtex([item, twin], among: [])
    expect(bib.contains(#"{Q\&A: $x_1$ at 5\% cost}"#), "BibTeX escapes text, not math")
    expect(bib.contains("@article{garcia2024qa,") && bib.contains("@article{garcia2024qa2,"), "BibTeX keys are unique ASCII")
    expect(bib.contains("pages = {1--9}"), "BibTeX page range")
    expect(bibtex([twin, item], among: []).hasPrefix("@article{garcia2024qa2,") && bibtex([twin], among: [item, twin]).hasPrefix("@article{garcia2024qa2,"), "a BibTeX key does not depend on the order or on what else is exported")
    let tex = [#"$π_{0.5}$: a Model"#: "π₀.₅: a Model", #"$\pi_0$ and \pi_{0.7}"#: "π₀ and π₀.₇", #"$π^3$, VGGT-$Ω$"#: "π³, VGGT-Ω", #"$v_t \rightarrow v_{t+1}$"#: "vₜ → vₜ₊₁", #"$x_{\theta}^*$"#: "x_θ*",
               #"\textbf{A \emph{b}} by 5\% \& $\textit{Robot Resume}$"#: "A b by 5% & Robot Resume", #"$\frac{1}{2}$ of $10^{-3}$"#: "1/2 of 10⁻³",
               "from $5 to $10, my_file_1": "from $5 to $10, my_file_1", "snake_case and {braces}": "snake_case and {braces}", #"\unknown{x} $"#: #"\unknown{x} $"#, "": ""]
    for (raw, shown) in tex { expect(readable(raw) == shown, "LaTeX is shown as \(shown.isEmpty ? "(nothing)" : shown)" + (readable(raw) == shown ? "" : ", not \(readable(raw))")) }
    var pi = Item()
    pi.title = "$π_{0.5}$: a $πx$ Model"
    expect(["π0.5", "π₀.₅", "π_{0.5}", "model"].allSatisfy(pi.matches) && !pi.matches("π0.7"), "a title with LaTeX is found by what is shown and by what is stored")
    expect(bibtex([pi], among: []).contains(#"{$\pi_{0.5}$: a $\pi x$ Model}"#), "BibTeX has commands for Greek letters")
    let long = String(repeating: "A robot moves its arm to the cup. ", count: 400)
    let cut = pieces(long)
    expect(cut.count > 1 && cut.allSatisfy { $0.utf8.count <= 4800 && $0.hasSuffix(".") } && cut.joined(separator: " ") + " " == long, "long text is cut between sentences and nothing is lost")
    expect(pieces(String(repeating: "x", count: 9000), limit: 480).joined().count == 9000 && pieces("π₀ is a model.", limit: 480) == ["π₀ is a model."], "text without sentences is not lost either")
    let formula = makeFormula(), all = Passage(formula.page(at: 0)!.selection(for: NSRange(location: 0, length: formula.page(at: 0)!.numberOfCharacters))!)
    expect(all.marked == "A sample {v1} is e.g. fine." && all.formulas.map(\.text) == ["zt = 1"], "a formula is taken out of the text, with what belongs to it: \(all.marked) \(all.formulas.map(\.text))")
    let far = makeFormula(and: " BT /M 10 Tf 1 0 0 1 99999999999999999999 100 Tm (x) Tj ET").page(at: 0)!
    expect(Passage(far.selection(for: NSRange(location: 0, length: far.numberOfCharacters))!).marked.hasPrefix("A sample {v1} is"), "a character far off the page does no harm")
    let turned = makeFormula(), table = PDFDocument(url: try makePDF("On its side"))!.page(at: 0)!
    table.rotation = 90
    turned.insert(table, at: 1)
    expect(Passage(turned.selectionForEntireDocument!).marked == "A sample {v1} is e.g. fine. On its side", "the text of a turned page is translated too")
    let picture = all.pictures(size: 10, limit: 360).first??.image.size ?? .zero
    expect((20...35).contains(picture.width) && (5...12).contains(picture.height), "and cut out of the page: \(picture)")
    func kinds(_ s: String) -> [String]? { all.parts(of: s)?.map { switch $0 { case let .text(t): t; case let .formula(i): "#\(i)" } } }
    expect(kinds("样本｛V1｝很好。") == ["样本 ", "#0", " 很好。"] && kinds("（{v1}）， {v1} ，") == ["（", "#0", "），", "#0", "，"] && kinds("{v1}") == ["", "#0", ""] && kinds("样本很好。") == nil && kinds("{v1}{v2}") == nil, "it goes back into the translation, with spaces around it, unless the service lost it")
    expect(String(decoding: try request("R&D + 5% = π", chinese: false, to: .google).httpBody!, as: UTF8.self) == "q=R%26D%20%2B%205%25%20%3D%20%CF%80", "special characters survive the request")
    expect(try parse(Data(#"[[["甲。","A. ",null],["乙。","B."],[null,null,"jia"]],null,"en"]"#.utf8), from: .google) == "甲。乙。", "Google's sentences are joined")
    expect(try parse(Data(#"{"translation":"甲","base_resp":{}}"#.utf8), from: .volcano) == "甲" && parse(Data(#"[{"translations":[{"text":"乙"}]}]"#.utf8), from: .bing) == "乙", "Volcano and Bing replies are read")
    expect(FreeTranslation.allCases.allSatisfy { s in ["<html>Sorry", "{\"code\":401,\"msg\":\"not login\"}", "[]"].allSatisfy { (try? parse(Data($0.utf8), from: s)) == nil } } && (try? parseChat(Data("{}".utf8))) == nil, "a reply without a translation is an error")
    let entry = Data(#"{"data":{"entries":[{"explain":"n. 政策；策略","entry":"policy"}]}}"#.utf8)
    expect(parseEntry(entry, of: "Policy") == "n. 政策；策略" && parseEntry(entry, of: "police") == nil, "a dictionary entry is only shown for the same word")
    let chat = try chatRequest("robot", address: "https://api.example.com/v1/", model: "m", key: "k")
    expect(chat.url?.absoluteString == "https://api.example.com/v1/chat/completions" && chat.value(forHTTPHeaderField: "Authorization") == "Bearer k", "chat address is completed")
    expect((try? chatRequest("robot", address: "http://api.example.com", model: "m", key: "k")) == nil, "a key is not sent without encryption")
    expect(try parseChat(Data(#"{"choices":[{"message":{"content":"<think>hm</think>\n机器人 "}}]}"#.utf8)) == "机器人", "a model's thinking is left out")
    expect(isChinese("机器人策略 policy") && !isChinese("a robot policy"), "Chinese is recognised")
    var book = Item()
    (book.type, book.title, book.venue) = ("book", "Deep Learning", "MIT Press")
    expect(bibtex([book], among: []).contains("publisher = {MIT Press}"), "a book has a publisher")
    let old = [Creator(first: "Jur", last: "van den Berg"), Creator(first: "", last: "NVIDIA Research")]
    expect(Creator.list("Jur van den Berg; Ada B. Lovelace; NVIDIA Research; ", keeping: old) == [old[0], Creator(first: "Ada B.", last: "Lovelace"), old[1]], "adding an author leaves the other names alone")

    let forum2025 = Publication(venue: "Advances in Neural Information Processing Systems", year: "2025", url: "https://openreview.net/forum?id=x", source: "OpenReview")
    let journal = Publication(venue: "The International Journal of Robotics Research", year: "2026", doi: "10.1/j", source: "Crossref"), record38 = Publication(venue: "Advances in Neural Information Processing Systems 38", year: "2026", pages: "1-9", doi: "10.1/n", source: "Crossref")
    let full = forum2025.completed(from: [journal, record38])
    expect(full.label == "NeurIPS 2025" && full.doi == "10.1/n" && full.pages == "1-9" && forum2025.completed(from: [journal]) == forum2025, "an acceptance gets the publisher's record of the same conference")
    expect(sameTitle("$π_{0}$: A Flow Model", "π₀: A Flow Model") && sameTitle("$\\pi_0$: A Flow Model", "π0: A flow model") && !sameTitle("π₀.₅: A Flow Model", "π₀: A Flow Model"), "titles are compared as they read")
    expect(publication(dblp: "conf/iclr/WangZZCZLCPSH26")?.label == "ICLR 2026" && publication(dblp: "conf/corl/LongCWZ024")?.label == "CoRL 2024" && publication(dblp: "conf/uai/HeckermanGC95")?.label == "UAI 1995" && publication(dblp: "journals/corr/abs-2502-01143") == nil, "DBLP keys give venue and year, preprints do not count")
    func printed(_ title: String, by last: String, in venue: String) -> String? {
        var mine = Item(), hit = Item()
        (mine.title, mine.creators) = ("A {B}: c", [Creator(first: "Ana", last: "García"), Creator(first: "Bo", last: "Li")])
        (hit.type, hit.title, hit.creators, hit.venue, hit.date) = ("conferencePaper", title, [Creator(first: "", last: last)], venue, "2026")
        return Publication(hit, of: mine)?.label
    }
    expect(printed("A\u{a0}B: C", by: "Garcia", in: "Computer Vision – ECCV 2026") == "ECCV 2026" && printed("A B: C", by: "Smith", in: "Computer Vision – ECCV 2026") == nil && printed("A B: C, extended", by: "Li", in: "Computer Vision – ECCV 2026") == nil
        && printed("A B: C", by: "Li", in: "Computer Vision – ECCV 2026 Workshops") != "ECCV 2026", "a publisher's record counts with the same title and an author in common")
    func titled(_ title: String) -> Hit { var i = Item(); i.title = title; return Hit(item: i) }
    expect(merged(arxiv: ["A", "B", "C"].map(titled), ieee: ["X", "b."].map(titled)).map(\.item.title) == ["A", "X", "B", "C"], "results of both sites take turns, a paper on both is shown once")
    expect(sources(for: "2407.01812") == [.arxiv] && sources(for: "ti:diffusion AND au:chi") == [.arxiv] && sources(for: "10.1109/LRA.2023.3330663") == [.ieee] && sources(for: "robot policy: a survey").count == 2, "a number is only looked up where it belongs")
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
    let formal = bibtex([preprint], among: []), original = bibtex([preprint], among: [], preprint: true)
    expect(formal.hasPrefix("@inproceedings{garcia2024qa,") && formal.contains("year = {2025}") && formal.contains("booktitle = {International Conference on Learning Representations}") && !formal.lowercased().contains("arxiv"), "BibTeX cites the formal publication")
    expect(original.hasPrefix("@misc{garcia2024qa,") && original.contains("eprint = {2407.00001}"), "BibTeX can still cite the preprint, under the same key")
    expect(formal.contains("pages = {1--9}"), "pages filled in by hand are kept when the sources have none")
    let wrong = preprint.published!
    preprint.dismissPublication()
    preprint.found(wrong)
    expect(preprint.published == nil && bibtex([preprint], among: []).hasPrefix("@misc{"), "a dismissed finding stays away")
    preprint.found(wrong, askedAgain: true)
    expect(preprint.published == wrong && preprint.dismissed == nil, "unless one asks again")
    expect(preprint.arxivPDF?.absoluteString == "https://arxiv.org/pdf/2407.00001" && item.arxivPDF == nil, "address of an arXiv PDF")

    func dated(_ date: String) -> String { var i = Item(); i.date = date; i.published = Publication(venue: "V", year: "2026", source: "DBLP"); return i.year }
    expect(["2024-05-01", "March 2024", "0000", "in press", "12/03/2019", ""].map(dated) == ["2024", "2024", "2026", "2026", "2019", "2026"], "the year is found wherever it stands in a date")
    var pasted = Item(), plain = Item()
    (pasted.doi, plain.doi) = ("https://doi.org/10.1109/LRA.2023.3330663", "10.1109/lra.2023.3330663")
    expect(pasted.doi == "10.1109/LRA.2023.3330663" && pasted.isSamePaper(as: plain), "a DOI pasted as a link is the same DOI")
    (pasted.arxiv, plain.doi, plain.arxiv) = ("https://arxiv.org/abs/2407.01812v3", "", "2407.01812")
    expect(pasted.isSamePaper(as: plain) && pasted.arxiv == "2407.01812", "nor is an arXiv number pasted as a link another one")
    (plain.arxiv, pasted.arxiv) = ("cond-mat/0207270", "2407.01812")
    expect(plain.arxiv == "cond-mat/0207270" && pasted.arxiv == "2407.01812", "a plain number stays as it is")
    expect(isDOI("10.1109/LRA.2023.3330663") && !isDOI("10.1109/a b") && !isDOI("see 10.1109/a") && !isDOI(""), "a malformed DOI is not asked for")
    expect(ieeeURL("C++ robots", start: 0).query!.contains("C%2B%2B%20robots"), "a plus is escaped in a query")
    var talk = Item()
    (talk.type, talk.venue, talk.date) = ("conferencePaper", "2025 IEEE/CVF Conference on Computer Vision and Pattern Recognition Workshops (CVPRW)", "2025")
    let isWorkshop = Publication(talk) == nil
    talk.venue = "2025 IEEE/CVF Conference on Computer Vision and Pattern Recognition (CVPR)"
    expect(isWorkshop && Publication(talk)?.label == "CVPR 2025", "a workshop paper is not marked as published")
    let ethics = "Proceedings of the AAAI/ACM Conference on AI, Ethics, and Society", symposium = "Proceedings of the AAAI Symposium Series"
    expect(abbreviation(ethics) != "AAAI" && abbreviation(symposium) != "AAAI" && abbreviation("Proceedings of the AAAI Conference on Artificial Intelligence") == "AAAI", "other events of AAAI are not the conference")
    var chapter = Item(), thesis = Item(), cost = Item()
    (chapter.type, chapter.title, chapter.venue) = ("bookSection", "Grasping", "Springer Handbook of Robotics")
    (thesis.type, thesis.title, thesis.venue) = ("thesis", "Robots", "ETH Zurich")
    cost.title = "Robots from $5 to $10} with $x_1$ and {B}"
    let others = bibtex([chapter, thesis, cost], among: [])
    expect(others.contains("@incollection{") && others.contains("booktitle = {Springer Handbook of Robotics}") && others.contains("@phdthesis{") && others.contains("school = {ETH Zurich}"), "chapters and theses keep where they appeared")
    expect(others.contains(#"{Robots from \$5 to \$10 with $x_1$ and {B}}"#), "BibTeX survives prices and a lone brace")
    let line = CGRect(x: 50, y: 100, width: 200, height: 12)
    expect(covers(line, line) && covers(line.insetBy(dx: 40, dy: 1), line) && covers(CGRect(x: 50, y: 76, width: 200, height: 36), line)
        && !covers(line.offsetBy(dx: 0, dy: 10), line) && !covers(line.offsetBy(dx: 0, dy: -10), line) && !covers(line.offsetBy(dx: 220, dy: 0), line), "a highlight is removed without its neighbours")
    // Two lines and the start of a third; below them one that starts in the middle of a line, and one further down.
    let boxes = [CGRect(x: 150, y: 100, width: 100, height: 12), CGRect(x: 50, y: 86, width: 200, height: 12), CGRect(x: 50, y: 72, width: 60, height: 12), CGRect(x: 100, y: 58, width: 90, height: 12), CGRect(x: 50, y: 20, width: 200, height: 12)]
    expect((0...2).allSatisfy { highlightLines(of: $0, in: boxes) == [0, 1, 2] } && highlightLines(of: 3, in: boxes) == [3] && highlightLines(of: 4, in: boxes) == [4], "the lines of one highlight are deleted together")

    var here = Item(), there: Item
    (here.title, here.tags, here.notes) = ("T", ["a"], "base")
    there = here
    (here.notes, here.tags) = ("base\nmine", ["a", "b"])
    (there.published, there.tags) = (wrong, ["a", "c"])
    let both = there.joined(with: here)
    expect(!both.lost && both.item.notes == "base\nmine" && Set(both.item.tags) == ["a", "b", "c"] && both.item.published == wrong, "notes, tags and the publication found elsewhere are kept together")
    there.notes = "other"
    expect(there.joined(with: here).item.notes.contains("other") && there.joined(with: here).item.notes.contains("mine"), "notes written on both sides are both kept")
    there.notes = ""
    expect(there.joined(with: here).item.notes == here.notes && here.joined(with: there).item.notes == here.notes, "notes on one side only stay as they are")
    there.title = "U"
    expect(there.joined(with: here).lost, "two different titles are a conflict")

    // Written by 0.3.4. A field added later must be optional, or every library in use becomes unreadable.
    let stored = work.appendingPathComponent("OLD1.json")
    try Data(#"{"abstract":"A","added":"2026-08-24T05:31:27Z","arxiv":"2509.1","collections":["R/G"],"creators":[{"first":"A","last":"B"}],"date":"2025-09-18","dismissed":{"doi":"","issue":"","pages":"","source":"DBLP","type":"conferencePaper","url":"","venue":"V","volume":"","year":"2025"},"doi":"","files":[{"id":"F1","name":"x.pdf"}],"id":"OLD1","issue":"","notes":"N","pages":"","published":{"doi":"","issue":"","pages":"","source":"OpenReview","type":"conferencePaper","url":"","venue":"W","volume":"","year":"2025"},"tags":["t"],"title":"T","type":"preprint","url":"","venue":"arXiv","volume":""}"#.utf8).write(to: stored)
    let read = try? Layout.decode(stored)
    expect(read?.notes == "N" && read?.files.count == 1 && read?.published?.venue == "W" && read?.dismissed?.venue == "V", "an entry stored by an earlier version can be read")

    for room in [500, 900] as [CGFloat] {  // with tabs of the least width, that do not all fit, and wider ones
        var row = TabRow(count: 6, room: room)
        func cross(_ i: Int) -> CGFloat { CGFloat(i + 1) * (row.width + TabRow.gap) }
        let third = cross(3)
        row.close(3, of: 6); let next = cross(3)
        row.close(3, of: 5); row.close(3, of: 4)
        expect(next == third && abs(cross(2) - third) < 0.01 && abs(row.total(3) - third) < 0.01, "the close button stays under the mouse, also past the last tab")
    }
    expect(collectionPaths("/A; B / C/; /;D") == ["A", "B/C", "D"], "a slash too many makes no nameless collection")

    let l = try library("core")
    try l.save(item)
    try l.attach(try makePDF("hello"), name: "x.pdf", to: item.id)
    try Data("{broken".utf8).write(to: l.url("items/BAD1.json"))
    try l.reload()
    expect(l.items[item.id]?.files.count == 1 && l.unreadable == ["BAD1.json"], "reload keeps items and reports a broken file")
    expect((try? l.attach(l.url("items/BAD1.json"), name: "no.pdf", to: item.id)) == nil, "a non-PDF is refused")
    let lost = l.items[item.id]!.files[0]
    try fm.removeItem(at: l.url(lost))
    let gone = l.present(l.items[item.id]!).isEmpty
    try l.attach(try makePDF("again"), name: "y.pdf", to: item.id)
    expect(gone && l.items[item.id]!.files == [PDFFile(id: lost.id, name: "y.pdf")] && l.present(l.items[item.id]!).count == 1, "a PDF takes the place of one that is missing on this Mac")
    try l.delete(l.items[item.id]!)
    expect(try l.items.isEmpty && fm.contentsOfDirectory(atPath: l.url("files").path).isEmpty, "delete moves the entry and its PDF")
}

/// Passes connections on to a local port. The first `broken` answers to an upload are lost: it has arrived, but the sender only sees the connection end.
func forward(to port: UInt16, broken: Int) async throws -> (port: UInt16, left: () -> Int, stop: () -> Void) {
    let queue = DispatchQueue(label: "forward"), listener = try NWListener(using: .tcp, on: .any)
    var left = broken, uploading = Set<ObjectIdentifier>()
    func pass(_ a: NWConnection, _ b: NWConnection, asking: Bool) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, ended, error in
            if asking, data?.starts(with: Data("PUT".utf8)) == true { uploading.insert(ObjectIdentifier(a)) }
            let lost = !asking && left > 0 && uploading.contains(ObjectIdentifier(b))
            if lost { left -= 1 }
            if lost || ended || error != nil { a.cancel(); b.cancel(); return }
            b.send(content: data, completion: .contentProcessed { _ in pass(a, b, asking: asking) })
        }
    }
    listener.newConnectionHandler = { from in
        let to = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        for c in [from, to] { c.start(queue: queue) }
        pass(from, to, asking: true)
        pass(to, from, asking: false)
    }
    listener.start(queue: queue)
    while listener.port?.rawValue ?? 0 == 0 { try await Task.sleep(for: .milliseconds(10)) }
    return (listener.port!.rawValue, { queue.sync { left } }, listener.cancel)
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

    let line = try await forward(to: UInt16(URL(string: server)!.port!), broken: 2), shaky = try library("shaky"), other = try library("other")
    let far = try WebDAV(server: "http://127.0.0.1:\(line.port)/", user: user, password: password)
    for n in 1...6 { var i = Item(); i.title = "断线 \(n)"; try shaky.save(i); try shaky.attach(try makePDF("line \(n)"), name: "x.pdf", to: i.id) }
    let sent = shaky.items
    r = try await sync(shaky, with: far)
    expect(line.left() == 0 && r.conflicts == 0 && r.skipped == 0 && r.refused.isEmpty && shaky.items.count == 14, "a sync gets past broken connections: \(r)")
    _ = try await sync(other, with: dav)
    expect(sent.allSatisfy { other.items[$0.key] == $0.value && Layout.isPDF(other.url($0.value.files[0])) }, "and everything has arrived")
    for i in sent.values { try shaky.delete(i) }
    r = try await sync(shaky, with: far, allowManyDeletions: true)  // what was synced is remembered per address
    expect(r.deletedOnServer == 12 && r.skipped == 0, "and can be deleted again: \(r)")
    line.stop()

    func edit(_ l: Library, _ n: Int, _ title: String) throws { var i = l.items[ids[n]]!; i.title = title; try l.save(i) }
    try await tick()
    try edit(b, 1, "B 改的标题")
    let doc = PDFDocument(url: b.url(pdf))!
    doc.page(at: 0)!.addAnnotation(PDFAnnotation(bounds: CGRect(x: 0, y: 0, width: 50, height: 20), forType: .highlight, withProperties: nil))
    try writePDF(doc, to: b.url(pdf))
    r = try await sync(b, with: dav)
    expect(r.uploaded == 2, "an edit and a highlight upload")
    r = try await sync(a, with: dav)
    expect(r.downloaded == 2 && a.items[ids[1]]!.title == "B 改的标题", "the other device receives the edit: \(r)")
    expect(PDFDocument(url: a.url(pdf))!.page(at: 0)!.annotations.count == 1, "and the highlight")

    try await tick()
    try edit(a, 2, "A 版本"); try edit(b, 2, "B 版本")
    _ = try await sync(a, with: dav)
    r = try await sync(b, with: dav)
    let kept = try fm.contentsOfDirectory(at: b.url("conflicts"), includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }
    expect(r.conflicts == 1 && b.items[ids[2]]!.title == "A 版本" && kept.count == 1 && kept[0].contains("B 版本"), "a conflict keeps both versions")
    r = try await sync(b, with: dav)
    expect(r == none, "a conflict is settled once")

    try await tick()
    var marked = a.items[ids[7]]!, noted = marked
    marked.published = Publication(venue: "V", year: "2026", source: "DBLP"); try a.save(marked)
    noted.notes = "笔记"; try b.save(noted)
    _ = try await sync(a, with: dav)
    try await tick()
    r = try await sync(b, with: dav)
    expect(r.conflicts == 0 && b.items[ids[7]]!.notes == "笔记" && b.items[ids[7]]!.published?.venue == "V", "notes here and a publication found there are both kept")
    r = try await sync(b, with: dav)
    _ = try await sync(a, with: dav)
    expect(r == none && a.items[ids[7]] == b.items[ids[7]], "on both devices, and settled once")

    let good = b.items[ids[7]]!, goodPath = "items/\(ids[7]).json", onServer = folder.appendingPathComponent("paperlite/\(goodPath)")
    try Data("{half".utf8).write(to: b.url(goodPath))
    r = try await sync(b, with: dav)
    expect(try b.items[ids[7]] == good && Layout.decode(b.url(goodPath)) == good && Layout.decode(onServer) == good && r.uploaded == 0, "a damaged local file does not replace the server's good one, which comes back")
    expect(try await sync(b, with: dav) == none, "and that is settled once")

    try await tick()
    try edit(b, 7, "读不到")
    _ = try await sync(b, with: dav)
    var extra = Item(); extra.title = "其他"; try a.save(extra)
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: onServer.path)
    r = try await sync(a, with: dav)
    expect(r.refused == [goodPath] && r.uploaded == 1, "a file the server refuses does not hold up the rest: \(r)")
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: onServer.path)
    r = try await sync(a, with: dav)
    expect(r.downloaded == 1 && r.refused.isEmpty && a.items[ids[7]]!.title == "读不到", "and is tried again the next time")
    try a.delete(a.items[extra.id]!)
    _ = try await sync(a, with: dav); _ = try await sync(b, with: dav)

    try a.delete(a.items[ids[3]]!)
    r = try await sync(a, with: dav)
    expect(r.deletedOnServer == 1, "a deletion reaches the server")
    r = try await sync(b, with: dav)
    expect(r.movedToTrash == 1 && b.items[ids[3]] == nil, "and the other device's trash")

    try a.delete(a.items[ids[4]]!); try edit(b, 4, "还在改")
    _ = try await sync(b, with: dav)
    r = try await sync(a, with: dav)
    expect(a.items[ids[4]]?.title == "还在改", "an edit beats a deletion")

    // The same with a PDF: whichever side syncs first, the entry must keep it.
    for (n, editorFirst) in [(5, true), (6, false)] {
        try a.attach(try makePDF("kept \(n)"), name: "kept.pdf", to: ids[n])
        _ = try await sync(a, with: dav); _ = try await sync(b, with: dav)
        try await tick()
        try a.delete(a.items[ids[n]]!); try edit(b, n, "还在写 \(n)")
        for l in editorFirst ? [b, a, b, a] : [a, b, a, b] { _ = try await sync(l, with: dav) }
        expect([a, b].allSatisfy { l in l.items[ids[n]]?.title == "还在写 \(n)" && l.items[ids[n]]!.files.allSatisfy { Layout.isPDF(l.url($0)) } && l.items[ids[n]]!.files.count == 1 }, "and keeps its PDF, with the \(editorFirst ? "edit" : "deletion") synced first")
    }

    // A highlight is an edit too, though it only changes the PDF.
    for markerFirst in [true, false] {
        var i = Item(); i.title = "划过线"; try a.save(i)
        try a.attach(try makePDF("marked"), name: "marked.pdf", to: i.id)
        let f = a.items[i.id]!.files[0]
        _ = try await sync(a, with: dav); _ = try await sync(b, with: dav)
        try await tick()
        let doc = PDFDocument(url: b.url(f))!
        doc.page(at: 0)!.addAnnotation(PDFAnnotation(bounds: CGRect(x: 0, y: 0, width: 50, height: 20), forType: .highlight, withProperties: nil))
        try writePDF(doc, to: b.url(f))
        try a.delete(a.items[i.id]!)
        for l in markerFirst ? [b, a, b, a] : [a, b, a, b] { _ = try await sync(l, with: dav) }
        expect([a, b].allSatisfy { l in l.items[i.id]?.files == [f] && PDFDocument(url: l.url(f))?.page(at: 0)?.annotations.count == 1 }, "a highlight beats a deletion, with the \(markerFirst ? "highlight" : "deletion") synced first")
        try a.delete(a.items[i.id]!)
        _ = try await sync(a, with: dav); _ = try await sync(b, with: dav)
        expect(b.items[i.id] == nil && !fm.fileExists(atPath: b.url(f).path), "and it can still be deleted afterwards")
    }

    // test.sh limits the server to 2 MB per file.
    let bigPDF = try makePDF("big"), h = try FileHandle(forWritingTo: bigPDF)
    try h.seekToEnd(); try h.write(contentsOf: Data(count: 3_000_000)); try h.close()
    var heavy = Item(), light = Item()
    (heavy.title, light.title) = ("大", "小")
    try a.save(heavy); try a.save(light)
    try a.attach(bigPDF, name: "big.pdf", to: heavy.id)
    r = try await sync(a, with: dav)
    expect(r.tooLarge == ["files/\(a.items[heavy.id]!.files[0].id).pdf"] && r.uploaded == 2, "a PDF the server finds too large does not hold up the rest")
    try a.delete(a.items[heavy.id]!); try a.delete(a.items[light.id]!)
    _ = try await sync(a, with: dav); _ = try await sync(b, with: dav)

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

    let weak = "W/" + stale.replacingOccurrences(of: "W/", with: "")
    let late = try await dav.upload(a.url(path), to: path, replacing: weak), deleted = try await dav.delete(path, tag: weak)
    expect(late == nil && !deleted, "nor does one get through where the server's tags are weak")
    let fresh = try await dav.tag(path)!, again = try await dav.upload(b.url(path), to: path, replacing: "W/" + fresh)
    expect(again != nil, "one that is not outdated does")
    _ = try await sync(b, with: dav)

    let busy = try library("busy")
    for n in 1...30 { var i = Item(); i.title = "删 \(n)"; try busy.save(i) }
    let doomed = busy.items.values.max { $0.id < $1.id }!
    r = try await sync(busy, with: dav) { _ in if busy.items[doomed.id] != nil { try? busy.delete(doomed) } }
    expect(r.skipped == 1 && r.uploaded == 29, "a paper deleted during a sync does not end it: \(r)")
    for i in busy.items.values where i.title.hasPrefix("删 ") { try busy.delete(i) }
    _ = try await sync(busy, with: dav, allowManyDeletions: true)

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

/// A small Zotero folder with the tables and columns the import reads, named as in Zotero 7.
func makeZotero() throws -> URL {
    let folder = work.appendingPathComponent("from Zotero")
    for (key, name) in [("PDFA", "a.pdf"), ("PDFB", "b.pdf"), ("PDFC", "alone.pdf")] {
        let at = folder.appendingPathComponent("storage/\(key)")
        try fm.createDirectory(at: at, withIntermediateDirectories: true)
        try fm.moveItem(at: try makePDF(name), to: at.appendingPathComponent(name))
    }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("zotero.sqlite").path, &db) == SQLITE_OK, sqlite3_exec(db, """
        CREATE TABLE libraries (libraryID, type); INSERT INTO libraries VALUES (1, 'user'), (2, 'group');
        CREATE TABLE itemTypes (itemTypeID, typeName); INSERT INTO itemTypes VALUES (1, 'journalArticle'), (2, 'attachment'), (3, 'note'), (4, 'annotation');
        CREATE TABLE items (itemID, itemTypeID, libraryID, key, dateAdded);
        INSERT INTO items VALUES (1, 1, 1, 'AAAA', '2024-08-01 10:00:00'), (2, 1, 1, 'BBBB', '2024-08-02 10:00:00'), (3, 1, 1, 'BINNED', '2024-08-03 10:00:00'), (4, 1, 2, 'GROUP', '2024-08-04 10:00:00'),
            (5, 2, 1, 'PDFA', ''), (6, 2, 1, 'PDFB', ''), (7, 2, 1, 'PDFC', '2024-08-05 10:00:00'), (8, 2, 1, 'LOST', ''), (9, 3, 1, 'NOTE', ''), (10, 3, 1, 'FREE', '2024-08-06 10:00:00'), (11, 4, 1, 'MARK', ''), (12, 4, 1, 'INK', '');
        CREATE TABLE deletedItems (itemID); INSERT INTO deletedItems VALUES (3);
        CREATE TABLE fieldsCombined (fieldID, fieldName); INSERT INTO fieldsCombined VALUES (1, 'title'), (2, 'date'), (3, 'extra'), (4, 'publicationTitle');
        CREATE TABLE itemDataValues (valueID, value); INSERT INTO itemDataValues VALUES (1, 'Paper A'), (2, '2024-07-00 July 2024'), (3, 'arXiv:2407.01812 [cs]'), (4, 'Science Robotics'), (5, 'Paper B'), (6, 'Binned'), (7, 'Of a group');
        CREATE TABLE itemData (itemID, fieldID, valueID); INSERT INTO itemData VALUES (1, 1, 1), (1, 2, 2), (1, 3, 3), (1, 4, 4), (2, 1, 5), (3, 1, 6), (4, 1, 7);
        CREATE TABLE creators (creatorID, firstName, lastName); INSERT INTO creators VALUES (1, 'Ada', 'Lovelace'), (2, 'Jur', 'van den Berg');
        CREATE TABLE itemCreators (itemID, creatorID, orderIndex); INSERT INTO itemCreators VALUES (1, 2, 1), (1, 1, 0);
        CREATE TABLE tags (tagID, name); INSERT INTO tags VALUES (1, 'robots'); CREATE TABLE itemTags (itemID, tagID); INSERT INTO itemTags VALUES (1, 1);
        CREATE TABLE collections (collectionID, collectionName, parentCollectionID); INSERT INTO collections VALUES (1, 'Robotics', NULL), (2, 'Pick/Place', 1), (3, 'Old', NULL);
        CREATE TABLE deletedCollections (collectionID); INSERT INTO deletedCollections VALUES (3);
        CREATE TABLE collectionItems (itemID, collectionID); INSERT INTO collectionItems VALUES (1, 2), (1, 3);
        CREATE TABLE itemNotes (itemID, parentItemID, note); INSERT INTO itemNotes VALUES (9, 1, '<p>good &amp; short</p>'), (10, NULL, '<p>Free note</p>');
        CREATE TABLE itemAttachments (itemID, parentItemID, linkMode, contentType, path);
        INSERT INTO itemAttachments VALUES (5, 1, 0, 'application/pdf', 'storage:a.pdf'), (6, 2, 0, 'application/pdf', 'storage:b.pdf'), (7, NULL, 0, 'application/pdf', 'storage:alone.pdf'), (8, 2, 0, 'application/pdf', 'storage:lost.pdf');
        CREATE TABLE itemAnnotations (itemID, parentItemID, type, text, comment, color, sortIndex, position);
        INSERT INTO itemAnnotations VALUES (11, 5, 1, 'a', 'look', '#ff0000', '1', '{"pageIndex":0,"rects":[[10,10,60,30]]}'), (12, 5, 4, '', 'drawn', '#ff0000', '2', '{"pageIndex":0}');
        """, nil, nil, nil) == SQLITE_OK else { throw Failure(String(cString: sqlite3_errmsg(db))) }
    return folder
}

@MainActor func zotero() throws {
    let folder = try makeZotero(), l = try library("zotero")
    func contents() throws -> [String: String] { try Dictionary(uniqueKeysWithValues: fm.subpathsOfDirectory(atPath: folder.path).filter { $0.contains(".") }.map { ($0, try Layout.sha(folder.appendingPathComponent($0))) }) }
    let before = try contents()
    let r = try importZotero(from: folder, into: l.root)
    try l.reload()
    expect(Set(l.items.keys) == ["AAAA", "BBBB", "PDFC", "FREE"] && r.items == 4 && l.unreadable.isEmpty, "own entries arrive, not deleted ones or those of a group")
    let a = l.items["AAAA"]!
    expect(a.title == "Paper A" && a.date == "2024-07" && a.arxiv == "2407.01812" && a.venue == "Science Robotics" && a.authors == "Lovelace, van den Berg" && a.tags == ["robots"], "with their fields")
    expect(a.collections == ["Robotics/Pick∕Place"], "in their collections")
    expect(a.notes == "good & short\n\n[批注] drawn" && l.items["FREE"]?.title == "Free note", "with notes, also about what a PDF cannot hold")
    let mark = PDFDocument(url: l.url(a.files[0]))?.page(at: 0)?.annotations.first
    expect(r.annotations == 1 && mark?.type == "Highlight" && mark?.contents == "look", "highlights are in the PDF")
    expect(r.pdfs == 3 && l.items["PDFC"]?.title == "alone" && l.items["BBBB"]?.files.map(\.id) == ["PDFB"] && r.problems.contains { $0.hasPrefix("本机没有这个 PDF") }, "every PDF that is there is copied, a missing one is reported")
    let again = try importZotero(from: folder, into: l.root)
    expect(again.items == 0 && again.pdfs == 0 && again.skippedExisting == 4, "importing again changes nothing")

    try l.delete(a)
    var bare = l.items["BBBB"]!
    try fm.removeItem(at: l.url(bare.files[0]))
    (bare.files, bare.notes) = ([], "mine")
    try l.save(bare)
    let third = try importZotero(from: folder, into: l.root)
    try l.reload()
    expect(third.items == 0 && third.skippedDeleted == 1 && l.items["AAAA"] == nil, "a deleted entry does not come back")
    expect(l.items["BBBB"]?.files.map(\.id) == ["PDFB"] && Layout.isPDF(l.url("files/PDFB.pdf")) && l.items["BBBB"]?.notes == "mine", "a missing PDF is filled in, edits stay")
    expect(try contents() == before, "Zotero's own files are untouched")
}

/// The app's own edit field in a window off the screen.
@MainActor func typing() throws {
    final class Store: ObservableObject { @Published var notes = "old" }
    struct Page: View {
        @ObservedObject var store: Store
        var body: some View { EditField(label: "notes", value: store.notes, shown: readable(store.notes)) { store.notes = $0 }.frame(width: 300, height: 100) }
    }
    func field(_ v: NSView) -> NSView? { v is NSTextView || (v as? NSTextField)?.isEditable == true ? v : v.subviews.lazy.compactMap(field).first }
    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }
    NSApplication.shared.setActivationPolicy(.accessory)
    let store = Store(), window = NSWindow(contentRect: CGRect(x: -3000, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: Page(store: store))
    window.orderBack(nil)
    settle()
    func type(_ s: String) {
        guard let f = field(window.contentView!) else { return }
        window.makeFirstResponder(f)
        settle()
        guard let text = f as? NSTextView ?? window.fieldEditor(false, for: f) as? NSTextView else { return }
        text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
        text.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
        settle()
    }
    type("!")
    let typed = store.notes
    store.notes = "from the other Mac"  // a sync, while the cursor is still in the field
    EditField.endEditing()
    settle()
    type("?")
    expect(typed == "old!" && store.notes == "from the other Mac?", "typing after a sync adds to the new text: \(store.notes)")
    // what is shown differs from what is stored
    EditField.endEditing()
    store.notes = "$\\pi$"
    settle()
    let content = window.contentView!, f = field(content)!, middle = f.convert(CGPoint(x: f.bounds.midX, y: f.bounds.midY), to: content.superview)
    let hit = content.hitTest(middle)
    expect(hit.map { $0 === f || $0.isDescendant(of: f) } == true, "a click on a title with LaTeX reaches its text")
    type("+")
    expect(store.notes == "$\\pi$+", "editing it changes the stored LaTeX: \(store.notes)")
    window.close()
}

/// Exchanges a made-up old app for a made-up new one.
func update() throws {
    func tool(_ path: String, _ arguments: String...) throws { let p = Process(); (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: path), arguments, FileHandle.nullDevice, FileHandle.nullDevice); try p.run(); p.waitUntilExit() }
    func app(_ version: String, in folder: URL, id: String = "local.paperlite") throws -> URL {
        let app = folder.appendingPathComponent("Sheaf.app"), program = app.appendingPathComponent("Contents/MacOS/Sheaf")
        try fm.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: program.path)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleExecutable": "Sheaf"], format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try tool("/usr/bin/codesign", "-f", "-s", "-", app.path)
        return app
    }
    func dmg(_ version: String, id: String = "local.paperlite") throws -> URL {
        let folder = work.appendingPathComponent(newID()), out = work.appendingPathComponent("\(newID()).dmg")
        _ = try app(version, in: folder, id: id)
        try tool("/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", folder.path, "-format", "UDZO", out.path)
        return out
    }
    func release(_ version: String, _ sha: String, name: String = "Sheaf.dmg") throws -> Release {
        try Release(Data(#"{"tag_name":"v\#(version)","assets":[{"name":"\#(name)","digest":"sha256:\#(sha)","browser_download_url":"https://example.invalid/a"}]}"#.utf8))
    }
    expect(try release("0.3.10", "").isNewer(than: "0.3.9") && !release("0.3.10", "").isNewer(than: "0.3.10") && !release("0.3.10", "").isNewer(than: "0.4"), "versions are compared as numbers")
    expect((try? release("1", "", name: "notes.txt")) == nil, "a release without a disk image is refused")

    var tries = 0
    try patiently(pause: 0) { tries += 1; if tries < 4 { throw Failure("busy") } }
    expect(tries == 4, "a step refused for a moment is tried again")
    expect((try? patiently(pause: 0) { tries += 1; throw Failure("broken") }) == nil && tries == 8, "but not for ever")

    let old = try app("1.0", in: work.appendingPathComponent("Installed"))
    func installed() -> String? { NSDictionary(contentsOf: old.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String }
    let good = try dmg("2.0"), other = try dmg("2.0", id: "some.other")
    expect(try (try? release("2.0", String(repeating: "0", count: 64)).install(good, over: old)) == nil && installed() == "1.0", "a damaged download is not installed")
    expect(try (try? release("2.0", Layout.sha(other)).install(other, over: old)) == nil && installed() == "1.0", "nor is another app")
    try release("2.0", Layout.sha(good)).install(good, over: old)
    expect(installed() == "2.0", "the new version takes the place of the old one")
    expect(try fm.contentsOfDirectory(atPath: old.deletingLastPathComponent().path) == ["Sheaf.app"], "and leaves nothing beside it")
}

/// Reads the user's own library, because Spotlight leaves temporary folders out.
func fullText(_ folder: URL) throws {
    let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }.sorted { $0.path < $1.path }.prefix(5)
    for file in files {
        // A long word from the last page: the whole text is searched, not only its beginning.
        guard let doc = PDFDocument(url: file), let page = doc.page(at: doc.pageCount - 1)?.string,
              let word = page.split(whereSeparator: { !$0.isASCII || !$0.isLetter }).max(by: { $0.count < $1.count }), word.count > 5 else { continue }
        expect(pdfs(in: folder, containing: String(word))?.contains(file.deletingPathExtension().lastPathComponent) == true, "a word on page \(doc.pageCount) is found")
    }
    expect(pdfs(in: folder, containing: #"zq"x* \ (zq"#)?.isEmpty == true, "special characters do not break the query")
}

func live() async throws {
    // IEEE first: arXiv is the one that limits requests, and that ends this group.
    let i = try await Search.shared.run(.ieee, "diffusion policy robot manipulation")
    expect(i.hits.count == Search.pageSize && i.hits.allSatisfy { $0.item.doi.hasPrefix("10.") && !$0.item.year.isEmpty }, "IEEE keyword search (\(i.total))")
    let withAbstract = i.hits.filter { $0.item.abstract.count > 200 }.count
    expect(withAbstract > Search.pageSize / 2, "with abstracts (\(withAbstract) of \(i.hits.count))")
    let d = try await Search.shared.run(.ieee, "10.1109/LRA.2023.3330663")
    var known: [String: Item] = [:]
    let titled = "RoboTTT: Context Scaling for Robot Policies"
    let failed = try await Search.shared.identify(["doi": Clues(dois: ["10.1109/lra.2022.3153725", "10.1109/lra.2023.3330663"], text: "diffusioncopolicyforsynergistichumanrobotcollaborativetasks"),
                                                   "title": Clues(titles: [titled], text: "robotttcontextscalingforrobotpoliciesyunfanjiangyevgenchebotarruijiezhengfengyuanhuyunhaogejimmywutianyuandai"),
                                                   "other": Clues(titles: ["Introduction"], text: "introduction")]) { known[$0] = $1 }
    expect(known["doi"]?.doi.lowercased() == "10.1109/lra.2023.3330663" && failed.isEmpty, "a PDF is identified by the DOI that belongs to its title")
    expect(known["title"]?.title == titled && known["title"]?.creators.first?.last == "Jiang", "and by its title (\(known["title"]?.venue ?? "-"))")
    expect(known["other"] == nil, "a title without the authors is not enough")
    expect(d.hits.first?.item.title.contains("Diffusion Co-Policy") == true && d.hits.first?.item.abstract.isEmpty == false, "IEEE lookup by DOI")
    let a = try await Search.shared.run(.arxiv, "diffusion policy")
    expect(a.hits.count == Search.pageSize && a.total > 100 && a.hits.allSatisfy { !$0.item.title.isEmpty && !$0.item.creators.isEmpty && $0.pdf != nil }, "arXiv keyword search (\(a.total))")
    let t = Date(), both = try await Search.shared.everywhere("diffusion policy", page: 0)
    expect(both.failed.isEmpty && both.more && both.hits.prefix(6).filter { $0.pdf != nil }.count == 3, "both sites in one search (\(both.hits.count) results, \(Int(-t.timeIntervalSinceNow)) s)")
    let one = try await Search.shared.run(.arxiv, "2407.01812")
    expect(one.hits.first?.item.title == "Equivariant Diffusion Policy", "arXiv lookup by id")
    for service in [FreeTranslation.volcano, .bing] {
        let zh = try await translateFree("The robot picks up the cup.", from: [service]), en = try await translateFree("机器人拿起杯子。", from: [service])
        expect(zh.text.contains("机器人") && en.text.lowercased().contains("robot"), "\(service.name) both ways: \(zh.text) \(en.text)")
    }
    let word = try await translate("policy", with: .free(.volcano))
    expect(word.text.contains("策略"), "a word comes with its dictionary entry: \(word.text.replacingOccurrences(of: "\n", with: " "))")
    let pdf = try await Search.shared.downloadPDF(one.hits[0].pdf!)
    expect((PDFDocument(url: pdf)?.pageCount ?? 0) > 5, "arXiv PDF downloads")
    let stamp = clues(in: pdf, name: "x.pdf")
    var title = stamp
    (title.stamp, title.arxiv, title.dois) = (nil, [], [])  // as if it had no number
    _ = try await Search.shared.identify(["stamp": stamp, "title": title]) { known[$0] = $1 }
    expect(known["stamp"]?.title == "Equivariant Diffusion Policy" && known["stamp"]?.creators.isEmpty == false, "and is identified")
    expect(known["title"]?.title == "Equivariant Diffusion Policy", "also by its title alone (\(known["title"]?.venue ?? "-"))")
    try? FileManager.default.removeItem(at: pdf)
}

@MainActor func published() async throws {
    func paper(_ arxiv: String, _ title: String) -> Item { var i = Item(); (i.type, i.arxiv, i.title) = ("preprint", arxiv, title); return i }
    let papers = [paper("2503.11651", "VGGT: Visual Geometry Grounded Transformer"), paper("2410.24164", "π0: A Vision-Language-Action Flow Model for General Robot Control"),
                  paper("2406.09246", "OpenVLA: An Open-Source Vision-Language-Action Model"), paper("2511.13720", "Back to Basics: Let Denoising Generative Models Denoise"),
                  paper("2511.19418", "Chain-of-Visual-Thought: Teaching VLMs to See and Think Better with Continuous Visual Tokens")]
    var found: [String: Publication?] = [:]
    do { try await Search.shared.publications(of: papers) { found.merge($0) { $1 } } } catch { print("  note \(error.localizedDescription)") }
    let labels = papers.map { found[$0.id].flatMap { $0 }?.label ?? "-" }
    expect(labels[0] == "CVPR 2025" && labels[1] == "RSS 2025" && labels[2] == "CoRL 2024", "online check finds formal publications (\(labels.joined(separator: ", ")))")
    let vggt = found[papers[0].id].flatMap { $0 }
    expect(labels[4] == "ECCV 2026", "also when only the publisher's record has the title (\(labels[4]))")
    expect(vggt?.pages == "5294-5306" && vggt?.doi.isEmpty == false, "with DOI and pages from Crossref")
}

try fm.createDirectory(at: work, withIntermediateDirectories: true)
let args = CommandLine.arguments
do {
    switch args.dropFirst().first {
    case "core": try core()
    case "webdav": try await webdav(args[2], args[3], args[4], URL(fileURLWithPath: args[5]))
    case "zotero": try zotero()
    case "typing": try typing()
    case "update": try update()
    case "live": try await live()
    case "fulltext": try fullText(URL(fileURLWithPath: args[2]))
    case "published": try await published()
    default: print("usage: Check core | webdav URL USER PASSWORD FOLDER | zotero | typing | update | fulltext FOLDER | live | published"); failures = 1
    }
} catch {
    if failures == 0, args.dropFirst().first == "live", error.localizedDescription == Search.busy {
        print("  skipped: \(error.localizedDescription)")
        try? fm.removeItem(at: work)
        exit(75)
    }
    print("  FAIL threw: \(error)"); failures += 1
}
try? fm.removeItem(at: work)
exit(failures == 0 ? 0 : 1)
