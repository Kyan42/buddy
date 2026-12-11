//
//  ClickyChatMessenger.swift
//  leanring-buddy
//
//  Sends a message to one of the user's other AI chats and waits for the answer
//  in the background: "ask my live nation chat which concerts are available".
//
//  Two kinds of chats can be continued from this Mac, each with the maker's own
//  command line tool, so nothing is clicked on screen:
//    - Claude: Claude Code chats (terminal, and the Code tab of the Claude app),
//      with `claude --resume`.
//    - ChatGPT: the chats the ChatGPT app saves in ~/.codex, with the `codex`
//      tool inside that app, signed in as the user. A chat that is open in the
//      app belongs to the app, so then the message is put in the app's own queue
//      for that chat (`codex queue`), the app answers it there, and the answer is
//      read from the chat's file.
//  Ordinary claude.ai and chatgpt.com chats live only on those websites and have
//  no such way in.
//
//  A message only goes out when the user asked for it (CompanionManager). The
//  chat works with the permissions it already has. Tested by
//  tools/chat_messenger_test.swift.
//

import Foundation
import SQLite3

nonisolated struct ClickyOtherChat: Sendable, Equatable {
    enum App: String, Sendable { case claude, chatgpt }
    let app: App
    let id: String
    let title: String
    let lastActiveAt: Date
    let fileURL: URL
    /// The folder the chat works in.
    let folderPath: String?
    /// Claude only: how much the chat may do without asking, as the user set it.
    let permissionMode: String?

    var appName: String { app == .claude ? "Claude" : "ChatGPT" }
}

nonisolated struct ClickyChatAnswer: Sendable {
    let chat: ClickyOtherChat
    let message: String
    let text: String
    let succeeded: Bool
    let seconds: Int
    let costInDollars: Double?
}

nonisolated enum ClickyChatSearchResult: Equatable {
    case found(ClickyOtherChat)
    case several([ClickyOtherChat])
    /// There is a chat with that name, but it isn't saved on this Mac.
    case onlyElsewhere(title: String)
    case none
}

nonisolated final class ClickyChatMessenger: @unchecked Sendable {
    static let codexToolPath = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
    private static let maximumSecondsPerMessage: TimeInterval = 30 * 60
    private static let maximumCharactersOfAnswer = 8000

    private let claudeProjectsFolder: URL
    private let codexFolder: URL
    private let lock = NSLock()
    private var runningProcesses: [UUID: Process] = [:]
    /// Messages the ChatGPT app is working on, which have no process here.
    private var messagesWaitedFor: Set<UUID> = []
    private var claudeChatsByPath: [String: (modifiedAt: Date, chat: ClickyOtherChat?)] = [:]

    init(homeFolder: URL = FileManager.default.homeDirectoryForCurrentUser) {
        claudeProjectsFolder = homeFolder.appendingPathComponent(".claude/projects")
        codexFolder = homeFolder.appendingPathComponent(".codex")
    }

    // MARK: - Finding a chat

    /// "micro" finds the newest of "micro", "micro (7)" and "micro (8)": the apps
    /// number the parts of one long chat. Different chats that all fit come back
    /// as a list, for the user to choose from.
    func find(_ name: String, in app: ClickyOtherChat.App?) -> ClickyChatSearchResult {
        let wantedWords = Set(ClickyFileFinder.words(in: name)).subtracting(["chat", "my", "the", "chatgpt", "claude"])
        guard !wantedWords.isEmpty else { return .none }
        var chats: [ClickyOtherChat] = []
        var titlesElsewhere: [String] = []
        if app != .chatgpt { chats += claudeChats() }
        if app != .claude {
            let (savedHere, elsewhere) = chatGPTChats()
            chats += savedHere
            titlesElsewhere = elsewhere
        }
        func matches(_ title: String) -> Bool { wantedWords.isSubset(of: Set(ClickyFileFinder.words(in: title))) }
        var newestOfEachChat: [String: ClickyOtherChat] = [:]
        for chat in chats where matches(chat.title) {
            let key = chat.app.rawValue + Self.titleWithoutPartNumber(chat.title).lowercased()
            if let other = newestOfEachChat[key], other.lastActiveAt >= chat.lastActiveAt { continue }
            newestOfEachChat[key] = chat
        }
        let candidates = newestOfEachChat.values.sorted { $0.lastActiveAt > $1.lastActiveAt }
        // Its whole name beats a name that merely contains the words.
        let exactCandidates = candidates.filter { Set(ClickyFileFinder.words(in: Self.titleWithoutPartNumber($0.title))) == wantedWords }
        if exactCandidates.count == 1 { return .found(exactCandidates[0]) }
        if candidates.count == 1 { return .found(candidates[0]) }
        if candidates.count > 1 { return .several(Array(candidates.prefix(6))) }
        return titlesElsewhere.first(where: matches).map { .onlyElsewhere(title: $0) } ?? .none
    }

    static func titleWithoutPartNumber(_ title: String) -> String {
        return title.replacingOccurrences(of: #"\s*\(\d+\)\s*$"#, with: "", options: .regularExpression)
    }

    private func claudeChats() -> [ClickyOtherChat] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: claudeProjectsFolder, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "jsonl" }.compactMap(claudeChat(at:))
        }
    }

    private func claudeChat(at fileURL: URL) -> ClickyOtherChat? {
        guard let modifiedAt = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
        if let known = lock.withLock({ claudeChatsByPath[fileURL.path] }), known.modifiedAt == modifiedAt { return known.chat }
        var chat: ClickyOtherChat?
        if let fileData = try? Data(contentsOf: fileURL, options: .mappedIfSafe) {
            // Files can be hundreds of megabytes, so only the lines that matter are parsed.
            func lastLine(containing marker: String) -> [String: Any]? {
                guard let markerRange = fileData.range(of: Data(marker.utf8), options: .backwards) else { return nil }
                let newline = UInt8(ascii: "\n")
                let lineStart = fileData[..<markerRange.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? fileData.startIndex
                let lineEnd = fileData[markerRange.upperBound...].firstIndex(of: newline) ?? fileData.endIndex
                return (try? JSONSerialization.jsonObject(with: fileData[lineStart..<lineEnd])) as? [String: Any]
            }
            let title = lastLine(containing: "\"type\":\"custom-title\"")?["customTitle"] as? String
                ?? lastLine(containing: "\"type\":\"ai-title\"")?["aiTitle"] as? String
            if let title, !title.isEmpty {
                chat = ClickyOtherChat(
                    app: .claude, id: fileURL.deletingPathExtension().lastPathComponent, title: title, lastActiveAt: modifiedAt, fileURL: fileURL,
                    folderPath: lastLine(containing: "\"cwd\":\"")?["cwd"] as? String,
                    permissionMode: lastLine(containing: "\"permissionMode\":\"")?["permissionMode"] as? String
                )
            }
        }
        lock.withLock { claudeChatsByPath[fileURL.path] = (modifiedAt, chat) }
        return chat
    }

    private func chatGPTChats() -> (savedHere: [ClickyOtherChat], titlesElsewhere: [String]) {
        guard let indexText = try? String(contentsOf: codexFolder.appendingPathComponent("session_index.jsonl"), encoding: .utf8) else { return ([], []) }
        var titlesByID: [String: String] = [:]
        for line in indexText.split(separator: "\n") {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = entry["id"] as? String, let title = entry["thread_name"] as? String else { continue }
            titlesByID[id] = title
        }
        var fileURLsByID: [String: URL] = [:]
        let enumerator = FileManager.default.enumerator(at: codexFolder.appendingPathComponent("sessions"), includingPropertiesForKeys: [.contentModificationDateKey])
        while let fileURL = enumerator?.nextObject() as? URL {
            // The app compresses chats that haven't been used for a while (.jsonl.zst).
            let fileName = fileURL.lastPathComponent
            guard let suffix = [".jsonl", ".jsonl.zst"].first(where: { fileName.hasSuffix($0) }) else { continue }
            fileURLsByID[String(fileName.dropLast(suffix.count).suffix(36))] = fileURL
        }
        let folderPathsByID = chatGPTFolderPaths()
        let savedHere = titlesByID.compactMap { id, title -> ClickyOtherChat? in
            guard let fileURL = fileURLsByID[id],
                  let modifiedAt = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return ClickyOtherChat(app: .chatgpt, id: id, title: title, lastActiveAt: modifiedAt, fileURL: fileURL, folderPath: folderPathsByID[id], permissionMode: nil)
        }
        return (savedHere, titlesByID.filter { fileURLsByID[$0.key] == nil }.map { $0.value })
    }

    /// Which folder each chat works in, from the app's own list of chats.
    private func chatGPTFolderPaths() -> [String: String] {
        let databaseNames = ((try? FileManager.default.contentsOfDirectory(atPath: codexFolder.path)) ?? [])
            .filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
        guard let databaseName = databaseNames.first else { return [:] }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(codexFolder.appendingPathComponent(databaseName).path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [:] }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "SELECT id, cwd FROM threads", -1, &statement, nil) == SQLITE_OK else { return [:] }
        var folderPathsByID: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            if let id = sqlite3_column_text(statement, 0), let folderPath = sqlite3_column_text(statement, 1) {
                folderPathsByID[String(cString: id)] = String(cString: folderPath)
            }
        }
        return folderPathsByID
    }

    // MARK: - Sending

    /// Continues the chat with this message and returns its answer. Can take
    /// minutes. `claudePath` and `claudeEnvironment` are the ones Buddy itself uses.
    func send(
        _ message: String, to chat: ClickyOtherChat, claudePath: String, claudeEnvironment: [String: String]
    ) async -> ClickyChatAnswer {
        let startDate = Date()
        func answer(_ text: String, succeeded: Bool, cost: Double? = nil) -> ClickyChatAnswer {
            return ClickyChatAnswer(
                chat: chat, message: message, text: String(text.prefix(Self.maximumCharactersOfAnswer)), succeeded: succeeded,
                seconds: Int(Date().timeIntervalSince(startDate)), costInDollars: cost
            )
        }
        let folder = chat.folderPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? NSHomeDirectory()
        // The message goes in through standard input, so one that starts with a
        // dash can't be taken for an option.
        switch chat.app {
        case .claude:
            var arguments = ["--print", "--resume", chat.id, "--output-format", "json"]
            if let permissionMode = chat.permissionMode { arguments += ["--permission-mode", permissionMode] }
            let result = await run(claudePath, arguments, environment: claudeEnvironment, folder: folder, input: message)
            guard let reply = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any] else {
                return answer(Self.shortReason(result), succeeded: false)
            }
            let hasFailed = reply["is_error"] as? Bool ?? (result.status != 0)
            return answer(reply["result"] as? String ?? Self.shortReason(result), succeeded: !hasFailed, cost: reply["total_cost_usd"] as? Double)
        case .chatgpt:
            guard FileManager.default.isExecutableFile(atPath: Self.codexToolPath) else { return answer("the chatgpt app isn't installed.", succeeded: false) }
            let answerFile = FileManager.default.temporaryDirectory.appendingPathComponent("buddy-chat-\(UUID().uuidString).txt")
            defer { try? FileManager.default.removeItem(at: answerFile) }
            var environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"]
            for name in ["USER", "LOGNAME", "LANG", "TMPDIR"] { environment[name] = ProcessInfo.processInfo.environment[name] }
            let result = await run(
                Self.codexToolPath, ["exec", "resume", "--skip-git-repo-check", "--output-last-message", answerFile.path, chat.id, "-"],
                environment: environment, folder: folder, input: message
            )
            if result.error.contains("already has an active writer") || result.output.contains("already has an active writer") {
                return await sendThroughOpenApp(message, to: chat, environment: environment, folder: folder, answer: { answer($0, succeeded: $1) })
            }
            let answerText = (try? String(contentsOf: answerFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return answerText.isEmpty ? answer(Self.shortReason(result), succeeded: false) : answer(answerText, succeeded: result.status == 0)
        }
    }

    /// The chat is open in the ChatGPT app: give the app the message and wait for
    /// it to write the answer in the chat.
    private func sendThroughOpenApp(
        _ message: String, to chat: ClickyOtherChat, environment: [String: String], folder: String,
        answer: (_ text: String, _ succeeded: Bool) -> ClickyChatAnswer
    ) async -> ClickyChatAnswer {
        guard let chatFile = try? FileHandle(forReadingFrom: chat.fileURL), (try? chatFile.seekToEnd()) != nil else {
            return answer("its file couldn't be read.", false)
        }
        defer { try? chatFile.close() }
        // One argument with "=", so a message that starts with a dash isn't an option.
        let queueing = await run(
            Self.codexToolPath, ["queue", "--thread", chat.id, "--message=\(message)"], environment: environment, folder: folder, input: ""
        )
        guard queueing.status == 0 else { return answer(Self.shortReason(queueing), false) }

        let waitID = UUID()
        _ = lock.withLock { messagesWaitedFor.insert(waitID) }
        defer { _ = lock.withLock { messagesWaitedFor.remove(waitID) } }
        var reader = ClickyChatGPTAnswerReader(message: message)
        let startDate = Date()
        while Date().timeIntervalSince(startDate) < Self.maximumSecondsPerMessage {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let newData = try? chatFile.readToEnd(), let outcome = reader.read(newData) {
                switch outcome {
                case .answered(let text): return answer(text, true)
                case .stopped: return answer("it was stopped in the chatgpt app.", false)
                }
            }
            guard lock.withLock({ messagesWaitedFor.contains(waitID) }) else {
                return answer("you stopped waiting for it. the chat may still be working: they can stop it in the chatgpt app.", false)
            }
        }
        return answer(
            reader.hasSeenMessage ? "it's still working after half an hour. the answer will be in the chat." : "the message is in the chat's queue, but the chatgpt app hasn't started on it.", false
        )
    }

    /// Stops everything that is still working. Returns how many there were.
    @discardableResult
    func stopAll() -> Int {
        let (processes, numberWaitedFor) = lock.withLock { () -> ([Process], Int) in
            defer { messagesWaitedFor.removeAll() }
            return (Array(runningProcesses.values), messagesWaitedFor.count)
        }
        processes.forEach { $0.terminate() }
        return processes.count + numberWaitedFor
    }

    private static func shortReason(_ result: (output: String, error: String, status: Int32)) -> String {
        if result.status == SIGTERM { return "it was stopped." }
        let lastLine = (result.error + "\n" + result.output).split(separator: "\n").last.map(String.init) ?? "it gave no answer."
        return String(lastLine.prefix(300))
    }

    private func run(
        _ toolPath: String, _ arguments: [String], environment: [String: String], folder: String, input: String
    ) async -> (output: String, error: String, status: Int32) {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: toolPath)
                process.arguments = arguments
                process.environment = environment
                process.currentDirectoryURL = URL(fileURLWithPath: folder)
                let inputPipe = Pipe(), outputPipe = Pipe(), errorPipe = Pipe()
                process.standardInput = inputPipe
                process.standardOutput = outputPipe
                process.standardError = errorPipe
                let jobID = UUID()
                do { try process.run() } catch {
                    continuation.resume(returning: ("", error.localizedDescription, -1))
                    return
                }
                self.lock.withLock { self.runningProcesses[jobID] = process }
                let timeLimit = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.maximumSecondsPerMessage, execute: timeLimit)
                try? inputPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                try? inputPipe.fileHandleForWriting.close()
                // Both are read at once: a full pipe nobody reads would stop the tool.
                var errorData = Data()
                let errorReading = DispatchGroup()
                DispatchQueue.global(qos: .utility).async(group: errorReading) { errorData = errorPipe.fileHandleForReading.readDataToEndOfFile() }
                let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
                errorReading.wait()
                process.waitUntilExit()
                timeLimit.cancel()
                self.lock.withLock { self.runningProcesses[jobID] = nil }
                continuation.resume(returning: (String(decoding: outputData, as: UTF8.self), String(decoding: errorData, as: UTF8.self), process.terminationStatus))
            }
        }
    }
}

/// Follows a ChatGPT chat's file while the app works, and picks out the answer to
/// one message. The chat may first finish something else, or get other messages.
nonisolated struct ClickyChatGPTAnswerReader {
    enum Outcome: Equatable { case answered(String), stopped }

    private let message: String
    private var unfinishedLine = Data()
    private var currentTurnID: String?
    private var turnIDOfMessage: String?
    var hasSeenMessage: Bool { turnIDOfMessage != nil }

    init(message: String) {
        self.message = message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Feed what was added to the file. Returns the outcome once there is one.
    mutating func read(_ newData: Data) -> Outcome? {
        unfinishedLine.append(newData)
        while let newlineIndex = unfinishedLine.firstIndex(of: UInt8(ascii: "\n")) {
            let line = Data(unfinishedLine[..<newlineIndex])
            unfinishedLine = Data(unfinishedLine[(newlineIndex + 1)...])
            guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let payload = entry["payload"] as? [String: Any], let type = payload["type"] as? String else { continue }
            switch type {
            case "task_started":
                currentTurnID = payload["turn_id"] as? String
            case "message" where payload["role"] as? String == "user":
                let texts = (payload["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                if turnIDOfMessage == nil, texts.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == message }) {
                    turnIDOfMessage = currentTurnID
                }
            case "task_complete" where turnIDOfMessage != nil && payload["turn_id"] as? String == turnIDOfMessage:
                return .answered(payload["last_agent_message"] as? String ?? "it finished without saying anything.")
            case "turn_aborted" where turnIDOfMessage != nil && (payload["turn_id"] as? String ?? turnIDOfMessage) == turnIDOfMessage:
                return .stopped
            default:
                break
            }
        }
        return nil
    }
}
