// Tests hands-free conversation without a microphone. Run from the repo root:
//   mkdir -p /tmp/turntest && cp tools/conversation_turn_detector_test.swift /tmp/turntest/main.swift
//   swiftc -swift-version 5 leanring-buddy/ClickyConversationTurnDetector.swift /tmp/turntest/main.swift -o /tmp/turntest/run
//   say -o /tmp/turntest/a.wav --data-format=LEI16@16000 "can you explain the second figure"
//   /tmp/turntest/run /tmp/turntest/a.wav        # prints PASS or FAIL
import Foundation

var numberOfFailures = 0
func check(_ condition: Bool, _ description: String) {
    if !condition { numberOfFailures += 1 }
    print((condition ? "ok    " : "FAIL  ") + description)
}

// MARK: words
typealias Words = ClickyConversationWords
let buddySentence = "so area of three calls area of two, and that one waits until it knows the area of one. then it adds its own row."
func heard(_ text: String) -> String? { Words.userSpeech(inTextHeardWhileBuddyTalked: text, buddyIsSaying: buddySentence) }
check(heard("area of three calls area of two") == nil, "Buddy's own voice does not interrupt")
check(heard("Area of three calls area of too, and that one weights until it knows.") == nil, "Buddy's own voice, partly misheard")
check(heard("Then it adds its own row.") == nil, "Buddy's last sentence")
check(heard("Area of 3 calls area of 2.") == nil, "Buddy's numbers written as digits")
check(heard("area of free calls the area too and that one wait until it nose the area of one") == nil, "Buddy's voice, badly misheard")
check(heard("Mm-hmm.") == nil, "mm-hmm does not interrupt")
check(heard("Yeah, okay.") == nil, "yeah okay does not interrupt")
check(heard("row") == nil && heard("rose") == nil, "a stray word does not interrupt")
check(heard("Stop.") == "Stop.", "stop interrupts")
check(heard("Why?") == "Why?", "why interrupts")
check(heard("Wait, what does that mean?") == "Wait, what does that mean?", "a question interrupts")
check(heard("what is the area of one") != nil, "a question that reuses Buddy's words interrupts")
check(heard("waits until it knows the area of one hold on can you go back") == "hold on can you go back", "Buddy's words are cut off the front")
check(heard("") == nil && heard("...") == nil, "nothing heard")
check(Words.userSpeech(inTextHeardWhileBuddyTalked: "go back please", buddyIsSaying: "") == "go back please", "no known Buddy text")
check(Words.isCommandToGoQuiet("Stop talking.") && Words.isCommandToGoQuiet("Never mind!") && Words.isCommandToGoQuiet("Wait, wait."), "quiet commands")
for command in ["Okay, good. Stop talking please, thank you.", "Stop talking to it.", "stop", "Buddy, can you stop talking for a second?", "Stop, stop, stop!", "That's enough, thanks."] {
    check(Words.isCommandToGoQuiet(command), "goes quiet: " + command)
}
for question in ["Don't stop.", "Why did you stop talking?", "Okay, thank you.", "Wait, what does that line do?", "Stop talking about recursion and show me the loop.", "What is a stop codon?", "Can you pause the video?", ""] {
    check(!Words.isCommandToGoQuiet(question), "still answered: " + question)
}
check(!Words.isCommandToGoQuiet("stop at the second line"), "a sentence with stop in it is a question")
check(Words.soundsUnfinished("Can you explain the.") && Words.soundsUnfinished("I want to know if,") && Words.soundsUnfinished("so um"), "unfinished sentences")
check(!Words.soundsUnfinished("Can you explain this?") && !Words.soundsUnfinished("Explain recursion."), "finished sentences")

// MARK: audio
func silence(_ seconds: Double, noise: Double = 0) -> Data {
    var data = Data()
    for _ in 0..<Int(seconds * 16000) {
        withUnsafeBytes(of: Int16(Double.random(in: -1...1) * noise * 32767).littleEndian) { data.append(contentsOf: $0) }
    }
    return data
}
func names(_ audio: Data, chunk: Int) -> [ClickyConversationTurnEvent] {
    var detector = ClickyConversationTurnDetector(); var events: [ClickyConversationTurnEvent] = []; var position = 0
    while position < audio.count {
        events += detector.consume(audio.subdata(in: position..<min(position + chunk, audio.count))); position += chunk
    }
    return events.filter { $0 != .speechContinuing }
}
let oneTurn: [ClickyConversationTurnEvent] = [.speechStarted, .pausedAfterSpeech, .longPauseAfterSpeech]
check(names(silence(5), chunk: 2048).isEmpty, "silence is not speech")
check(names(silence(5, noise: 0.005), chunk: 2048).isEmpty, "a quiet fan is not speech")
let click = silence(1) + silence(0.06, noise: 0.5) + silence(2)
check(!names(click, chunk: 2048).contains(.pausedAfterSpeech), "a click is not speech")
let fanStarts = names(silence(2, noise: 0.002) + silence(12, noise: 0.04), chunk: 2048)
check(fanStarts.filter { $0 == .speechStarted }.count <= 1, "a fan coming on does not keep starting turns")
for path in CommandLine.arguments.dropFirst() {
    let file = try! Data(contentsOf: URL(fileURLWithPath: path))
    let speech = file.subdata(in: (file.range(of: Data("data".utf8))!.upperBound + 4)..<file.count)
    for chunk in [1, 333, 743, 2048, 9600] where chunk > 1 || speech.count < 100_000 {
        check(names(silence(1) + speech + silence(3), chunk: chunk) == oneTurn, "one turn, chunks of \(chunk)")
    }
    check(names(silence(1) + speech + silence(1) + speech + silence(3), chunk: 2048)
        == [.speechStarted, .pausedAfterSpeech, .speechResumed, .pausedAfterSpeech, .longPauseAfterSpeech], "a thinking pause stays one turn")
    var detector = ClickyConversationTurnDetector(); _ = detector.consume(silence(1) + speech + silence(1))
    check(detector.turnAudio.count >= speech.count - 6400, "the turn keeps all of the speech")
}
print(numberOfFailures == 0 ? "PASS" : "FAIL (\(numberOfFailures))")
exit(numberOfFailures == 0 ? 0 : 1)
