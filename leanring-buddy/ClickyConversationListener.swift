//
//  ClickyConversationListener.swift
//  leanring-buddy
//
//  The open microphone behind hands-free conversation. It listens the whole
//  time the mode is on, cuts what it hears into turns
//  (ClickyConversationTurnDetector), has each turn transcribed on this Mac by
//  the local voice server, and reports what the user said.
//
//  Hearing the user while Buddy is talking takes two defences, because the
//  microphone also hears Buddy through the speakers:
//    - Apple's voice processing removes most of it from the audio, and
//    - what is left is recognized by its words: the app knows what Buddy is
//      saying, so a transcript made of those words is ignored.
//  Only real words from the user interrupt; noise and "mm-hmm" do not.
//
//  No audio is saved, and none of it leaves the Mac.
//

import AVFoundation
import Foundation

/// What Buddy is doing, so the listener knows how to take what it hears.
nonisolated struct ClickyConversationBuddyActivity: Sendable {
    var isTalking = false
    /// Talking, or working on an answer: new words from the user interrupt it.
    var isBusy = false
    /// The sentences being said around now.
    var textBeingSpoken = ""
}

nonisolated final class ClickyConversationListener: @unchecked Sendable {

    // Called on the main thread.
    var onUserStartedTalking: (() -> Void)?
    /// What was heard turned out not to be anything for Buddy.
    var onNothingWasSaid: (() -> Void)?
    /// The user is saying something while Buddy is busy. Comes before the turn
    /// is over, so Buddy can go quiet right away.
    var onUserIsInterrupting: (() -> Void)?
    /// The user said "stop" or the like: go quiet, there is nothing to answer.
    var onUserAskedForQuiet: (() -> Void)?
    var onUserFinishedTurn: ((_ transcript: String) -> Void)?
    var onLoudnessChanged: ((_ loudness: Float) -> Void)?
    /// The microphone is open: from now on the user is heard.
    var onListeningStarted: (() -> Void)?
    /// The microphone couldn't be opened, or stopped working for good.
    var onListeningFailed: ((_ reason: String) -> Void)?

    private let localVoiceServer: LocalVoiceServer
    /// The turns, and everything about what is being said, belong to this queue.
    private let stateQueue = DispatchQueue(label: "clicky.conversation.listener")

    private var turnDetector = ClickyConversationTurnDetector()
    private var buddyActivity = ClickyConversationBuddyActivity()
    private var lastTimeBuddyWasTalking = Date.distantPast
    private var lastTextBuddySpoke = ""
    /// Changes with every turn, so a transcription that comes back late is
    /// recognized as belonging to an older one.
    private var turnNumber = 0
    /// Changes every time the user goes on after a pause: a transcript made at
    /// the pause is then out of date.
    private var pauseNumber = 0
    private var buddyWasTalkingDuringTurn = false
    private var hasReportedInterruption = false
    private var isCheckingForInterruption = false
    /// A finished transcript that sounded like there was more to come.
    private var transcriptHeldBack: String?
    private var hasLongPausePassed = false
    private var lastLoudnessReportDate = Date.distantPast
    private var heard = HeardSummary()

    /// The microphone belongs to this queue. Opening one with voice processing
    /// takes about a second, and on the main thread that froze the cursor.
    private let microphoneQueue = DispatchQueue(label: "clicky.conversation.microphone", qos: .userInitiated)
    private var isMicrophoneWanted = false
    private var audioEngine: AVAudioEngine?
    private var engineConfigurationObserver: NSObjectProtocol?
    private var healthCheckTimer: DispatchSourceTimer?
    private var isUsingVoiceProcessing = false
    private var voiceProcessingFailedBefore = false
    private var numberOfRestartsInARow = 0
    private var resumeDates: [Date] = []
    private var engineStartDate = Date()

    /// Main thread only.
    private(set) var isListening = false

    /// When audio last arrived, and last was anything but pure silence. Written
    /// on the audio thread, read on the microphone queue.
    private let audioArrivalLock = NSLock()
    private var lastAudioDate = Date.distantPast
    private var lastNonZeroAudioDate = Date.distantPast

    /// Buddy's voice keeps echoing in the room for a moment after it ends.
    private static let secondsBuddysVoiceLingers: TimeInterval = 0.8
    /// An early check only needs the newest words.
    private static let secondsOfAudioInInterruptionCheck = 5.0
    private static let transcriptionTimeoutSeconds: TimeInterval = 6

    init(localVoiceServer: LocalVoiceServer) {
        self.localVoiceServer = localVoiceServer
    }

    // MARK: - On and off (main thread)

    /// Returns at once; `onListeningStarted` or `onListeningFailed` follows.
    func start() {
        guard !isListening else { return }
        isListening = true
        localVoiceServer.startIfNeeded()
        stateQueue.async { self.forgetCurrentTurn() }
        microphoneQueue.async {
            self.isMicrophoneWanted = true
            self.numberOfRestartsInARow = 0
            self.stateQueue.async { self.heard = HeardSummary() }
            do {
                try self.startAudioEngine()
            } catch {
                self.giveUp(reason: "\(error.localizedDescription)")
                return
            }
            let newHealthCheckTimer = DispatchSource.makeTimerSource(queue: self.microphoneQueue)
            newHealthCheckTimer.schedule(deadline: .now() + 1, repeating: 1)
            newHealthCheckTimer.setEventHandler { [weak self] in self?.checkThatAudioIsArriving() }
            newHealthCheckTimer.resume()
            self.healthCheckTimer = newHealthCheckTimer
            self.reportWhenListening(until: Date().addingTimeInterval(5))
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        microphoneQueue.async { self.closeMicrophone() }
        stateQueue.async { self.forgetCurrentTurn() }
    }

    func updateBuddyActivity(_ newBuddyActivity: ClickyConversationBuddyActivity) {
        stateQueue.async {
            self.buddyActivity = newBuddyActivity
            if newBuddyActivity.isTalking {
                self.lastTimeBuddyWasTalking = Date()
                self.lastTextBuddySpoke = newBuddyActivity.textBeingSpoken
                if self.turnDetector.isInsideTurn { self.buddyWasTalkingDuringTurn = true }
            }
        }
    }

    // MARK: - Microphone (microphoneQueue)

    private func closeMicrophone() {
        if isMicrophoneWanted { stateQueue.async { self.logWhatWasHeard() } }
        isMicrophoneWanted = false
        healthCheckTimer?.cancel()
        healthCheckTimer = nil
        stopAudioEngine()
    }

    /// Opening the microphone isn't over when the engine starts: macOS usually
    /// stops it once more. Wait until sound has really been coming in.
    private func reportWhenListening(until deadline: Date) {
        guard isMicrophoneWanted else { return }
        let secondsOfAudio = audioArrivalLock.withLock { lastAudioDate.timeIntervalSince(engineStartDate) }
        guard (audioEngine?.isRunning == true && secondsOfAudio > 0.3) || Date() > deadline else {
            microphoneQueue.asyncAfter(deadline: .now() + 0.1) { self.reportWhenListening(until: deadline) }
            return
        }
        DispatchQueue.main.async { if self.isListening { self.onListeningStarted?() } }
    }

    private func giveUp(reason: String) {
        closeMicrophone()
        DispatchQueue.main.async {
            guard self.isListening else { return }
            self.isListening = false
            self.onListeningFailed?(reason)
        }
    }

    private func startAudioEngine() throws {
        stopAudioEngine()
        do {
            try startAudioEngine(withVoiceProcessing: shouldUseVoiceProcessing)
        } catch {
            guard shouldUseVoiceProcessing else { throw error }
            // Voice processing doesn't work with every input and output device.
            // Without it, the word check alone tells Buddy's voice apart.
            voiceProcessingFailedBefore = true
            stopAudioEngine()
            try startAudioEngine(withVoiceProcessing: false)
        }
        ClickyLocalTelemetry.shared.recordEvent("conversation_microphone_started", fields: [
            "voiceProcessing": isUsingVoiceProcessing, "headphones": ClickyAudioHardware.isSoundGoingToHeadphones,
        ])
    }

    /// Voice processing takes Buddy's own voice out of the microphone. With
    /// headphones there is nothing to take out, and with the Mac's microphone and
    /// AirPods it took out the user's voice too. Then the microphone is opened
    /// plainly, exactly as hold-to-talk does.
    private var shouldUseVoiceProcessing: Bool {
        return !voiceProcessingFailedBefore && !ClickyAudioHardware.isSoundGoingToHeadphones
    }

    private func startAudioEngine(withVoiceProcessing useVoiceProcessing: Bool) throws {
        let newAudioEngine = AVAudioEngine()
        audioEngine = newAudioEngine
        let inputNode = newAudioEngine.inputNode
        if useVoiceProcessing {
            try inputNode.setVoiceProcessingEnabled(true)
            // By default macOS turns down all other sound while voice processing
            // is on, which would include Buddy's voice and the user's music.
            inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        isUsingVoiceProcessing = useVoiceProcessing
        try installTap(on: newAudioEngine)

        // Headphones plugged in, AirPods connected, another input chosen. Opening
        // the microphone with voice processing also causes one.
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: newAudioEngine, queue: nil
        ) { [weak self, weak newAudioEngine] _ in
            // Changes come in bursts; let them settle.
            self?.microphoneQueue.asyncAfter(deadline: .now() + 0.25) {
                guard let self, let newAudioEngine, self.isMicrophoneWanted, self.audioEngine === newAudioEngine else { return }
                self.resumeAfterConfigurationChange(newAudioEngine)
            }
        }
        try start(newAudioEngine)
    }

    private func start(_ engine: AVAudioEngine) throws {
        engine.prepare()
        try engine.start()
        engineStartDate = Date()
        audioArrivalLock.withLock {
            lastAudioDate = Date()
            lastNonZeroAudioDate = Date()
        }
    }

    private func installTap(on engine: AVAudioEngine) throws {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let firstChannelFormat = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1) else {
            throw ClickyConversationListenerError(message: "no microphone found")
        }
        let pcm16Converter = BuddyPCM16AudioConverter(targetSampleRate: Double(ClickyConversationTurnDetector.sampleRate))
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] audioBuffer, _ in
            // Voice processing can deliver several channels, of which the first
            // is the cleaned-up voice.
            guard let self,
                  let firstChannelBuffer = Self.copyFirstChannel(of: audioBuffer, format: firstChannelFormat),
                  let pcm16Audio = pcm16Converter.convertToPCM16Data(from: firstChannelBuffer),
                  !pcm16Audio.isEmpty else { return }
            self.noteAudioArrived(isSilent: !pcm16Audio.contains(where: { $0 != 0 }))
            self.stateQueue.async { self.handleAudio(pcm16Audio) }
        }
    }

    private func stopAudioEngine() {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
        }
        engineConfigurationObserver = nil
        guard let engineToClose = audioEngine else { return }
        engineToClose.inputNode.removeTap(onBus: 0)
        engineToClose.stop()
        // Until this is off, macOS can keep the microphone open.
        if isUsingVoiceProcessing { try? engineToClose.inputNode.setVoiceProcessingEnabled(false) }
        isUsingVoiceProcessing = false
        engineToClose.reset()
        audioEngine = nil
    }

    /// macOS stops the engine when the audio setup changes. The same engine can
    /// simply go on. (Making a new one changes the setup again: that went round
    /// in circles, and the microphone never got to listen.)
    private func resumeAfterConfigurationChange(_ engine: AVAudioEngine) {
        guard !engine.isRunning else { return }
        // One or two are normal when the microphone opens or a device changes.
        resumeDates = resumeDates.filter { Date().timeIntervalSince($0) < 10 } + [Date()]
        guard resumeDates.count <= 4 else {
            resumeDates = []
            voiceProcessingFailedBefore = true
            restartAudioEngine(reason: "the audio setup keeps changing")
            return
        }
        do {
            engine.inputNode.removeTap(onBus: 0)
            try installTap(on: engine)
            try start(engine)
            ClickyLocalTelemetry.shared.recordEvent("conversation_microphone_resumed", fields: [:])
        } catch {
            restartAudioEngine(reason: "audio device changed")
        }
    }

    private func restartAudioEngine(reason: String) {
        numberOfRestartsInARow += 1
        ClickyLocalTelemetry.shared.recordEvent("conversation_microphone_restarted", fields: ["reason": reason])
        guard numberOfRestartsInARow <= 4 else {
            giveUp(reason: reason)
            return
        }
        // Twice in a row: try it without voice processing.
        if numberOfRestartsInARow >= 2 { voiceProcessingFailedBefore = true }
        stateQueue.async { self.forgetCurrentTurn() }
        do {
            try startAudioEngine()
        } catch {
            // Tried again by the health check, since no audio arrives.
            print("⚠️ Conversation: microphone restart failed: \(error)")
        }
    }

    private func checkThatAudioIsArriving() {
        guard isMicrophoneWanted else { return }
        let (secondsSinceAudio, secondsSinceSound) = audioArrivalLock.withLock {
            (Date().timeIntervalSince(lastAudioDate), Date().timeIntervalSince(lastNonZeroAudioDate))
        }
        if isUsingVoiceProcessing && ClickyAudioHardware.isSoundGoingToHeadphones {
            // Headphones were put on in the meantime.
            restartAudioEngine(reason: "headphones connected")
        } else if !isUsingVoiceProcessing && shouldUseVoiceProcessing {
            restartAudioEngine(reason: "headphones disconnected")
        } else if secondsSinceAudio > 3 {
            restartAudioEngine(reason: "no audio from the microphone")
        } else if secondsSinceSound > 4 && isUsingVoiceProcessing {
            // A real microphone always has some noise. Nothing but zeros means
            // voice processing isn't getting anything from this device.
            voiceProcessingFailedBefore = true
            restartAudioEngine(reason: "only silence with voice processing on")
        } else if Date().timeIntervalSince(engineStartDate) > 10 {
            numberOfRestartsInARow = 0
        }
    }

    private func noteAudioArrived(isSilent: Bool) {
        audioArrivalLock.withLock {
            lastAudioDate = Date()
            if !isSilent { lastNonZeroAudioDate = Date() }
        }
    }

    private static func copyFirstChannel(of audioBuffer: AVAudioPCMBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let channelData = audioBuffer.floatChannelData, audioBuffer.frameLength > 0,
              let firstChannelBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: audioBuffer.frameLength),
              let destination = firstChannelBuffer.floatChannelData else { return nil }
        firstChannelBuffer.frameLength = audioBuffer.frameLength
        let strideBetweenSamples = audioBuffer.stride
        for frameIndex in 0..<Int(audioBuffer.frameLength) {
            destination[0][frameIndex] = channelData[0][frameIndex * strideBetweenSamples]
        }
        return firstChannelBuffer
    }

    // MARK: - Turns (stateQueue)

    /// Numbers for the log, so that "it didn't hear me" can be looked into: was
    /// there sound, did it look like speech, were there words in it?
    private struct HeardSummary {
        var loudness: [Float] = []
        var timesSpeechStarted = 0
        var transcriptsWithoutWords = 0
        var transcriptsWithWords = 0
    }

    private func logWhatWasHeard() {
        let sortedLoudness = heard.loudness.sorted()
        guard let quietest = sortedLoudness.first, let loudest = sortedLoudness.last else {
            ClickyLocalTelemetry.shared.recordEvent("conversation_heard", fields: ["sound": "none"])
            return
        }
        ClickyLocalTelemetry.shared.recordEvent("conversation_heard", fields: [
            "quietest": Double(quietest), "typical": Double(sortedLoudness[sortedLoudness.count / 2]), "loudest": Double(loudest),
            "timesSpeechStarted": heard.timesSpeechStarted,
            "transcriptsWithWords": heard.transcriptsWithWords, "transcriptsWithoutWords": heard.transcriptsWithoutWords,
        ])
    }

    /// Feeds audio in. Only the microphone calls this in the app; tests call it
    /// with recorded speech.
    func handleAudio(_ pcm16Audio: Data) {
        for event in turnDetector.consume(pcm16Audio) {
            handleTurnEvent(event)
        }
        if Date().timeIntervalSince(lastLoudnessReportDate) > 0.05 {
            lastLoudnessReportDate = Date()
            let loudness = turnDetector.latestLoudness
            if heard.loudness.count < 20_000 { heard.loudness.append(loudness) }
            DispatchQueue.main.async { self.onLoudnessChanged?(loudness) }
        }
    }

    private func handleTurnEvent(_ event: ClickyConversationTurnEvent) {
        switch event {
        case .speechStarted:
            heard.timesSpeechStarted += 1
            turnNumber += 1
            pauseNumber += 1
            transcriptHeldBack = nil
            hasLongPausePassed = false
            hasReportedInterruption = false
            isCheckingForInterruption = false
            buddyWasTalkingDuringTurn = buddyActivity.isTalking
                || Date().timeIntervalSince(lastTimeBuddyWasTalking) < Self.secondsBuddysVoiceLingers
            DispatchQueue.main.async { self.onUserStartedTalking?() }
        case .speechContinuing:
            checkForInterruption()
        case .speechResumed:
            pauseNumber += 1
            transcriptHeldBack = nil
            hasLongPausePassed = false
        case .pausedAfterSpeech, .reachedMaximumLength:
            if event == .reachedMaximumLength { hasLongPausePassed = true }
            transcribeTurnSoFar()
        case .longPauseAfterSpeech:
            hasLongPausePassed = true
            if let transcriptHeldBack { finishTurn(transcript: transcriptHeldBack) }
        case .tooShortToBeSpeech:
            forgetCurrentTurn()
            DispatchQueue.main.async { self.onNothingWasSaid?() }
        }
    }

    private func forgetCurrentTurn() {
        turnDetector.endTurn()
        turnNumber += 1
        pauseNumber += 1
        transcriptHeldBack = nil
        hasLongPausePassed = false
        hasReportedInterruption = false
        isCheckingForInterruption = false
        buddyWasTalkingDuringTurn = false
    }

    /// While Buddy is busy, listen in on the turn before it is over: once it is
    /// clearly the user talking, Buddy should stop mid-sentence, not politely
    /// finish while being talked over.
    private func checkForInterruption() {
        guard buddyActivity.isBusy, !hasReportedInterruption, !isCheckingForInterruption else { return }
        isCheckingForInterruption = true
        let turnBeingChecked = turnNumber
        let bytesToCheck = Int(Self.secondsOfAudioInInterruptionCheck * Double(ClickyConversationTurnDetector.sampleRate)) * 2
        let newestAudio = Data(turnDetector.turnAudio.suffix(bytesToCheck))
        Task {
            let transcript = (try? await transcribe(newestAudio)) ?? ""
            stateQueue.async {
                guard self.turnNumber == turnBeingChecked else { return }
                self.isCheckingForInterruption = false
                guard !self.hasReportedInterruption, self.buddyActivity.isBusy,
                      self.wordsFromUser(in: transcript) != nil else { return }
                self.reportInterruption()
            }
        }
    }

    private func reportInterruption() {
        hasReportedInterruption = true
        DispatchQueue.main.async { self.onUserIsInterrupting?() }
    }

    private func transcribeTurnSoFar() {
        let turnBeingTranscribed = turnNumber
        let pauseBeingTranscribed = pauseNumber
        let turnAudio = turnDetector.turnAudio
        Task {
            var transcript: String?
            do {
                transcript = try await transcribe(turnAudio)
            } catch {
                ClickyLocalTelemetry.shared.recordEvent("conversation_transcription_failed", fields: [
                    "reason": error.localizedDescription,
                ])
                localVoiceServer.startIfNeeded()
            }
            let finishedTranscript = transcript
            stateQueue.async {
                // The user went on talking in the meantime: there will be a newer one.
                guard self.turnNumber == turnBeingTranscribed, self.pauseNumber == pauseBeingTranscribed else { return }
                guard let finishedTranscript else {
                    self.forgetCurrentTurn()
                    DispatchQueue.main.async { self.onNothingWasSaid?() }
                    return
                }
                if ClickyConversationWords.soundsUnfinished(finishedTranscript) && !self.hasLongPausePassed {
                    self.transcriptHeldBack = finishedTranscript
                    return
                }
                self.finishTurn(transcript: finishedTranscript)
            }
        }
    }

    private func finishTurn(transcript: String) {
        let transcriptFromUser = wordsFromUser(in: transcript)
        if transcriptFromUser == nil { heard.transcriptsWithoutWords += 1 } else { heard.transcriptsWithWords += 1 }
        let wasAlreadyInterrupting = hasReportedInterruption
        forgetCurrentTurn()
        DispatchQueue.main.async {
            guard let transcriptFromUser else {
                self.onNothingWasSaid?()
                return
            }
            if ClickyConversationWords.isCommandToGoQuiet(transcriptFromUser) {
                self.onUserAskedForQuiet?()
                return
            }
            if !wasAlreadyInterrupting { self.onUserIsInterrupting?() }
            self.onUserFinishedTurn?(transcriptFromUser)
        }
    }

    /// The user's own words in a transcript, or nil when there are none.
    private func wordsFromUser(in transcript: String) -> String? {
        let trimmedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ClickyConversationWords.normalizedWords(in: trimmedTranscript).isEmpty else { return nil }
        guard buddyWasTalkingDuringTurn else { return trimmedTranscript }
        return ClickyConversationWords.userSpeech(
            inTextHeardWhileBuddyTalked: trimmedTranscript,
            buddyIsSaying: buddyActivity.isTalking ? buddyActivity.textBeingSpoken : lastTextBuddySpoke
        )
    }

    // MARK: - Transcription

    private func transcribe(_ pcm16Audio: Data) async throws -> String {
        let startDate = Date()
        defer {
            let milliseconds = Int(Date().timeIntervalSince(startDate) * 1000)
            if milliseconds > 1500 {
                ClickyLocalTelemetry.shared.recordEvent("conversation_transcription_slow", fields: ["ms": milliseconds, "audioBytes": pcm16Audio.count])
            }
        }
        guard let readyInfo = localVoiceServer.currentReadyInfo else {
            throw ClickyConversationListenerError(message: "the local voice server isn't ready")
        }
        var transcribeRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(readyInfo.port)/transcribe")!)
        transcribeRequest.httpMethod = "POST"
        transcribeRequest.timeoutInterval = Self.transcriptionTimeoutSeconds
        transcribeRequest.setValue(localVoiceServer.secretToken, forHTTPHeaderField: "X-Clicky-Token")
        transcribeRequest.setValue("audio/L16", forHTTPHeaderField: "Content-Type")
        transcribeRequest.httpBody = pcm16Audio
        let (responseData, response) = try await URLSession.shared.data(for: transcribeRequest)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard statusCode == 200,
              let responseJSON = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let transcript = responseJSON["text"] as? String else {
            throw ClickyConversationListenerError(message: "the transcriber answered \(statusCode)")
        }
        return transcript
    }
}

private nonisolated struct ClickyConversationListenerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
