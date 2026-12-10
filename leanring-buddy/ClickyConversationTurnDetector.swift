//
//  ClickyConversationTurnDetector.swift
//  leanring-buddy
//
//  The decisions behind hands-free conversation, with no microphone and no
//  network in them, so they can be tested on recorded audio:
//
//    - ClickyConversationTurnDetector: when did someone start talking, and
//      when did they stop?
//    - ClickyConversationWords: are these words the user's, or Buddy's own
//      voice coming back through the microphone? Is the sentence finished?
//      Is it just "mm-hmm", or "stop"?
//
//  Tested by tools/conversation_turn_detector_test.swift.
//

import Foundation

/// What the detector noticed in the audio it was just given.
nonisolated enum ClickyConversationTurnEvent: Equatable, Sendable {
    /// Someone started talking.
    case speechStarted
    /// They are still talking. Sent regularly, so a caller can check early what
    /// is being said (that is how an interruption is confirmed quickly).
    case speechContinuing
    /// They went quiet for a moment. They may be done, or may be thinking.
    case pausedAfterSpeech
    /// They started again after a pause: it is all one turn.
    case speechResumed
    /// They have been quiet for so long that the turn is over either way.
    case longPauseAfterSpeech
    /// The turn is as long as it may get. Take what there is.
    case reachedMaximumLength
    /// It was too short to be speech (a click, a cough, a key press).
    case tooShortToBeSpeech
}

/// Finds turns of speech in 16 kHz 16-bit mono audio by loudness, measured
/// against the background noise of the last few seconds.
nonisolated struct ClickyConversationTurnDetector {
    static let sampleRate = 16_000
    private static let samplesPerFrame = 320
    private static let bytesPerFrame = samplesPerFrame * 2
    static let secondsPerFrame = Double(samplesPerFrame) / Double(sampleRate)

    /// Quieter than this is never speech, however silent the room is.
    private static let minimumLoudnessToStart: Float = 0.006
    private static let minimumLoudnessToContinue: Float = 0.004
    /// How far above the background noise speech has to be.
    private static let timesLouderThanNoiseToStart: Float = 3.0
    private static let timesLouderThanNoiseToContinue: Float = 2.0
    /// The background noise is the quiet end of the last few seconds. Speech has
    /// gaps between words, so talking does not raise it, but a fan that comes on
    /// does within this time.
    private static let framesUsedToMeasureNoise = 150
    private static let shareOfFramesThatAreBackgroundNoise = 0.1

    /// Out of the last 8 frames (160 ms), how many must be loud to start a turn.
    private static let framesLookedAtToStart = 8
    private static let loudFramesNeededToStart = 5
    /// Audio kept from before the start, so the first syllable isn't cut off.
    private static let framesKeptFromBeforeStart = 20

    private static let framesBetweenContinuingEvents = 15
    private static let silentFramesForPause = 35        // 0.7 s
    private static let silentFramesForLongPause = 80    // 1.6 s
    private static let loudFramesNeededToBeSpeech = 9   // 0.18 s
    private static let maximumFramesInTurn = 3000       // 60 s

    private var bytesNotYetFramed = Data()
    private var recentLoudness: [Float] = []
    private var recentFramesWereLoud: [Bool] = []
    private var audioFromBeforeStart: [Data] = []

    private(set) var isInsideTurn = false
    private(set) var isPaused = false
    /// The audio of the turn so far, including any pauses in it.
    private(set) var turnAudio = Data()
    private var framesInTurn = 0
    private var loudFramesInTurn = 0
    private var silentFramesInARow = 0
    private var hasReportedLongPause = false

    /// Loudness of the newest frame, 0...1, for the listening animation.
    private(set) var latestLoudness: Float = 0

    /// Feed the next piece of audio, of any size. Returns what happened, in order.
    mutating func consume(_ pcm16Audio: Data) -> [ClickyConversationTurnEvent] {
        bytesNotYetFramed.append(pcm16Audio)
        var events: [ClickyConversationTurnEvent] = []
        while bytesNotYetFramed.count >= Self.bytesPerFrame {
            let frame = Data(bytesNotYetFramed.prefix(Self.bytesPerFrame))
            bytesNotYetFramed = Data(bytesNotYetFramed.dropFirst(Self.bytesPerFrame))
            consumeFrame(frame, events: &events)
        }
        return events
    }

    /// The turn was dealt with (or is to be ignored): wait for the next one.
    mutating func endTurn() {
        isInsideTurn = false
        isPaused = false
        turnAudio = Data()
        framesInTurn = 0
        loudFramesInTurn = 0
        silentFramesInARow = 0
        hasReportedLongPause = false
        recentFramesWereLoud = []
        audioFromBeforeStart = []
    }

    private mutating func consumeFrame(_ frame: Data, events: inout [ClickyConversationTurnEvent]) {
        let loudness = Self.loudness(of: frame)
        latestLoudness = loudness
        let backgroundNoise = measuredBackgroundNoise()
        recentLoudness.append(loudness)
        if recentLoudness.count > Self.framesUsedToMeasureNoise {
            recentLoudness.removeFirst()
        }

        guard isInsideTurn else {
            lookForStart(frame: frame, loudness: loudness, backgroundNoise: backgroundNoise, events: &events)
            return
        }

        turnAudio.append(frame)
        framesInTurn += 1
        let isLoud = loudness > max(Self.minimumLoudnessToContinue, backgroundNoise * Self.timesLouderThanNoiseToContinue)
        if isLoud {
            loudFramesInTurn += 1
            silentFramesInARow = 0
            if isPaused {
                isPaused = false
                hasReportedLongPause = false
                events.append(.speechResumed)
            }
        } else {
            silentFramesInARow += 1
        }

        if framesInTurn >= Self.maximumFramesInTurn {
            // Only report it once; the caller ends the turn.
            if framesInTurn == Self.maximumFramesInTurn {
                events.append(.reachedMaximumLength)
            }
            return
        }

        if silentFramesInARow == Self.silentFramesForPause && !isPaused {
            if loudFramesInTurn < Self.loudFramesNeededToBeSpeech {
                endTurn()
                events.append(.tooShortToBeSpeech)
                return
            }
            isPaused = true
            events.append(.pausedAfterSpeech)
        } else if silentFramesInARow >= Self.silentFramesForLongPause && isPaused && !hasReportedLongPause {
            hasReportedLongPause = true
            events.append(.longPauseAfterSpeech)
        } else if !isPaused && framesInTurn % Self.framesBetweenContinuingEvents == 0 {
            events.append(.speechContinuing)
        }
    }

    private mutating func lookForStart(
        frame: Data,
        loudness: Float,
        backgroundNoise: Float,
        events: inout [ClickyConversationTurnEvent]
    ) {
        audioFromBeforeStart.append(frame)
        if audioFromBeforeStart.count > Self.framesKeptFromBeforeStart {
            audioFromBeforeStart.removeFirst()
        }
        recentFramesWereLoud.append(
            loudness > max(Self.minimumLoudnessToStart, backgroundNoise * Self.timesLouderThanNoiseToStart)
        )
        if recentFramesWereLoud.count > Self.framesLookedAtToStart {
            recentFramesWereLoud.removeFirst()
        }
        let numberOfLoudFrames = recentFramesWereLoud.filter { $0 }.count
        guard numberOfLoudFrames >= Self.loudFramesNeededToStart else { return }

        isInsideTurn = true
        turnAudio = audioFromBeforeStart.reduce(into: Data()) { $0.append($1) }
        framesInTurn = audioFromBeforeStart.count
        loudFramesInTurn = numberOfLoudFrames
        silentFramesInARow = 0
        audioFromBeforeStart = []
        recentFramesWereLoud = []
        events.append(.speechStarted)
    }

    private func measuredBackgroundNoise() -> Float {
        // Too little heard so far to tell noise from speech: the fixed minimum decides.
        guard recentLoudness.count >= 25 else { return 0 }
        let loudnessFromQuietToLoud = recentLoudness.sorted()
        let noiseIndex = Int(Double(loudnessFromQuietToLoud.count) * Self.shareOfFramesThatAreBackgroundNoise)
        return loudnessFromQuietToLoud[noiseIndex]
    }

    private static func loudness(of frame: Data) -> Float {
        var sumOfSquares: Float = 0
        frame.withUnsafeBytes { rawBytes in
            for sampleIndex in 0..<samplesPerFrame {
                let sample = Float(Int16(littleEndian: rawBytes.loadUnaligned(fromByteOffset: sampleIndex * 2, as: Int16.self))) / 32768
                sumOfSquares += sample * sample
            }
        }
        return (sumOfSquares / Float(samplesPerFrame)).squareRoot()
    }
}

/// Decisions made on the words of a turn.
nonisolated enum ClickyConversationWords {

    /// Said while Buddy talks, these mean "I'm listening", not "stop".
    private static let wordsThatOnlyShowListening: Set<String> = [
        "yeah", "yep", "yes", "mm", "mhm", "hmm", "mmhmm", "hm", "uh", "um", "huh", "ok", "okay",
        "right", "sure", "cool", "nice", "oh", "ah", "wow", "gotcha", "true", "alright",
    ]
    /// One of these on its own is enough to interrupt. Any other single word
    /// heard while Buddy talks is too likely to be its own voice, misheard.
    private static let singleWordsThatInterrupt: Set<String> = [
        "stop", "wait", "no", "buddy", "pause", "why", "what", "how", "who", "when", "where",
        "repeat", "continue", "next", "again", "explain",
    ]
    /// The whole turn is made of these and filler: go quiet, with no reply at all.
    private static let commandsToGoQuiet: [[String]] = [
        "stop", "wait", "pause", "quiet", "silence", "enough", "hush", "shush", "shh", "nevermind",
        "stop talking", "stop speaking", "stop explaining", "stop it", "stop that", "be quiet",
        "be silent", "shut up", "never mind", "hold on", "hang on", "thats enough",
        "no more talking", "i said stop",
    ].map { $0.components(separatedBy: " ") }
    /// What people wrap around them: "okay, good. stop talking please, thank you."
    private static let fillerAroundQuietCommands: Set<String> = [
        "ok", "okay", "good", "great", "cool", "perfect", "alright", "right", "yeah", "yep", "yes",
        "no", "oh", "um", "uh", "so", "hey", "buddy", "please", "thank", "thanks", "you", "can",
        "could", "would", "will", "just", "now", "got", "gotcha", "i", "it", "me", "to",
        "for", "a", "1", "sec", "second", "minute", "moment", "bit",
    ]
    /// A sentence that ends in one of these is not over.
    private static let wordsThatLeaveASentenceOpen: Set<String> = [
        "and", "but", "or", "so", "because", "the", "a", "an", "to", "of", "in", "on", "at", "for",
        "with", "if", "when", "that", "which", "my", "your", "is", "are", "was", "like", "um", "uh",
        "then", "from", "about", "into", "as", "than", "i", "we", "can", "could", "would",
    ]

    /// The transcriber writes "3" where Buddy's text says "three".
    private static let digitsForNumberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12",
    ]

    static func normalizedWords(in text: String) -> [String] {
        return text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map { $0.replacingOccurrences(of: "'", with: "") }
            .filter { !$0.isEmpty }
            .map { digitsForNumberWords[$0] ?? $0 }
    }

    static func isCommandToGoQuiet(_ text: String) -> Bool {
        let words = normalizedWords(in: text)
        guard words.count <= 14 else { return false }
        var foundCommand = false
        var wordIndex = 0
        while wordIndex < words.count {
            let wordsLeft = words[wordIndex...]
            // The longest one, so "stop talking" isn't read as "stop" and a stray word.
            let longestCommand = commandsToGoQuiet.filter { wordsLeft.starts(with: $0) }.max { $0.count < $1.count }
            if let longestCommand {
                foundCommand = true
                wordIndex += longestCommand.count
            } else if fillerAroundQuietCommands.contains(words[wordIndex]) {
                wordIndex += 1
            } else {
                return false
            }
        }
        return foundCommand
    }

    /// The speaker has stopped for a moment; does it sound like there is more to come?
    static func soundsUnfinished(_ text: String) -> Bool {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastWord = normalizedWords(in: trimmedText).last else { return false }
        if trimmedText.hasSuffix("?") || trimmedText.hasSuffix("!") { return false }
        if trimmedText.hasSuffix(",") || trimmedText.hasSuffix("...") || trimmedText.hasSuffix("-") { return true }
        // The transcriber likes to close everything with a full stop, so the
        // last word says more than the punctuation.
        return wordsThatLeaveASentenceOpen.contains(lastWord)
    }

    /// Words heard while Buddy was talking: what of it did the user say?
    /// Returns nil when nothing in it calls for an interruption (Buddy's own
    /// voice through the speakers, "mm-hmm", a stray word).
    static func userSpeech(inTextHeardWhileBuddyTalked heardText: String, buddyIsSaying buddyText: String) -> String? {
        let heardTokens = heardText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        // Tokens and their normalized words must stay aligned to cut off a
        // leading echo, so tokens that are only punctuation are dropped first.
        let tokensWithWords = heardTokens.compactMap { token -> (token: String, word: String)? in
            let word = normalizedWords(in: token).joined()
            return word.isEmpty ? nil : (token, word)
        }
        let heardWords = tokensWithWords.map { $0.word }
        guard !heardWords.isEmpty else { return nil }

        let buddyWords = buddyText.split(whereSeparator: { $0.isWhitespace })
            .map { normalizedWords(in: String($0)).joined() }
            .filter { !$0.isEmpty }
        let isEcho = echoFlags(forHeardWords: heardWords, buddyWords: buddyWords)

        let wordsFromTheUser = zip(heardWords, isEcho).filter { !$0.1 }.map { $0.0 }
        let meaningfulWordsFromTheUser = wordsFromTheUser.filter { !wordsThatOnlyShowListening.contains($0) }
        guard !meaningfulWordsFromTheUser.isEmpty else { return nil }
        if meaningfulWordsFromTheUser.count == 1 && !singleWordsThatInterrupt.contains(meaningfulWordsFromTheUser[0]) {
            return nil
        }
        // "wait" can also be Buddy's own "waits", misheard.
        let userSaidAWordThatInterrupts = meaningfulWordsFromTheUser.contains { word in
            singleWordsThatInterrupt.contains(word) && !buddyWords.contains(where: { $0.hasPrefix(word) })
        }
        // The transcript follows Buddy's sentence from word to word, just with
        // many of them misheard (speakers and a room in between do that).
        let shareOfWordsInBuddysOrder = Double(numberOfWordsInSameOrder(heardWords, buddyWords)) / Double(heardWords.count)
        if heardWords.count >= 4 && shareOfWordsInBuddysOrder >= 0.7
            && !userSaidAWordThatInterrupts {
            return nil
        }
        // Mostly Buddy's own sentence with a few words misheard.
        if wordsFromTheUser.count * 3 < heardWords.count
            && !userSaidAWordThatInterrupts {
            return nil
        }

        // The turn can start with the tail of Buddy's sentence. Cut that off, but
        // only a clear run of it: people do repeat a few words back.
        let leadingEchoLength = isEcho.prefix(while: { $0 }).count
        let firstTokenToKeep = leadingEchoLength >= 4 ? leadingEchoLength : 0
        return tokensWithWords[firstTokenToKeep...].map { $0.token }.joined(separator: " ")
    }

    /// The longest series of words that appears in both lists in the same order.
    private static func numberOfWordsInSameOrder(_ heardWords: [String], _ buddyWords: [String]) -> Int {
        var longestSoFar = Array(repeating: 0, count: buddyWords.count + 1)
        for heardWord in heardWords {
            var diagonal = 0
            for (buddyWordIndex, buddyWord) in buddyWords.enumerated() {
                let above = longestSoFar[buddyWordIndex + 1]
                longestSoFar[buddyWordIndex + 1] = heardWord == buddyWord
                    ? diagonal + 1
                    : max(above, longestSoFar[buddyWordIndex])
                diagonal = above
            }
        }
        return longestSoFar.last ?? 0
    }

    /// Marks heard words that are part of a run of words Buddy is saying. Runs of
    /// three, because single words and pairs ("in the") are in everyone's speech.
    private static func echoFlags(forHeardWords heardWords: [String], buddyWords: [String]) -> [Bool] {
        let runLength = min(3, heardWords.count)
        var isEcho = Array(repeating: false, count: heardWords.count)
        guard buddyWords.count >= runLength else { return isEcho }
        var runsBuddyIsSaying: Set<String> = []
        for startIndex in 0...(buddyWords.count - runLength) {
            runsBuddyIsSaying.insert(buddyWords[startIndex..<(startIndex + runLength)].joined(separator: " "))
        }
        for startIndex in 0...(heardWords.count - runLength) {
            let heardRun = heardWords[startIndex..<(startIndex + runLength)].joined(separator: " ")
            if runsBuddyIsSaying.contains(heardRun) {
                for wordIndex in startIndex..<(startIndex + runLength) { isEcho[wordIndex] = true }
            }
        }
        // One misheard word in the middle of Buddy's sentence is still Buddy.
        for wordIndex in heardWords.indices.dropFirst().dropLast()
        where !isEcho[wordIndex] && isEcho[wordIndex - 1] && isEcho[wordIndex + 1] {
            isEcho[wordIndex] = true
        }
        return isEcho
    }
}
