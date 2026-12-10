//
//  ClickyFeedbackLog.swift
//  leanring-buddy
//
//  A lasting, readable list of what the user tells Buddy about Buddy: "slow
//  down", "explain that more", "draw it first", "I wish you could...". The
//  diagnostic log has every question in it, but it is hard to read and is
//  deleted after 30 days. This one is for going back to later and deciding what
//  to change.
//
//  Claude writes <feedback kind="depth" note="..."/> when it hears some. Entries
//  go to feedback.jsonl, and feedback.md is written from it: what keeps coming
//  up this week on top, then every entry, newest first. Both stay on this Mac,
//  next to the memory notes.
//
//  Tested by tools/feedback_log_test.swift.
//

import Foundation

nonisolated struct ClickyFeedbackEntry: Codable, Sendable {
    let date: Date
    let kind: String
    let note: String
    let userSaid: String
    let model: String
    let effort: String
    let pace: String
}

nonisolated final class ClickyFeedbackLog: @unchecked Sendable {
    /// What feedback can be about, and how feedback.md calls it.
    static let kinds: [(name: String, title: String)] = [
        ("depth", "Wants more explanation"),
        ("short", "Wants shorter answers"),
        ("pace", "Too fast or too slow"),
        ("clarity", "Didn't understand"),
        ("drawing", "Drawing and the board"),
        ("voice", "How it sounds"),
        ("wrong", "Got something wrong"),
        ("bug", "Something broke"),
        ("wish", "Wishes for new features"),
        ("praise", "Liked it"),
        ("other", "Other"),
    ]
    private static let daysThatCountAsRecent = 7.0
    private static let numberThatMakesAPattern = 3

    let readableFileURL: URL
    private let entriesFileURL: URL
    private let queue = DispatchQueue(label: "clicky.feedback.log")

    init(directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/buddy-memory")) {
        readableFileURL = directoryURL.appendingPathComponent("feedback.md")
        entriesFileURL = directoryURL.appendingPathComponent("feedback.jsonl")
    }

    func add(_ entry: ClickyFeedbackEntry) {
        queue.sync {
            let knownKind = Self.kinds.contains { $0.name == entry.kind } ? entry.kind : "other"
            let checkedEntry = ClickyFeedbackEntry(
                date: entry.date, kind: knownKind, note: Self.oneLine(entry.note, limit: 300),
                userSaid: Self.oneLine(entry.userSaid, limit: 500),
                model: entry.model, effort: entry.effort, pace: entry.pace
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var entryLine = try? encoder.encode(checkedEntry) else { return }
            entryLine.append(UInt8(ascii: "\n"))
            try? FileManager.default.createDirectory(at: entriesFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let fileHandle = try? FileHandle(forWritingTo: entriesFileURL) {
                defer { try? fileHandle.close() }
                _ = try? fileHandle.seekToEnd()
                try? fileHandle.write(contentsOf: entryLine)
            } else {
                try? entryLine.write(to: entriesFileURL)
            }
            writeReadableFile(now: entry.date)
        }
    }

    /// Makes sure there is a file to open, also before the first entry.
    func createReadableFile() {
        queue.sync { writeReadableFile(now: Date()) }
    }

    /// What has come up again and again this week, for Claude to take to heart
    /// without being told once more. Nil when nothing has.
    func patternsNoteForClaude(now: Date = Date()) -> String? {
        let patterns = queue.sync { recentPatterns(in: loadEntries(), now: now) }
            .filter { $0.kind != "praise" && $0.kind != "wish" }
        guard !patterns.isEmpty else { return nil }
        let patternLines = patterns.map { "- \($0.title.lowercased()) (\($0.entries.count) times; latest: \($0.entries[0].note))" }
        return "(feedback they keep having to repeat to you this week, so take it into account without being asked:\n"
            + patternLines.joined(separator: "\n") + ")"
    }

    // MARK: - Private (on the queue)

    private struct Pattern {
        let kind: String
        let title: String
        /// Newest first.
        let entries: [ClickyFeedbackEntry]
    }

    private func loadEntries() -> [ClickyFeedbackEntry] {
        guard let fileText = try? String(contentsOf: entriesFileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return fileText.split(separator: "\n").compactMap { try? decoder.decode(ClickyFeedbackEntry.self, from: Data($0.utf8)) }
            .sorted { $0.date > $1.date }
    }

    private func recentPatterns(in entries: [ClickyFeedbackEntry], now: Date) -> [Pattern] {
        let recentEntries = entries.filter { now.timeIntervalSince($0.date) < Self.daysThatCountAsRecent * 86_400 }
        return Self.kinds.compactMap { kind in
            let entriesOfKind = recentEntries.filter { $0.kind == kind.name }
            guard entriesOfKind.count >= Self.numberThatMakesAPattern else { return nil }
            return Pattern(kind: kind.name, title: kind.title, entries: entriesOfKind)
        }.sorted { $0.entries.count > $1.entries.count }
    }

    private func writeReadableFile(now: Date) {
        let entries = loadEntries()
        var lines = [
            "# What you've told Buddy about Buddy", "",
            "Buddy adds to this when you comment on how it works. It stays on this Mac. Changes made by hand are overwritten by the next entry.", "",
            "## Keeps coming up (last 7 days)", "",
        ]
        let patterns = recentPatterns(in: entries, now: now)
        if patterns.isEmpty {
            lines.append("Nothing has come up three times yet.")
        }
        for pattern in patterns {
            lines.append("- **\(pattern.title)**: \(pattern.entries.count) times. Latest: \(pattern.entries[0].note)")
            if let suggestion = Self.suggestion(for: pattern) { lines.append("  - Try: \(suggestion)") }
        }
        lines += ["", "## Everything, newest first", ""]
        if entries.isEmpty { lines.append("Nothing yet.") }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "MMM d, h:mm a"
        for entry in entries {
            let title = Self.kinds.first { $0.name == entry.kind }?.title ?? "Other"
            lines.append("- **\(dateFormatter.string(from: entry.date)), \(title):** \(entry.note)")
            lines.append("  - You said: \"\(entry.userSaid)\"")
            lines.append("  - Settings: \(entry.model), effort \(entry.effort), pace \(entry.pace)")
        }
        try? FileManager.default.createDirectory(at: readableFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + "\n").write(to: readableFileURL, atomically: true, encoding: .utf8)
    }

    /// A setting worth trying when the same thing keeps coming up.
    private static func suggestion(for pattern: Pattern) -> String? {
        let settingsAtTheTime = pattern.entries[0]
        switch pattern.kind {
        case "depth", "clarity", "wrong":
            if settingsAtTheTime.model.contains("sonnet") { return "the Opus model (it was on Sonnet)." }
            if settingsAtTheTime.effort == "low" { return "Effort: Medium. It thinks longer before answering (it was on Low)." }
            return nil
        case "pace":
            return settingsAtTheTime.pace == "slow" ? nil : "the Pace setting (it was on \(settingsAtTheTime.pace.capitalized))."
        default:
            return nil
        }
    }

    private static func oneLine(_ text: String, limit: Int) -> String {
        let singleLine = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return singleLine.count > limit ? String(singleLine.prefix(limit)) + "..." : singleLine
    }
}
