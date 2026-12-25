import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
import IrodoriSpeechCpp

/// One live MaAI VAP v3 prediction stream in speech.cpp.
///
/// The library keeps the encoder state and a 30 s ring of attention keys/values between calls, so every push
/// computes only the new 80 ms frame. Not thread-safe: `MaAIVAPStreamEngine` serializes access.
final class MaAIVAPStream {
    static let frameSamples = 1_280 // 80 ms at 16 kHz

    private final class Collector {
        var frames: [irodori_speech_turn_frame] = []
    }

    private var model: OpaquePointer?
    private var turn: OpaquePointer?
    private let collector = Collector()

    init(modelPath: String, device: String, threads: Int32) throws {
        var params: OpaquePointer?
        try Self.check(speech_load_params_new(&params))
        defer { speech_load_params_free(params) }
        try Self.check(device.withCString { speech_load_params_set_device(params, $0) })
        try Self.check(speech_load_params_set_threads(params, threads))
        try Self.check(modelPath.withCString { speech_model_load($0, params, &model) })
        try restart()
    }

    deinit {
        speech_turn_free(turn)
        speech_model_free(model)
    }

    /// Forgets the conversation so far.
    func restart() throws {
        speech_turn_free(turn)
        turn = nil
        collector.frames.removeAll()
        var request: OpaquePointer?
        try Self.check(speech_request_new(model, &request))
        defer { speech_request_free(request) }
        let onFrame: irodori_speech_turn_callback = { frame, context in
            guard let frame, let context else { return 0 }
            Unmanaged<Collector>.fromOpaque(context).takeUnretainedValue().frames.append(frame.pointee)
            return 0
        }
        try Self.check(speech_turn_start(request, onFrame, Unmanaged.passUnretained(collector).toOpaque(), &turn))
    }

    /// Pushes synchronized audio of both sides and returns one result per completed frame.
    func push(user: [Float], ai: [Float]) throws -> [MaAIVAPResult] {
        let count = min(user.count, ai.count)
        guard count > 0 else { return [] }
        collector.frames.removeAll(keepingCapacity: true)
        let started = ProcessInfo.processInfo.systemUptime
        try Self.check(speech_turn_push(turn, user, ai, count))
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        let perFrame = elapsedMs / Double(max(1, collector.frames.count))
        return collector.frames.map { frame in
            MaAIVAPResult(
                pNowUser: frame.p_now.0,
                pNowAI: frame.p_now.1,
                pFutureUser: frame.p_future.0,
                pFutureAI: frame.p_future.1,
                vadUser: frame.vad.0,
                vadAI: frame.vad.1,
                elapsedMs: perFrame
            )
        }
    }

    private static func check(_ status: irodori_speech_status) throws {
        guard status != IRODORI_SPEECH_OK else { return }
        let reason = speech_last_error().map { String(cString: $0) } ?? "unknown error"
        throw ConversationError.message("MaAI VAP v3: \(reason)")
    }
}

/// Owns the MaAI VAP v3 model file and its live stream. To follow upstream, change `Model` and
/// `scripts/ci/speech_cpp_version.txt`; nothing else depends on the model size or release.
actor MaAIVAPStreamEngine {
    static let shared = MaAIVAPStreamEngine()

    /// Trained with noise ("mc"), Kyoto Japanese. MIT (MaAI) + CC BY 4.0 (Mimi encoder).
    enum Model {
        static let fileName = "MaAI-VAP-59M-medium-mc-jp-kyoto-v3-F32.gguf"
        static let revision = "41fb7b468da7f0ed620099790bd1a5b60b08e4bb"
        static let byteCount: Int64 = 235_793_440
        static let sha256 = "52869bb223503aed7a9f92c8eddc3b4b28e0b81a0506350c5d242e5b325d31da"
        static var url: URL? {
            URL(string: "https://huggingface.co/sakasegawa/vap_jp_kyoto-GGUF/resolve/\(revision)/\(fileName)")
        }
    }

    static let useGPUKey = "vap.useGPU"

    private var stream: MaAIVAPStream?
    private var loadedDevice = ""
    private var downloadTask: Task<Void, Error>?

    static var modelURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "MaAIVAPv3", directoryHint: .isDirectory)
            .appending(path: Model.fileName)
    }

    /// The file only gets its final name after its hash was checked, so its size is enough here.
    static var isInstalled: Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: modelURL.path))?[.size] as? NSNumber
        return size?.int64Value == Model.byteCount
    }

    static var preferredDevice: String {
        UserDefaults.standard.bool(forKey: useGPUKey) ? "gpu" : "cpu"
    }

    /// Loads the model if needed and starts an empty stream for a new conversation.
    func begin() throws -> String {
        let device = Self.preferredDevice
        if let stream, loadedDevice == device {
            try stream.restart()
        } else {
            stream = nil
            stream = try MaAIVAPStream(modelPath: Self.modelURL.path, device: device, threads: 2)
            loadedDevice = device
        }
        return device
    }

    func push(user: [Float], ai: [Float]) throws -> [MaAIVAPResult] {
        guard let stream else { throw ConversationError.message("MaAI VAP v3 がロードされていません") }
        return try stream.push(user: user, ai: ai)
    }

    func unload() {
        stream = nil
        loadedDevice = ""
    }

    struct Benchmark: Sendable {
        let device: String
        let threads: Int
        let loadMs: Double
        let firstMs: Double
        let medianMs: Double
        let maxMs: Double

        var dictionary: [String: Any] {
            [
                "device": device, "threads": threads, "load_ms": loadMs,
                "first_ms": firstMs, "median_ms": medianMs, "max_ms": maxMs,
            ]
        }
    }

    /// Times a separate stream, so a running conversation keeps its state.
    func benchmark(device: String, threads: Int32, frames: Int = 40) throws -> Benchmark {
        let loadStart = ProcessInfo.processInfo.systemUptime
        let bench = try MaAIVAPStream(modelPath: Self.modelURL.path, device: device, threads: threads)
        let loadMs = (ProcessInfo.processInfo.systemUptime - loadStart) * 1000.0
        let silence = [Float](repeating: 0, count: MaAIVAPStream.frameSamples)
        var times: [Double] = []
        for _ in 0..<frames {
            times.append(contentsOf: try bench.push(user: silence, ai: silence).map(\.elapsedMs))
        }
        // The first GPU frames include kernel compilation.
        let steady = times.dropFirst(5).sorted()
        return Benchmark(
            device: device, threads: Int(threads), loadMs: loadMs, firstMs: times.first ?? 0,
            medianMs: steady.isEmpty ? 0 : steady[steady.count / 2], maxMs: steady.last ?? 0
        )
    }

    /// Downloads the model once, however many callers wait. Stopping a conversation does not cancel it.
    func ensureDownloaded() async throws {
        if Self.isInstalled { return }
        let task = downloadTask ?? Task { try await Self.download() }
        downloadTask = task
        defer { downloadTask = nil }
        try await task.value
    }

    /// Downloads and verifies the model. Wi-Fi only: the file is 236 MB.
    private static func download() async throws {
        guard let remote = Model.url else { throw ConversationError.message("MaAI VAP v3 のURLが不正です") }
        var request = URLRequest(url: remote, timeoutInterval: 120)
        request.setValue("TalkWithAI/1.0", forHTTPHeaderField: "User-Agent")
        request.allowsCellularAccess = false
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw ConversationError.message("MaAI VAP v3 のダウンロードに失敗しました (HTTP \(status))")
        }
        #if canImport(CryptoKit)
        guard try hash(of: temporary) == Model.sha256 else {
            throw ConversationError.message("MaAI VAP v3 のファイルが壊れています。次回の会話開始時に再取得します")
        }
        #endif
        let fm = FileManager.default
        var folder = modelURL.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        #if !os(Linux)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        #endif
        if fm.fileExists(atPath: modelURL.path) { try fm.removeItem(at: modelURL) }
        try fm.moveItem(at: temporary, to: modelURL)
    }

    #if canImport(CryptoKit)
    private static func hash(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
