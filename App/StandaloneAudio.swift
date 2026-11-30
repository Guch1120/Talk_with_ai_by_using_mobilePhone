import AVFoundation
import Foundation

@MainActor
final class StandaloneAudio {
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?

    func record() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw ConversationError.message("iPhoneの設定でマイクを許可してください")
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("wav")
        do {
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            guard recorder.record(forDuration: 5) else {
                throw ConversationError.message("マイクで録音できません")
            }
            self.recorder = recorder
        } catch {
            try? FileManager.default.removeItem(at: url)
            deactivate()
            throw error
        }
    }

    func endRecording() throws -> Data {
        guard let recorder else { throw ConversationError.message("録音データがありません") }
        recorder.stop()
        self.recorder = nil
        defer { try? FileManager.default.removeItem(at: recorder.url) }
        deactivate()
        let file = try AVAudioFile(forReading: recorder.url, commonFormat: .pcmFormatInt16, interleaved: true)
        guard file.length > 0, file.length <= 80_000,
              file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ConversationError.message("録音した音声の形式を読み込めません")
        }
        try file.read(into: buffer)
        guard let samples = buffer.int16ChannelData?[0] else {
            throw ConversationError.message("録音した音声を読み込めません")
        }
        return Data(bytes: samples, count: Int(buffer.frameLength) * 2)
    }

    func play(_ data: Data) async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        defer {
            player?.stop()
            player = nil
            deactivate()
        }
        let player = try AVAudioPlayer(data: data)
        self.player = player
        guard player.play() else { throw ConversationError.message("応答を再生できません") }
        while player.isPlaying {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
