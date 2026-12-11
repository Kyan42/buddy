// Finding other chats by name. Sends nothing unless asked to. Run from the repo root:
//   mkdir -p /tmp/chat && cp tools/chat_messenger_test.swift /tmp/chat/main.swift
//   swiftc -swift-version 5 leanring-buddy/ClickyChatMessenger.swift leanring-buddy/ClickyFileFinder.swift leanring-buddy/ClickyProjectFiles.swift leanring-buddy/ClickyProjectStore.swift /tmp/chat/main.swift -o /tmp/chat/run
//   /tmp/chat/run ["live nation" "micro" ...]      # also looks these up among the chats on this Mac
import Foundation
var failures = 0
func check(_ condition: Bool, _ name: String) { if !condition { failures += 1 }; print((condition ? "ok    " : "FAIL  ") + name) }
let home = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
func write(_ path: String, _ text: String, daysAgo: Double) { let url = home.appendingPathComponent(path); try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); try! text.write(to: url, atomically: true, encoding: .utf8); try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86400)], ofItemAtPath: url.path) }
func id(_ n: Int) -> String { String(format: "00000000-0000-0000-0000-%012d", n) }
write(".claude/projects/a/\(id(1)).jsonl", "{\"type\":\"ai-title\",\"aiTitle\":\"Old name\"}\n{\"type\":\"user\",\"cwd\":\"/tmp/show\",\"permissionMode\":\"plan\"}\n{\"type\":\"ai-title\",\"aiTitle\":\"Live Nation concert scraper\"}\n{\"type\":\"user\",\"cwd\":\"/tmp/show\",\"permissionMode\":\"auto\"}\n", daysAgo: 3)
write(".claude/projects/b/\(id(2)).jsonl", "{\"type\":\"ai-title\",\"aiTitle\":\"x\"}\n{\"type\":\"custom-title\",\"customTitle\":\"Canvas helper\"}\n", daysAgo: 1)
write(".claude/projects/b/\(id(3)).jsonl", "{\"type\":\"user\"}\n", daysAgo: 1)
write(".codex/session_index.jsonl", [(11, "micro (7)"), (12, "micro (8)"), (13, "Connect Canvas for school updates (2)"), (14, "Map Live Nation concert workflow"), (15, "microphone test"), (16, "first name"), (17, "Old packed chat")].map { "{\"id\":\"\(id($0.0))\",\"thread_name\":\"\($0.1)\"}" }.joined(separator: "\n") + "\n{\"id\":\"\(id(16))\",\"thread_name\":\"Resume edits\"}\n", daysAgo: 0)
for (n, days) in [(11, 5.0), (12, 1.0), (13, 2.0), (15, 0.1), (16, 4.0)] { write(".codex/sessions/2026/12/10/rollout-2026-12-10T00-00-00-\(id(n)).jsonl", "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id(n))\",\"cwd\":\"/tmp/work\"}}\n", daysAgo: days) }
write(".codex/sessions/2026/10/01/rollout-2026-10-01T00-00-00-\(id(17)).jsonl.zst", "packed", daysAgo: 60)
let messenger = ClickyChatMessenger(homeFolder: home)
func found(_ name: String, _ app: ClickyOtherChat.App? = nil) -> String { switch messenger.find(name, in: app) { case .found(let c): return c.title; case .several(let c): return "several: " + c.map { $0.title }.joined(separator: ", "); case .onlyElsewhere(let t): return "elsewhere: " + t; case .none: return "none" } }
check(found("micro") == "micro (8)", "the newest part of a numbered chat, not a name that contains it: \(found("micro"))")
check(found("my live nation chat") == "Live Nation concert scraper", "by part of its name, with its latest title: \(found("my live nation chat"))")
check(found("live nation", .chatgpt) == "elsewhere: Map Live Nation concert workflow", "says when it isn't saved here")
check(found("canvas").hasPrefix("several: Canvas helper, Connect Canvas"), "asks when different chats fit: \(found("canvas"))")
check(found("canvas", .chatgpt) == "Connect Canvas for school updates (2)", "the app narrows it down")
check(found("old packed") == "Old packed chat", "chats the app has compressed")
check(found("resume edits") == "Resume edits" && found("first name") == "none" && found("biology") == "none" && found("my chat") == "none", "renamed, unknown and empty names")
if case .found(let chat) = messenger.find("live nation", in: .claude) { check(chat.permissionMode == "auto" && chat.folderPath == "/tmp/show" && chat.id == id(1), "its folder and its own permission setting") } else { check(false, "live nation") }
func line(_ payload: String) -> String { "{\"type\":\"x\",\"payload\":\(payload)}\n" }
func turn(_ id: String, _ says: String, _ ends: String) -> String { line("{\"type\":\"task_started\",\"turn_id\":\"\(id)\"}") + line("{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"\(says)\"}]}") + line(ends) }
let chatText = line("{\"type\":\"task_complete\",\"turn_id\":\"t0\",\"last_agent_message\":\"older\"}") + turn("t1", "something else", "{\"type\":\"task_complete\",\"turn_id\":\"t1\",\"last_agent_message\":\"not this\"}") + turn("t2", "which concerts?", "{\"type\":\"task_complete\",\"turn_id\":\"t2\",\"last_agent_message\":\"caf\u{e9} show\"}")
var outcomes: Set<String> = []
for size in [1, 7, 64, 5000] { var reader = ClickyChatGPTAnswerReader(message: " which concerts? "); let bytes = Data(chatText.utf8); var outcome: ClickyChatGPTAnswerReader.Outcome?; for start in stride(from: 0, to: bytes.count, by: size) where outcome == nil { outcome = reader.read(bytes[start..<min(start + size, bytes.count)]) }; outcomes.insert("\(outcome.map { "\($0)" } ?? "nothing")") }
check(outcomes == ["answered(\"caf\u{e9} show\")"], "finds the answer to this message among others, in pieces of any size: \(outcomes)")
var stoppedReader = ClickyChatGPTAnswerReader(message: "hi"); check(stoppedReader.read(Data(turn("t1", "hi", "{\"type\":\"turn_aborted\",\"turn_id\":\"t1\"}").utf8)) == .stopped, "stopped in the app")
try? FileManager.default.removeItem(at: home)
let real = ClickyChatMessenger()
for name in CommandLine.arguments.dropFirst() { let start = Date(); print("\n\"\(name)\":"); switch real.find(name, in: nil) { case .found(let c): print("  \(c.appName): \(c.title) | \(c.permissionMode ?? "-") | folder \(c.folderPath ?? "-")"); case .several(let c): c.forEach { print("  one of \($0.appName): \($0.title)") }; case .onlyElsewhere(let t): print("  not saved here: \(t)"); case .none: print("  none") }; print("  \(Int(Date().timeIntervalSince(start) * 1000)) ms") }
print(failures == 0 ? "PASS" : "FAIL"); exit(failures == 0 ? 0 : 1)
