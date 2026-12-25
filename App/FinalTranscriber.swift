import Foundation
import IrodoriSpeechCpp

/// A recognition model of speech.cpp. Not thread-safe: `FinalTranscriber` serializes access.
private final class SpeechCppRecognizer {
    private var model: OpaquePointer?

    init(modelPath: String, device: String, threads: Int32) throws {
        var params: OpaquePointer?
        try Self.check(speech_load_params_new(&params))
        defer { speech_load_params_free(params) }
        try Self.check(device.withCString { speech_load_params_set_device(params, $0) })
        try Self.check(speech_load_params_set_threads(params, threads))
        try Self.check(modelPath.withCString { speech_model_load($0, params, &model) })
    }

    deinit { speech_model_free(model) }

    func transcribe(_ samples: [Float]) throws -> String {
        var request: OpaquePointer?
        try Self.check(speech_request_new(model, &request))
        defer { speech_request_free(request) }
        try Self.check(speech_request_set_audio(request, samples, samples.count, 16_000))
        try Self.check(speech_transcribe(request))
        guard let result = speech_request_result(request), let text = speech_result_text(result) else { return "" }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func check(_ status: irodori_speech_status) throws {
        guard status != IRODORI_SPEECH_OK else { return }
        let reason = speech_last_error().map { String(cString: $0) } ?? "unknown error"
        throw ConversationError.message("Cohere Transcribe nano: \(reason)")
    }
}

/// Transcribes a finished utterance again with a better model than the live recognizer.
///
/// The live recognizer stays in charge of quick reactions (partials, interjections). Its final text confuses homophones
/// ("戦闘" became "女銭湯") and cannot write English inside Japanese; this model does both and needs no word lists.
actor FinalTranscriber {
    static let shared = FinalTranscriber()

    /// Apache-2.0. 14 languages, among them Japanese and English, also mixed in one sentence.
    static let file = VerifiedModelFile(
        title: "Cohere Transcribe nano",
        repository: "sakasegawa/cohere-transcribe-2.0-nano-GGUF",
        revision: "4155e4a616703c5ca9c62e75b3fb73c12abaaecf",
        fileName: "cohere-transcribe-456M-v2.0-Q8_0.gguf",
        byteCount: 493_259_520,
        sha256: "5c697c255404e2dfc006c96500d34db677f2c750172065f5ff1ff3ce982fc672",
        folder: "FinalTranscriber"
    )

    static let enabledKey = "asr.finalTranscriber"
    static let deviceKey = "asr.finalTranscriberDevice"

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var preferredDevice: String { UserDefaults.standard.string(forKey: deviceKey) ?? "gpu" }

    private var recognizer: SpeechCppRecognizer?
    private var loadedDevice = ""
    private var downloadTask: Task<Void, Error>?
    private(set) var status = "not loaded"

    /// Downloads once, however many callers wait.
    func ensureDownloaded() async throws {
        if Self.file.isInstalled { return }
        status = "downloading"
        let task = downloadTask ?? Task { try await Self.file.download() }
        downloadTask = task
        defer { downloadTask = nil }
        do {
            try await task.value
            status = "downloaded"
        } catch {
            status = "download failed: \(error.localizedDescription)"
            throw error
        }
    }

    /// Loads the model and runs it once, because the first GPU run compiles its kernels.
    func prepare() async {
        guard Self.isEnabled else {
            unload()
            status = "off"
            return
        }
        do {
            try await ensureDownloaded()
        } catch {
            return
        }
        guard recognizer == nil || loadedDevice != Self.preferredDevice else { return }
        recognizer = nil
        for device in Self.preferredDevice == "cpu" ? ["cpu"] : [Self.preferredDevice, "cpu"] {
            do {
                let loaded = try SpeechCppRecognizer(modelPath: Self.file.url.path, device: device, threads: 2)
                _ = try loaded.transcribe([Float](repeating: 0, count: 32_000))
                recognizer = loaded
                loadedDevice = Self.preferredDevice
                status = "ready (\(device))"
                return
            } catch {
                status = "\(device): \(error.localizedDescription)"
            }
        }
    }

    func unload() {
        recognizer = nil
        loadedDevice = ""
        status = "not loaded"
    }

    struct Result: Sendable {
        let text: String
        let elapsedMs: Double
    }

    /// nil while the model is not ready.
    func transcribe(pcm16k: Data) throws -> Result? {
        guard let recognizer, Self.isEnabled else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        let text = try recognizer.transcribe(Self.floats(pcm16k))
        return Result(text: text, elapsedMs: (ProcessInfo.processInfo.systemUptime - start) * 1_000)
    }

    /// The better of both texts. The live text wins when the model wrote nothing or far too much, as recognizers do
    /// when they loop.
    static func choose(live: String, final: String) -> String {
        guard !final.isEmpty else { return live }
        if !live.isEmpty, final.count > live.count * 3 + 12 { return live }
        return final
    }

    private static func floats(_ pcm16k: Data) -> [Float] {
        pcm16k.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32_768 }
        }
    }

    /// Times 3 s of audio per device, with a model of its own.
    func benchmark(device: String, threads: Int32) throws -> [String: Double] {
        let loadStart = ProcessInfo.processInfo.systemUptime
        let bench = try SpeechCppRecognizer(modelPath: Self.file.url.path, device: device, threads: threads)
        let loaded = ProcessInfo.processInfo.systemUptime
        // A tone with changing loudness: silence could be answered without decoding.
        let audio = (0..<48_000).map { Float(sin(Double($0) * 0.09) * 0.2 * abs(sin(Double($0) / 4_000))) }
        _ = try bench.transcribe(audio)
        let first = ProcessInfo.processInfo.systemUptime
        _ = try bench.transcribe(audio)
        let second = ProcessInfo.processInfo.systemUptime
        return ["load_ms": (loaded - loadStart) * 1_000, "first_ms": (first - loaded) * 1_000, "ms": (second - first) * 1_000]
    }
}
