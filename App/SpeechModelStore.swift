import Combine
import FluidAudio
import Foundation
import WhisperKit

struct WhisperVariant: Identifiable, Sendable {
    let repository: String
    let folder: String
    var id: String { repository + "/" + folder }
}

enum SynthesisEngine: String, CaseIterable, Identifiable {
    case apple = "iPhone標準"
    case kokoroJapanese = "Kokoro 日本語"
    case kokoroEnglish = "Kokoro 英語"
    case pocketClone = "PocketTTS 複製音声（英語）"

    var id: String { rawValue }
}

@MainActor
final class SpeechModelStore: ObservableObject {
    @Published private(set) var transcriptionModel: String? = UserDefaults.standard.string(forKey: "asr.label")
    @Published private(set) var synthesisEngine = SynthesisEngine(
        rawValue: UserDefaults.standard.string(forKey: "tts.engine") ?? ""
    ) ?? .apple
    @Published private(set) var progress: Double?
    @Published private(set) var status = ""
    @Published private(set) var isPreparing = false

    private static let root = URL.applicationSupportDirectory.appending(path: "SpeechModels")
    private var whisper: WhisperKit?
    private var kokoro: KokoroAneManager?
    private var pocket: PocketTtsManager?
    private var clonedVoice: PocketTtsVoiceData?

    private static let voiceFile = root.appending(path: "custom_audio_prompt.bin")

    func useAppleRecognition() {
        whisper = nil
        transcriptionModel = nil
        UserDefaults.standard.removeObject(forKey: "asr.label")
        UserDefaults.standard.removeObject(forKey: "asr.path")
    }

    func prepare(_ model: WhisperVariant) async {
        guard !isPreparing else { return }
        isPreparing = true
        progress = 0
        status = "WhisperKitをダウンロード中"
        defer { isPreparing = false; progress = nil }
        do {
            let folder = try await WhisperKit.download(
                variant: model.folder, downloadBase: Self.root, from: model.repository
            ) { [weak self] progress in
                let fraction = progress.fractionCompleted
                Task { @MainActor in self?.progress = fraction }
            }
            status = "WhisperKitをロード中"
            let prepared = try await loadWhisper(folder)
            whisper = prepared
            transcriptionModel = model.id
            UserDefaults.standard.set(model.id, forKey: "asr.label")
            UserDefaults.standard.set(folder.path, forKey: "asr.path")
            status = "音声認識モデルを切り替えました"
        } catch {
            status = error.localizedDescription
        }
    }

    func prepareSynthesis(_ engine: SynthesisEngine) async {
        guard !isPreparing else { return }
        if engine == .apple {
            kokoro = nil
            pocket = nil
            synthesisEngine = engine
            UserDefaults.standard.set(engine.rawValue, forKey: "tts.engine")
            return
        }
        isPreparing = true
        status = "音声モデルと辞書を取得・ロード中"
        defer { isPreparing = false }
        do {
            if engine == .pocketClone {
                let manager = newPocket()
                let voice = try manager.loadClonedVoice(from: Self.voiceFile)
                try await manager.initialize()
                pocket = manager
                clonedVoice = voice
                kokoro = nil
                setSynthesis(engine)
                return
            }
            let manager = newKokoro(engine)
            try await manager.initialize()
            let sample = engine == .kokoroJapanese ? "こんにちは。" : "Hello."
            _ = try await manager.synthesize(text: sample)
            kokoro = manager
            pocket = nil
            setSynthesis(engine)
        } catch {
            status = error.localizedDescription
        }
    }

    func importClonedVoice(_ result: Result<URL, Error>) async {
        guard !isPreparing else { return }
        isPreparing = true
        status = "複製音声を準備中"
        defer { isPreparing = false }
        do {
            let source = try result.get()
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let manager = newPocket()
            try await manager.initialize()
            let voice: PocketTtsVoiceData
            if source.pathExtension.lowercased() == "bin" {
                voice = try manager.loadClonedVoice(from: source)
            } else {
                voice = try await manager.cloneVoice(from: source)
            }
            _ = try await manager.synthesize(text: "Hello. This is a voice test.", voiceData: voice)
            try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
            let staging = Self.root.appending(path: UUID().uuidString + "_audio_prompt.bin")
            defer { try? FileManager.default.removeItem(at: staging) }
            try manager.saveClonedVoice(voice, to: staging)
            if FileManager.default.fileExists(atPath: Self.voiceFile.path) {
                _ = try FileManager.default.replaceItemAt(Self.voiceFile, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: Self.voiceFile)
            }
            pocket = manager
            clonedVoice = voice
            kokoro = nil
            setSynthesis(.pocketClone)
        } catch {
            status = error.localizedDescription
        }
    }

    private func setSynthesis(_ engine: SynthesisEngine) {
        synthesisEngine = engine
        UserDefaults.standard.set(engine.rawValue, forKey: "tts.engine")
        status = "音声合成モデルを切り替えました"
    }

    func recognize(_ pcm: Data) async throws -> String? {
        guard transcriptionModel != nil else { return nil }
        if whisper == nil {
            guard let path = UserDefaults.standard.string(forKey: "asr.path") else {
                throw ConversationError.message("WhisperKitモデルを再登録してください")
            }
            whisper = try await loadWhisper(URL(fileURLWithPath: path))
        }
        guard let whisper else { throw ConversationError.message("WhisperKitをロードできません") }
        let input = pcm.withUnsafeBytes { bytes in
            (0..<(bytes.count / 2)).map { offset in
                let bits = bytes.loadUnaligned(fromByteOffset: offset * 2, as: Int16.self)
                return Float(Int16(littleEndian: bits)) / 32768
            }
        }
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let options = DecodingOptions(language: language, skipSpecialTokens: true, withoutTimestamps: true)
        let result: [TranscriptionResult] = try await whisper.transcribe(audioArray: input, decodeOptions: options)
        let text = result.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ConversationError.message("音声を認識できませんでした") }
        return text
    }

    func synthesize(_ text: String) async throws -> Data? {
        guard synthesisEngine != .apple else { return nil }
        if synthesisEngine == .pocketClone {
            if pocket == nil {
                let manager = newPocket()
                clonedVoice = try manager.loadClonedVoice(from: Self.voiceFile)
                try await manager.initialize()
                pocket = manager
            }
            guard let pocket, let clonedVoice else {
                throw ConversationError.message("複製音声を登録してください")
            }
            return try await pocket.synthesize(text: text, voiceData: clonedVoice)
        }
        if kokoro == nil { kokoro = newKokoro(synthesisEngine) }
        return try await kokoro?.synthesize(text: text)
    }

    private func loadWhisper(_ folder: URL) async throws -> WhisperKit {
        try await WhisperKit(WhisperKitConfig(modelFolder: folder.path, load: true, download: false))
    }

    private func newPocket() -> PocketTtsManager {
        PocketTtsManager(language: .english2026Apr, directory: Self.root)
    }

    private func newKokoro(_ engine: SynthesisEngine) -> KokoroAneManager {
        KokoroAneManager(variant: engine == .kokoroJapanese ? .japanese : .english,
                         directory: Self.root, version: .v3)
    }
}
