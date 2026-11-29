import AVFoundation
import Foundation
import Speech

@MainActor
final class ConversationSpeech {
    private let synthesizer = AVSpeechSynthesizer()

    private var locale: String {
        UserDefaults.standard.string(forKey: "conversation.language") == "en" ? "en-US" : "ja-JP"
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

    func synthesize(_ text: String) async throws -> Data {
        guard let voice = AVSpeechSynthesisVoice(language: locale) else {
            throw ConversationError.message("iPhoneの日本語音声を利用できません")
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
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
