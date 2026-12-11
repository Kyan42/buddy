// Finding files by name. Run from the repo root:
//   mkdir -p /tmp/find && cp tools/file_finder_test.swift /tmp/find/main.swift
//   swiftc -swift-version 5 leanring-buddy/ClickyFileFinder.swift leanring-buddy/ClickyProjectFiles.swift leanring-buddy/ClickyProjectStore.swift /tmp/find/main.swift -o /tmp/find/run
//   /tmp/find/run ["mgmt 148 | financial institutions"]     # with a query: also searches this Mac
import Foundation
var failures = 0
func check(_ condition: Bool, _ name: String) { if !condition { failures += 1 }; print((condition ? "ok    " : "FAIL  ") + name) }
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("finder-\(UUID().uuidString)")
func write(_ path: String, _ text: String = "x") { let url = folder.appendingPathComponent(path); try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); try! text.write(to: url, atomically: true, encoding: .utf8) }
write("Slides/Financial Institutions(MGMT 148)-Lesson07_Liquidity.pdf"); write("Slides/Financial Institutions(MGMT 148)-Lesson08_Rates.pdf")
write("MGMT 148/notes.txt"); write("MGMT-146A/week 1.pdf"); write("mgmt1480.pdf"); write("photo 148 mgmt.zip"); write("node_modules/mgmt 148.txt"); write(".secret/mgmt 148.txt")
write("again/Financial Institutions(MGMT 148)-Lesson07_Liquidity.pdf")
func names(_ query: String) -> Set<String> { Set(ClickyFileFinder.find(query, in: [folder]).files.map { ($0.path as NSString).lastPathComponent }) }
check(ClickyFileFinder.words(in: "Lesson07_IntRate (MGMT 146A)") == ["lesson", "7", "intrate", "mgmt", "146", "a"], "names become words")
check(names("MGMT 148").count == 3 && names("mgmt 148").contains("notes.txt"), "by name and by folder, copies once, no skipped folders: \(names("mgmt 148"))")
check(names("mgmt 146a") == ["week 1.pdf"], "146A")
check(names("mgmt 148 lesson 7") == ["Financial Institutions(MGMT 148)-Lesson07_Liquidity.pdf"], "lesson 7 is Lesson07")
check(names("biology | mgmt 146a | nothing").count == 1 && names("biology").isEmpty && names(" | ").isEmpty, "either phrase, or nothing")
let found148 = ClickyFileFinder.find("mgmt 148", in: [folder]).files, folder148 = ClickyFileFinder.folders(of: found148).first { $0.files.count > 1 || $0.path.hasSuffix("Slides") }!
check(ClickyFileFinder.pathsByID(of: found148)[folder148.id]?.count == folder148.files.count && folder148.id.hasPrefix("d"), "a folder's id stands for its files")
let missing = ClickyFileFinder.find("x", in: [folder.appendingPathComponent("gone")])
check(missing.foldersThatCouldNotBeRead == ["gone"] && ClickyFileFinder.note(for: "x", files: [], foldersThatCouldNotBeRead: ["gone"]).contains("didn't let you look in gone"), "says when it may not look")
let note = ClickyFileFinder.note(for: "mgmt 148", files: ClickyFileFinder.find("mgmt 148", in: [folder]).files, foldersThatCouldNotBeRead: [])
check(note.contains("nothing has been added") && note.contains("Lesson08_Rates.pdf") && note.hasSuffix(")"), "the note for Claude")
try? FileManager.default.removeItem(at: folder)
if CommandLine.arguments.count > 1 { let start = Date(); let found = ClickyFileFinder.find(CommandLine.arguments[1]); print("\n\(found.files.count) files in \(Int(Date().timeIntervalSince(start) * 1000)) ms\n" + ClickyFileFinder.note(for: CommandLine.arguments[1], files: found.files, foldersThatCouldNotBeRead: found.foldersThatCouldNotBeRead)) }
print(failures == 0 ? "PASS" : "FAIL"); exit(failures == 0 ? 0 : 1)
