// The feedback list. Run from the repo root:
//   mkdir -p /tmp/fb && cp tools/feedback_log_test.swift /tmp/fb/main.swift
//   swiftc -swift-version 5 leanring-buddy/ClickyFeedbackLog.swift /tmp/fb/main.swift -o /tmp/fb/run && /tmp/fb/run
import Foundation
var failures = 0
func check(_ condition: Bool, _ name: String) { if !condition { failures += 1 }; print((condition ? "ok    " : "FAIL  ") + name) }
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-test-\(UUID().uuidString)")
let log = ClickyFeedbackLog(directoryURL: directory)
func readable() -> String { (try? String(contentsOf: log.readableFileURL, encoding: .utf8)) ?? "" }
let now = Date()
func add(_ kind: String, _ note: String, daysAgo: Double, effort: String = "low") {
    log.add(ClickyFeedbackEntry(date: now.addingTimeInterval(-daysAgo * 86400), kind: kind, note: note, userSaid: "i said\n\(note)", model: "claude-opus-5-5", effort: effort, pace: "normal"))
}
log.createReadableFile()
check(readable().contains("Nothing yet."), "opens before the first entry")
add("depth", "old one", daysAgo: 20); add("depth", "explain the base case", daysAgo: 2); add("depth", "explain n minus one", daysAgo: 1)
check(log.patternsNoteForClaude(now: now) == nil, "two this week is not a pattern")
add("depth", "why do we do this", daysAgo: 0); add("wish", "a", daysAgo: 0); add("wish", "b", daysAgo: 0); add("wish", "c", daysAgo: 0); add("nonsense", "odd", daysAgo: 0)
let note = log.patternsNoteForClaude(now: now) ?? ""
check(note.contains("3 times") && note.contains("why do we do this") && !note.contains("wish"), "three this week is a pattern, wishes are not complaints")
check(readable().contains("**Wants more explanation**: 3 times") && readable().contains("Effort: Medium"), "the list suggests a setting")
check(readable().contains("Other:** odd") && readable().contains("old one") && readable().contains("i said explain the base case"), "everything is in the list, on one line each")
check(readable().range(of: "why do we do this", options: .backwards)!.lowerBound < readable().range(of: "old one")!.lowerBound, "newest first")
try? FileManager.default.removeItem(at: directory)
print(failures == 0 ? "PASS" : "FAIL"); exit(failures == 0 ? 0 : 1)
