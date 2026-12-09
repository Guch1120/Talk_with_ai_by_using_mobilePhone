import AVFoundation
import Foundation
import Speech

@MainActor
final class ConversationSpeech {
    private let synthesizer = AVSpeechSynthesizer()
    private let directDelegate = DirectSpeechDelegate()

    init() {
        synthesizer.delegate = directDelegate
    }

    private var locale: String {
        UserDefaults.standard.string(forKey: "conversation.language") == "en" ? "en-US" : "ja-JP"
    }

    /// Directly speaks a phrase through AVSpeechSynthesizer's internal queue with minimal latency
    /// and prosody matched to the detected emotion (skips temporary WAV file rendering).
    func enqueueDirectSpeech(
        _ text: String,
        emotion: SpeechEmotion = .neutral,
        onFirstStart: (@MainActor () -> Void)? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let voice = AVSpeechSynthesisVoice(language: locale) else { return }
        if let onFirstStart {
            directDelegate.onFirstStart = onFirstStart
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = voice
        let effectiveEmotion = SpeechEmotion.isProsodyEnabled ? emotion : .neutral
        let prosody = effectiveEmotion.appleProsody
        utterance.pitchMultiplier = prosody.pitch
        let targetRate = AVSpeechUtteranceDefaultSpeechRate + prosody.rateOffset
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, targetRate))
        utterance.preUtteranceDelay = 0
        utterance.postUtteranceDelay = 0
        directDelegate.pendingCount += 1
        synthesizer.speak(utterance)
    }

    func waitForDirectSpeechFinished() async {
        await directDelegate.waitUntilDrained()
    }

    func stopDirectSpeech() {
        synthesizer.stopSpeaking(at: .immediate)
        directDelegate.reset()
    }

    static func authorize() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { authorization in
                continuation.resume(returning: authorization == .authorized)
            }
        }
    }

    func recognize(_ pcm: Data) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw ConversationError.message("日本語のオンデバイス音声認識を利用できません")
        }
        let frameCount = AVAudioFrameCount(pcm.count / 2)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let samples = buffer.int16ChannelData?[0] else {
            throw ConversationError.message("PCM入力を準備できません")
        }
        buffer.frameLength = frameCount
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                continuation.yield(result.bestTranscription.formattedString)
                continuation.finish()
            } else if let error {
                continuation.finish(throwing: error)
            }
        }
        defer { task.cancel() }
        request.append(buffer)
        request.endAudio()

        for try await result in stream where !result.isEmpty { return result }
        try Task.checkCancellation()
        throw ConversationError.message("音声を認識できませんでした")
    }

    func synthesize(_ text: String, emotion: SpeechEmotion = .neutral) async throws -> Data {
        guard let voice = AVSpeechSynthesisVoice(language: locale) else {
            throw ConversationError.message("iPhoneの日本語音声を利用できません")
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        let effectiveEmotion = SpeechEmotion.isProsodyEnabled ? emotion : .neutral
        let prosody = effectiveEmotion.appleProsody
        utterance.pitchMultiplier = prosody.pitch
        let targetRate = AVSpeechUtteranceDefaultSpeechRate + prosody.rateOffset
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, targetRate))
        let output = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: output) }
        let (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        let writer = SynthesisWriter(output: output, completion: continuation)
        synthesizer.write(utterance, toBufferCallback: writer.write)
        defer { synthesizer.stopSpeaking(at: .immediate); writer.finish() }

        for try await _ in stream {
            let audio = try Data(contentsOf: output)
            guard audio.count <= 4_000_000 else {
                throw ConversationError.message("合成音声が長すぎます")
            }
            return audio
        }
        try Task.checkCancellation()
        throw ConversationError.message("応答音声の合成に失敗しました")
    }
}

private final class SynthesisWriter: @unchecked Sendable {
    private let output: URL
    private let completion: AsyncThrowingStream<Void, Error>.Continuation
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var finished = false

    init(output: URL, completion: AsyncThrowingStream<Void, Error>.Continuation) {
        self.output = output
        self.completion = completion
    }

    func write(_ audio: AVAudioBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, let buffer = audio as? AVAudioPCMBuffer else { return }
        do {
            if buffer.frameLength == 0 {
                file = nil
                finished = true
                completion.yield(())
                completion.finish()
                return
            }
            if file == nil {
                file = try AVAudioFile(forWriting: output, settings: buffer.format.settings,
                                       commonFormat: buffer.format.commonFormat,
                                       interleaved: buffer.format.isInterleaved)
            }
            try file?.write(from: buffer)
        } catch {
            file = nil
            finished = true
            completion.finish(throwing: error)
        }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
        file = nil
    }
}

private final class DirectSpeechDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var pendingCount = 0
    var onFirstStart: (@MainActor () -> Void)?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let callback = self.onFirstStart {
                self.onFirstStart = nil
                callback()
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.decrementAndResumeIfIdle()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.reset()
        }
    }

    @MainActor
    func waitUntilDrained() async {
        guard pendingCount > 0 else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    @MainActor
    func reset() {
        pendingCount = 0
        onFirstStart = nil
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }

    @MainActor
    private func decrementAndResumeIfIdle() {
        pendingCount = max(0, pendingCount - 1)
        if pendingCount == 0 {
            let current = waiters
            waiters.removeAll()
            current.forEach { $0.resume() }
        }
    }
}
