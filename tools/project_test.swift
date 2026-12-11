// Projects and their files. Run from the repo root:
//   mkdir -p /tmp/proj && cp tools/project_test.swift /tmp/proj/main.swift
//   swiftc -swift-version 5 leanring-buddy/ClickyProjectStore.swift leanring-buddy/ClickyProjectFiles.swift /tmp/proj/main.swift -o /tmp/proj/run
//   /tmp/proj/run [some.pdf "a question about it"]
import AppKit
import PDFKit

setvbuf(stdout, nil, _IONBF, 0)
var failures = 0
func check(_ condition: Bool, _ name: String) { if !condition { failures += 1 }; print((condition ? "ok    " : "FAIL  ") + name) }
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("project-test-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: folder.appendingPathComponent("course/node_modules"), withIntermediateDirectories: true)
func write(_ name: String, _ text: String) -> String { let url = folder.appendingPathComponent(name); try! text.write(to: url, atomically: true, encoding: .utf8); return url.path }

// store
let defaults = UserDefaults(suiteName: "buddy-project-test")!; defaults.removePersistentDomain(forName: "buddy-project-test")
MainActor.assumeIsolated {
    let storeFolder = folder.appendingPathComponent("store")
    let store = ClickyProjectStore(directoryURL: storeFolder, userDefaults: defaults)
    let java = store.createProject(name: " ICS 45J ", goal: "pass the final"); let other = store.createProject(name: "Biology", goal: "")
    store.setActiveProject(id: java.id); store.addNote("covered\nrecursion", toProject: java.id); store.addPaths(["/a", "/a", "/b"], toProject: java.id)
    check(store.activeProject?.name == "ICS 45J" && store.activeProject?.paths == ["/a", "/b"], "create, turn on, add files once")
    check(store.project(matching: "ics 45j")?.id == java.id && store.project(matching: java.id)?.id == java.id && store.project(matching: "x") == nil, "found by name and id")
    let reopened = ClickyProjectStore(directoryURL: storeFolder, userDefaults: defaults)
    check(reopened.projects.count == 2 && reopened.activeProject?.notes.first?.text == "covered recursion", "still there after a restart")
    for number in 0..<70 { store.addNote("note \(number)", toProject: java.id) }
    check(store.activeProject!.notes.count == 60 && store.activeProject!.notes.last!.text == "note 69", "old notes make room")
    store.setProjectsOn(false); check(store.activeProjectID == nil, "switch off means no project")
    store.setProjectsOn(true); check(store.activeProjectID == java.id, "switch on brings back the one used last")
    store.deleteProject(id: java.id); store.setProjectsOn(true); check(store.activeProjectID == other.id, "if that one is gone, another")
    store.setActiveProject(id: "nonsense"); check(store.activeProjectID == nil, "an unknown project turns projects off")
}

// files
let recursion = write("course/recursion notes.md", "# Recursion\nA base case stops the recursion. Without one the stack overflows.\n")
_ = write("course/sorting.txt", "Merge sort splits the list in halves and merges them back.\n"); _ = write("course/Triangle.java", "class Triangle { int area(int n) { return n == 1 ? 1 : area(n - 1) + n; } }")
_ = write("course/node_modules/junk.js", "junk"); _ = write("course/.hidden.txt", "hidden"); _ = write("course/key.pem", "secret")
let outside = write("outside.txt", "outside the folder"); try! FileManager.default.createSymbolicLink(atPath: folder.path + "/course/link.txt", withDestinationPath: outside)
_ = write("course/big.txt", (0..<4000).map { "line \($0) about nothing much at all" }.joined(separator: "\n"))
let pdfPath = folder.appendingPathComponent("course/Slides [1].pdf")
let document = PDFDocument()
for (index, words) in ["Welcome to week seven", "Triangle numbers: 1, 3, 6, 10", "Outline of the Triangle class"].enumerated() {
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400)); view.string = words; view.font = .systemFont(ofSize: 30)
    document.insert(PDFDocument(data: view.dataWithPDF(inside: view.bounds))!.page(at: 0)!, at: index)
}
document.write(to: pdfPath)
let deck = folder.appendingPathComponent("deck/ppt/slides"); try! FileManager.default.createDirectory(at: deck, withIntermediateDirectories: true)
for number in 1...11 { try! "<p:sld><a:p><a:r><a:t>Slide title </a:t></a:r><a:r><a:t>\(number)</a:t></a:r></a:p><a:p><a:t>x &lt; y &amp; z</a:t></a:p></p:sld>".write(to: deck.appendingPathComponent("slide\(number).xml"), atomically: true, encoding: .utf8) }
let zipProcess = Process(); zipProcess.executableURL = URL(fileURLWithPath: "/usr/bin/zip"); zipProcess.arguments = ["-qr", folder.path + "/course/Deck [2].pptx", "ppt"]; zipProcess.currentDirectoryURL = folder.appendingPathComponent("deck"); try! zipProcess.run(); zipProcess.waitUntilExit()
try! NSAttributedString(string: "An essay about frogs.").data(from: NSRange(location: 0, length: 21), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]).write(to: folder.appendingPathComponent("course/essay.docx"))

let files = ClickyProjectFiles()
let done = DispatchSemaphore(value: 0)
Task.detached {
    let loaded = await files.load(paths: [folder.path + "/course", recursion, "/nowhere/gone.pdf"])
    let names = loaded.files.map { $0.name }
    await MainActor.run {
        check(Set(names) == ["recursion notes.md", "sorting.txt", "Triangle.java", "big.txt", "Slides [1].pdf", "Deck [2].pptx", "essay.docx"] && names.count == 7, "finds the readable files once, no hidden files, links, keys or node_modules: \(names)")
        check(loaded.problems["/nowhere/gone.pdf"] != nil, "a missing file is reported")
    }
    func file(_ name: String) -> ClickyProjectFile { loaded.files.first { $0.name == name }! }
    let slides = file("Slides [1].pdf"), deck = file("Deck [2].pptx")
    let read = await files.readPages(ofFileWithID: slides.id, pages: "2-9", in: loaded)
    let nothing = await files.readPages(ofFileWithID: "/etc/passwd", pages: nil, in: loaded)
    let search = ClickyProjectFiles.search("what is a base case", in: loaded), none = ClickyProjectFiles.search("quantum chromodynamics", in: loaded)
    let project = ClickyProject(id: "p1", name: "Java", goal: "learn", paths: [], notes: [], createdAt: Date())
    let note = ClickyProjectFiles.contextNote(project: project, loadedFiles: loaded, otherProjects: [])
    let small = await files.load(paths: [recursion])
    func noteWithFocus(_ paths: [String]?) -> String { var focused = project; focused.focusedPaths = paths; return ClickyProjectFiles.contextNote(project: focused, loadedFiles: loaded, otherProjects: []) }
    let focusedNote = noteWithFocus([file("recursion notes.md").path]), goneNote = noteWithFocus(["/nowhere/gone.pdf"])
    var projectWithNotes = project; projectWithNotes.notes = [ClickyProjectNote(date: Date(), text: "covered recursion")]
    let noteWithNotes = ClickyProjectFiles.contextNote(project: projectWithNotes, loadedFiles: loaded, otherProjects: [])
    let savedBeforeFocusExisted = #"{"id":"p1","name":"Old","goal":"","paths":[],"notes":[],"createdAt":0}"#
    let smallNote = ClickyProjectFiles.contextNote(project: project, loadedFiles: small, otherProjects: [])
    await MainActor.run {
        check(slides.pages.count == 3 && slides.pages[1].contains("Triangle numbers"), "PDF pages")
        check(deck.pages.count == 11 && deck.pages[9] == "Slide title 10\nx < y & z", "slides in order: \(deck.pages.last ?? "")")
        check(file("essay.docx").pages[0].contains("frogs"), "Word document")
        check(read.text.contains("[page 2]") && read.text.contains("[page 3]") && !read.text.contains("Welcome") && read.pictures.count == 2, "reads just the pages asked for, with pictures")
        check(nothing.text.contains("no file") && nothing.pictures.isEmpty, "a path is not a way in")
        check(search.text.range(of: "recursion notes.md") != nil && !search.text.contains("Merge sort"), "search finds the right page")
        check(ClickyProjectFiles.search("triangel outline clas", in: loaded).text.contains("page 3") && ClickyProjectFiles.search("overflow", in: loaded).text.contains("recursion notes"), "search copes with letters a PDF lost")
        check(none.text.contains("nothing in the project's files"), "search can find nothing")
        check(note.contains("outline") && note.count < 12_000 && note.contains("2: Triangle numbers"), "a large project is outlined (\(note.count) characters)")
        check(focusedNote.contains("in focus now: \"recursion notes.md\"") && focusedNote.contains("Without one the stack overflows") && focusedNote.contains("not in focus") && focusedNote.contains("2: Triangle numbers"), "focus gives those files whole and outlines the rest")
        check(goneNote == note, "a focus on files that are gone means all of them")
        check(!noteWithNotes.contains("covered recursion") && ClickyProjectFiles.notesExcerpt(of: projectWithNotes).text.contains("covered recursion"), "notes are only given when asked for")
        check((try? JSONDecoder().decode(ClickyProject.self, from: Data(savedBeforeFocusExisted.utf8)))?.focusedPaths == nil && (try? JSONDecoder().decode(ClickyProject.self, from: Data(savedBeforeFocusExisted.utf8))) != nil, "projects saved earlier still open")
        check(smallNote.contains("Without one the stack overflows"), "a small project is given whole")
        check(ClickyProjectFiles.pageNumbers(from: "3-5, 8,4,99", numberOfPages: 10) == [3, 4, 5, 8] && ClickyProjectFiles.pageNumbers(from: "x", numberOfPages: 3).isEmpty, "page numbers")
    }
    if CommandLine.arguments.count > 2 {
        let start = Date(); let lecture = await files.load(paths: [CommandLine.arguments[1]])
        print("\nloaded in \(Int(Date().timeIntervalSince(start) * 1000)) ms: \(lecture.files.map { "\($0.name) \($0.pages.count) pages, \($0.numberOfCharacters) characters" }) \(lecture.problems)")
        print(ClickyProjectFiles.search(CommandLine.arguments[2], in: lecture).text.prefix(700))
        try! JSONSerialization.data(withJSONObject: ["note": ClickyProjectFiles.contextNote(project: project, loadedFiles: lecture, otherProjects: [])]).write(to: URL(fileURLWithPath: CommandLine.arguments[0] + ".note.json"))
    }
    done.signal()
}
while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
try? FileManager.default.removeItem(at: folder); defaults.removePersistentDomain(forName: "buddy-project-test")
print(failures == 0 ? "PASS" : "FAIL"); exit(failures == 0 ? 0 : 1)
