// What is left of a reply that was cut off. Run from the repo root:
//   mkdir -p /tmp/cut && cp tools/interrupted_reply_test.swift /tmp/cut/main.swift
//   swiftc -swift-version 5 leanring-buddy/ClickyInterruptedReply.swift /tmp/cut/main.swift -o /tmp/cut/run && /tmp/cut/run
import Foundation
var failures = 0
func check(_ actual: String?, _ expected: String?, _ name: String) {
    if actual != expected { failures += 1; print("FAIL  \(name)\n  got      \(actual ?? "nil")\n  expected \(expected ?? "nil")") } else { print("ok    \(name)") }
}
// "<draw>A</draw>one is first. <draw>B</draw>two is second. three is third.<draw>C</draw>"
let text = "one is first. two is second. three is third."
func marks(_ reached: Set<String>) -> [(characterOffset: Int, rawTagText: String, wasReached: Bool)] {
    [(0, "A"), (14, "B"), (44, "C")].map { ($0.0, "<draw>\($0.1)</draw>", reached.contains($0.1)) }
}
check(ClickyInterruptedReply.partNotReached(replyText: text, sentencesHeard: ["one is first."], boardMarks: marks(["A"])),
      "<draw>B</draw>two is second. three is third.<draw>C</draw>", "cut off after the first sentence")
check(ClickyInterruptedReply.partNotReached(replyText: text, sentencesHeard: ["one is first.", "two is second."], boardMarks: marks(["A"])),
      "<draw>B</draw> three is third.<draw>C</draw>", "a drawing the voice passed but never showed comes back")
check(ClickyInterruptedReply.partNotReached(replyText: text, sentencesHeard: ["one is first.", "two is second.", "three is third."], boardMarks: marks(["A", "B", "C"])),
      nil, "nothing left")
check(ClickyInterruptedReply.partNotReached(replyText: "go on. go on. then the long explanation.", sentencesHeard: ["go on.", "go on."], boardMarks: []),
      "then the long explanation.", "a sentence said twice")
check(ClickyInterruptedReply.partNotReached(replyText: "", sentencesHeard: [], boardMarks: []), nil, "empty reply")
print(failures == 0 ? "PASS" : "FAIL"); exit(failures == 0 ? 0 : 1)
