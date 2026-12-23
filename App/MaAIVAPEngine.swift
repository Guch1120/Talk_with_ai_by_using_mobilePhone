import CoreML
import Foundation

struct MaAIVAPResult: Sendable, Equatable {
    /// Probability [0...1] that user / AI will speak in the immediate next 0.0...0.6s window.
    let pNowUser: Float
    let pNowAI: Float
    /// Probability [0...1] that user / AI will speak in the 0.6...2.0s window.
    let pFutureUser: Float
    let pFutureAI: Float
    /// Current-frame 2-channel Voice Activity probabilities [0...1].
    let vadUser: Float
    let vadAI: Float
    let elapsedMs: Double

    var summary: String {
        String(
            format: "VAP(%.1fms) pNow[U:%.2f A:%.2f] pFut[U:%.2f A:%.2f] vad[U:%.2f A:%.2f]",
            elapsedMs, pNowUser, pNowAI, pFutureUser, pFutureAI, vadUser, vadAI
        )
    }
}

/// On-device Core ML wrapper for Kyoto University's MaAI VAP (`maai-kyoto/vap_jp_kyoto`, MIT license).
/// Takes synchronized 5-second 16 kHz mono Float32 waveforms from BOTH channels:
///   - `audio1`: user microphone `[1, 1, 80000]`
///   - `audio2`: AI speaker playback `[1, 1, 80000]`
/// and predicts continuous 2-channel turn-taking (`p_now`, `p_future`) and `vad` probabilities on ANE/CPU.
actor MaAIVAPCoreMLEngine {
    static let shared = MaAIVAPCoreMLEngine()

    static let sampleRate: Int = 16_000
    static let windowSamples: Int = 80_000 // 5.0 seconds at 16 kHz
    static let releaseBaseURL = "https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/releases/download/vap-models-v1"

    private static let assetMapping: [(remoteName: String, localRelPath: String)] = [
        ("vap_manifest.json", "MaAI_VAP_JP_10Hz_5s.mlpackage/Manifest.json"),
        ("vap_model.mlmodel", "MaAI_VAP_JP_10Hz_5s.mlpackage/Data/com.apple.CoreML/model.mlmodel"),
        ("vap_weight.bin", "MaAI_VAP_JP_10Hz_5s.mlpackage/Data/com.apple.CoreML/weights/weight.bin"),
    ]

    private var model: MLModel?
    private(set) var lastLoadError: String = ""

    static var rootDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "MaAIVAPCoreML_v2", directoryHint: .isDirectory)
    }

    static var packageURL: URL {
        rootDirectory.appending(path: "MaAI_VAP_JP_10Hz_5s.mlpackage", directoryHint: .isDirectory)
    }

    static var compiledModelURL: URL {
        rootDirectory.appending(path: "MaAI_VAP_JP_10Hz_5s.mlmodelc", directoryHint: .isDirectory)
    }

    static var isPackageInstalled: Bool {
        let fm = FileManager.default
        return assetMapping.allSatisfy { item in
            let url = rootDirectory.appending(path: item.localRelPath)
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

    func ensureLoaded(onStatus: (@Sendable (String) -> Void)? = nil) async throws {
        if model != nil { return }
        lastLoadError = ""

        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: Self.compiledModelURL.path) {
                if !Self.isPackageInstalled {
                    onStatus?("MaAI VAP 日本語2chモデル (13MB) をダウンロード中...")
                    try await downloadPackageFiles()
                }
                onStatus?("MaAI VAP (Core ML) をコンパイル中...")
                let tempCompiled = try await MLModel.compileModel(at: Self.packageURL)
                try fm.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
                if fm.fileExists(atPath: Self.compiledModelURL.path) {
                    try fm.removeItem(at: Self.compiledModelURL)
                }
                try fm.moveItem(at: tempCompiled, to: Self.compiledModelURL)
            }

            onStatus?("MaAI VAP (Core ML) をロード中...")
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let loaded = try MLModel(contentsOf: Self.compiledModelURL, configuration: config)
            self.model = loaded
        } catch {
            lastLoadError = error.localizedDescription
            throw error
        }
    }

    /// Runs 2-channel Voice Activity Projection on trailing <=5s 16 kHz Float32 audio for User (`audio1`) and AI (`audio2`).
    func predict(userSamples16k: [Float], aiSamples16k: [Float]) throws -> MaAIVAPResult {
        guard let model else {
            throw ConversationError.message("MaAI VAP モデルがロードされていません")
        }

        let started = ProcessInfo.processInfo.systemUptime
        let a1 = try makePaddedArray(from: userSamples16k)
        let a2 = try makePaddedArray(from: aiSamples16k)

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "audio1": MLFeatureValue(multiArray: a1),
            "audio2": MLFeatureValue(multiArray: a2),
        ])
        let output = try model.prediction(from: input)

        func readPair(_ name: String) -> (Float, Float) {
            guard let arr = output.featureValue(for: name)?.multiArrayValue, arr.count >= 2 else {
                return (0.5, 0.5)
            }
            return (max(0, min(1, arr[0].floatValue)), max(0, min(1, arr[1].floatValue)))
        }

        let pNow = readPair("p_now")
        let pFut = readPair("p_future")
        let vad = readPair("vad")
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0

        return MaAIVAPResult(
            pNowUser: pNow.0,
            pNowAI: pNow.1,
            pFutureUser: pFut.0,
            pFutureAI: pFut.1,
            vadUser: vad.0,
            vadAI: vad.1,
            elapsedMs: elapsedMs
        )
    }

    private func makePaddedArray(from samples: [Float]) throws -> MLMultiArray {
        let arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.windowSamples)], dataType: .float32)
        let dst = arr.dataPointer.assumingMemoryBound(to: Float.self)
        let copyCount = min(samples.count, Self.windowSamples)
        let padCount = Self.windowSamples - copyCount
        if padCount > 0 {
            dst.initialize(repeating: 0, count: padCount)
        }
        if copyCount > 0 {
            let srcStart = samples.count - copyCount
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    dst.advanced(by: padCount).update(from: base.advanced(by: srcStart), count: copyCount)
                }
            }
        }
        return arr
    }

    private func downloadPackageFiles() async throws {
        let fm = FileManager.default
        let tempRoot = Self.rootDirectory.appending(path: "downloading_\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tempRoot) }

        for item in Self.assetMapping {
            guard let remoteURL = URL(string: "\(Self.releaseBaseURL)/\(item.remoteName)") else {
                throw ConversationError.message("MaAI VAP ダウンロードURLが不正です")
            }
            var req = URLRequest(url: remoteURL, timeoutInterval: 90)
            req.setValue("TalkWithAI/1.0", forHTTPHeaderField: "User-Agent")
            let (tempFile, response) = try await URLSession.shared.download(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw ConversationError.message("MaAI VAP のダウンロードに失敗しました (HTTP \(code))")
            }
            let dest = tempRoot.appending(path: item.localRelPath)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: tempFile, to: dest)
        }

        try fm.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: Self.packageURL.path) {
            try fm.removeItem(at: Self.packageURL)
        }
        let stagedPkg = tempRoot.appending(path: "MaAI_VAP_JP_10Hz_5s.mlpackage", directoryHint: .isDirectory)
        try fm.moveItem(at: stagedPkg, to: Self.packageURL)
    }
}
