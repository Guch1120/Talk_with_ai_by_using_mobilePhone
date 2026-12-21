import CoreML
import Foundation

/// On-device Core ML wrapper for Pipecat's Smart Turn v3.2 (`aufklarer/Smart-Turn-v3.2-CoreML`).
/// Takes the trailing 8 seconds of 16 kHz mono Float32 audio (`[1, 128000]`, front-padded with zeros)
/// and returns the end-of-turn completion probability (`[1, 1]`, 0.0...1.0) in ~3.5-8 ms on ANE/CPU.
/// The Whisper log-mel front-end and waveform normalization are compiled inside the model graph.
actor SmartTurnCoreMLEngine {
    static let shared = SmartTurnCoreMLEngine()

    static let sampleRate: Int = 16_000
    static let windowSamples: Int = 128_000 // 8.0 seconds at 16 kHz
    static let repoBaseURL = "https://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML/resolve/main"
    private static let relativeFiles: [String] = [
        "smart_turn.mlmodelc/coremldata.bin",
        "smart_turn.mlmodelc/model.mil",
        "smart_turn.mlmodelc/analytics/coremldata.bin",
        "smart_turn.mlmodelc/weights/weight.bin"
    ]

    private var model: MLModel?

    static var rootDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "SmartTurnCoreML", directoryHint: .isDirectory)
    }

    static var compiledModelURL: URL {
        rootDirectory.appending(path: "smart_turn.mlmodelc", directoryHint: .isDirectory)
    }

    static var isInstalled: Bool {
        let fm = FileManager.default
        return relativeFiles.allSatisfy { rel in
            let url = rootDirectory.appending(path: rel)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else {
                return false
            }
            return size.int64Value > 0
        }
    }

    func isLoaded() -> Bool {
        model != nil
    }

    func unload() {
        model = nil
    }

    /// Downloads (~16.8 MB) if needed and loads the pre-compiled `.mlmodelc` on CPU + Neural Engine.
    func ensureLoaded(onStatus: (@Sendable (String) -> Void)? = nil) async throws {
        if model != nil { return }

        if !Self.isInstalled {
            onStatus?("Smart Turn v3.2 (16.8MB) をダウンロード中...")
            try await downloadModelFiles()
        }

        onStatus?("Smart Turn v3.2 (Core ML) をロード中...")
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        let loaded = try MLModel(contentsOf: Self.compiledModelURL, configuration: config)
        self.model = loaded
    }

    /// Evaluates whether the speaker has completed their turn from the trailing <= 8s of 16 kHz audio.
    func predictCompletion(samples16k: [Float]) throws -> (probability: Float, elapsedMs: Double) {
        guard let model else {
            throw ConversationError.message("Smart Turn モデルがロードされていません")
        }

        let started = ProcessInfo.processInfo.systemUptime
        let multiArray = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples)], dataType: .float32)
        let dst = multiArray.dataPointer.assumingMemoryBound(to: Float.self)

        let copyCount = min(samples16k.count, Self.windowSamples)
        let padCount = Self.windowSamples - copyCount
        if padCount > 0 {
            dst.initialize(repeating: 0, count: padCount)
        }
        if copyCount > 0 {
            let srcStart = samples16k.count - copyCount
            samples16k.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    dst.advanced(by: padCount).update(from: base.advanced(by: srcStart), count: copyCount)
                }
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: multiArray)])
        let output = try model.prediction(from: input)

        let prob: Float
        if let arr = output.featureValue(for: "probability")?.multiArrayValue, arr.count > 0 {
            prob = arr[0].floatValue
        } else if let firstName = output.featureNames.first,
                  let arr = output.featureValue(for: firstName)?.multiArrayValue, arr.count > 0 {
            prob = arr[0].floatValue
        } else {
            throw ConversationError.message("Smart Turn の出力を取得できませんでした")
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        return (max(0, min(1, prob)), elapsedMs)
    }

    private func downloadModelFiles() async throws {
        let fm = FileManager.default
        let tempRoot = Self.rootDirectory.appending(path: "downloading_\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tempRoot) }

        for rel in Self.relativeFiles {
            guard let remoteURL = URL(string: "\(Self.repoBaseURL)/\(rel)") else {
                throw ConversationError.message("Smart Turn ダウンロードURLが不正です")
            }
            var req = URLRequest(url: remoteURL, timeoutInterval: 60)
            req.setValue("TalkWithAI/1.0", forHTTPHeaderField: "User-Agent")
            let (tempFile, response) = try await URLSession.shared.download(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw ConversationError.message("Smart Turn のダウンロードに失敗しました (\(rel))")
            }
            let destURL = tempRoot.appending(path: rel)
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: tempFile, to: destURL)
        }

        try fm.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
        let stagedModelc = tempRoot.appending(path: "smart_turn.mlmodelc", directoryHint: .isDirectory)
        let finalModelc = Self.compiledModelURL
        if fm.fileExists(atPath: finalModelc.path) {
            try fm.removeItem(at: finalModelc)
        }
        try fm.moveItem(at: stagedModelc, to: finalModelc)
    }
}
