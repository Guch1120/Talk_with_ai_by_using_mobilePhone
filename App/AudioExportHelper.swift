import AVFoundation
import SwiftUI
import UIKit

enum AudioExportFormat: String, CaseIterable {
    case wav
    case mp4

    var fileExtension: String { rawValue }
    var label: String {
        switch self {
        case .wav: return "WAV で保存・共有"
        case .mp4: return "MP4 (AAC) で保存・共有"
        }
    }
}

enum AudioExportHelper {
    /// Concatenates one or more WAV Data blobs into a single 16-bit mono PCM WAV Data
    /// with an optional silence gap between clips.
    static func concatenateWAVs(_ wavList: [Data], gapSeconds: Double = 0.35) -> Data? {
        let valid = wavList.filter { $0.count > 44 }
        guard !valid.isEmpty else { return nil }
        if valid.count == 1 { return valid[0] }

        var decoded: [(samples: [Float], sampleRate: Double)] = []
        for wav in valid {
            if let item = decodeWAVToMonoFloat(wav) {
                decoded.append(item)
            }
        }
        guard !decoded.isEmpty else { return valid.first }
        let targetRate = decoded[0].sampleRate
        let gapSamples = max(0, Int(targetRate * gapSeconds))
        var merged: [Float] = []

        for (idx, item) in decoded.enumerated() {
            if idx > 0 && gapSamples > 0 {
                merged.append(contentsOf: repeatElement(Float(0), count: gapSamples))
            }
            if abs(item.sampleRate - targetRate) < 1.0 {
                merged.append(contentsOf: item.samples)
            } else {
                merged.append(contentsOf: resampleLinear(item.samples, from: item.sampleRate, to: targetRate))
            }
        }
        return encodeMonoFloatToWAV(merged, sampleRate: Int(targetRate.rounded()))
    }

    /// Writes `wavData` to a temporary `.wav` or `.mp4` (AAC) file ready for `UIActivityViewController`.
    static func exportFile(wavData: Data, format: AudioExportFormat, suggestedName: String) async throws -> URL {
        let safeBase = sanitizeFilename(suggestedName)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TalkWithAI_Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let timestamp = Int(Date().timeIntervalSince1970)
        let wavURL = dir.appendingPathComponent("\(safeBase)_\(timestamp).wav")
        try wavData.write(to: wavURL, options: .atomic)

        if format == .wav {
            return wavURL
        }

        let mp4URL = dir.appendingPathComponent("\(safeBase)_\(timestamp).mp4")
        try? FileManager.default.removeItem(at: mp4URL)
        try await convertWAVFileToMP4(inputURL: wavURL, outputURL: mp4URL)
        try? FileManager.default.removeItem(at: wavURL)
        return mp4URL
    }

    /// Converts a local WAV file into an `.mp4` (MPEG-4 AAC) audio file using AVAssetReader + AVAssetWriter.
    private static func convertWAVFileToMP4(inputURL: URL, outputURL: URL) async throws {
        let asset = AVURLAsset(url: inputURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = audioTracks.first else {
            throw NSError(domain: "AudioExportHelper", code: -1, userInfo: [NSLocalizedDescriptionKey: "音声トラックが見つかりません"])
        }

        let reader = try AVAssetReader(asset: asset)
        let readerOutputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: readerOutputSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw NSError(domain: "AudioExportHelper", code: -2, userInfo: [NSLocalizedDescriptionKey: "WAV読み込みの初期化に失敗しました"])
        }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let sampleRate: Double = 44_100
        let writerInputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: 128_000,
        ]
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerInputSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            throw NSError(domain: "AudioExportHelper", code: -3, userInfo: [NSLocalizedDescriptionKey: "MP4書き出しの初期化に失敗しました"])
        }
        writer.add(writerInput)

        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? NSError(domain: "AudioExportHelper", code: -4, userInfo: [NSLocalizedDescriptionKey: "変換を開始できませんでした"])
        }
        writer.startSession(atSourceTime: .zero)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "talkwithai.audio.export.mp4")
            writerInput.requestMediaDataWhenReady(on: queue) {
                while writerInput.isReadyForMoreMediaData {
                    if let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                        if !writerInput.append(sampleBuffer) {
                            reader.cancelReading()
                            writerInput.markAsFinished()
                            cont.resume(throwing: writer.error ?? NSError(domain: "AudioExportHelper", code: -5, userInfo: [NSLocalizedDescriptionKey: "MP4書き込みエラー"]))
                            return
                        }
                    } else {
                        writerInput.markAsFinished()
                        if reader.status == .failed {
                            cont.resume(throwing: reader.error ?? NSError(domain: "AudioExportHelper", code: -6, userInfo: [NSLocalizedDescriptionKey: "WAV読み込みエラー"]))
                            return
                        }
                        writer.finishWriting {
                            if writer.status == .completed {
                                cont.resume()
                            } else {
                                cont.resume(throwing: writer.error ?? NSError(domain: "AudioExportHelper", code: -7, userInfo: [NSLocalizedDescriptionKey: "MP4完了エラー"]))
                            }
                        }
                        return
                    }
                }
            }
        }
    }

    @MainActor
    static func presentShareSheet(for url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }

    // MARK: - Lightweight WAV PCM Helpers

    private static func decodeWAVToMonoFloat(_ data: Data) -> (samples: [Float], sampleRate: Double)? {
        guard data.count >= 44 else { return nil }
        guard String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else { return nil }

        var offset = 12
        var audioFormat: UInt16 = 1
        var numChannels: UInt16 = 1
        var sampleRate: UInt32 = 24_000
        var bitsPerSample: UInt16 = 16
        var pcmRange: Range<Int>?

        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let bodyStart = offset + 8
            let bodyEnd = min(data.count, bodyStart + chunkSize)
            if chunkID == "fmt " && bodyEnd - bodyStart >= 16 {
                audioFormat = readUInt16LE(data, at: bodyStart)
                numChannels = max(1, readUInt16LE(data, at: bodyStart + 2))
                sampleRate = max(8_000, readUInt32LE(data, at: bodyStart + 4))
                bitsPerSample = readUInt16LE(data, at: bodyStart + 14)
            } else if chunkID == "data" {
                pcmRange = bodyStart..<bodyEnd
                break
            }
            offset = bodyStart + chunkSize + (chunkSize % 2)
        }

        guard let range = pcmRange, range.count > 0 else { return nil }
        let bytesPerSample = max(1, Int(bitsPerSample) / 8)
        let chCount = Int(numChannels)
        let frameCount = range.count / (bytesPerSample * chCount)
        guard frameCount > 0 else { return nil }

        var out = [Float](repeating: 0, count: frameCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.advanced(by: range.lowerBound) else { return }
            if audioFormat == 1 && bitsPerSample == 16 {
                let ptr = base.assumingMemoryBound(to: Int16.self)
                for f in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<chCount {
                        sum += Float(Int16(littleEndian: ptr[f * chCount + c])) / 32768.0
                    }
                    out[f] = sum / Float(chCount)
                }
            } else if audioFormat == 3 && bitsPerSample == 32 {
                let ptr = base.assumingMemoryBound(to: UInt32.self)
                for f in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<chCount {
                        sum += Float(bitPattern: UInt32(littleEndian: ptr[f * chCount + c]))
                    }
                    out[f] = sum / Float(chCount)
                }
            }
        }
        return (out, Double(sampleRate))
    }

    private static func resampleLinear(_ input: [Float], from srcRate: Double, to dstRate: Double) -> [Float] {
        guard !input.isEmpty, srcRate > 0, dstRate > 0 else { return input }
        let ratio = srcRate / dstRate
        let outCount = max(1, Int((Double(input.count) / ratio).rounded()))
        var out = [Float](repeating: 0, count: outCount)
        let lastIdx = input.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = min(lastIdx, Int(pos))
            let nextIdx = min(lastIdx, idx + 1)
            let frac = Float(pos - Double(idx))
            out[i] = input[idx] * (1.0 - frac) + input[nextIdx] * frac
        }
        return out
    }

    private static func encodeMonoFloatToWAV(_ samples: [Float], sampleRate: Int) -> Data {
        let dataBytes = samples.count * 2
        var wav = Data(capacity: 44 + dataBytes)
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(contentsOf: uint32LE(UInt32(36 + dataBytes)))
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.append(contentsOf: uint32LE(16))
        wav.append(contentsOf: uint16LE(1))
        wav.append(contentsOf: uint16LE(1))
        wav.append(contentsOf: uint32LE(UInt32(sampleRate)))
        wav.append(contentsOf: uint32LE(UInt32(sampleRate * 2)))
        wav.append(contentsOf: uint16LE(2))
        wav.append(contentsOf: uint16LE(16))
        wav.append(contentsOf: "data".utf8)
        wav.append(contentsOf: uint32LE(UInt32(dataBytes)))
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let i16 = Int16(clamped * 32767.0)
            wav.append(contentsOf: uint16LE(UInt16(bitPattern: i16)))
        }
        return wav
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func uint16LE(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }

    private static func uint32LE(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<> \n\r\t")
        let parts = raw.components(separatedBy: invalid).filter { !$0.isEmpty }
        let joined = parts.joined(separator: "_")
        return joined.isEmpty ? "talkwithai_audio" : String(joined.prefix(40))
    }
}

/// Reusable compact menu button that exports a WAV `Data` blob as `.wav` or `.mp4` via iOS share sheet.
struct AudioExportMenuButton: View {
    let title: String
    let suggestedName: String
    let wavProvider: () -> Data?
    var compactIconOnly: Bool = false

    @State private var isExporting = false
    @State private var exportError: String?

    var body: some View {
        Menu {
            ForEach(AudioExportFormat.allCases, id: \.self) { fmt in
                Button {
                    Task { await runExport(format: fmt) }
                } label: {
                    Label(fmt.label, systemImage: fmt == .wav ? "waveform" : "film")
                }
            }
        } label: {
            if isExporting {
                ProgressView()
                    .controlSize(.mini)
            } else if compactIconOnly {
                Image(systemName: "square.and.arrow.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label(title, systemImage: "square.and.arrow.down")
                    .font(.caption.weight(.medium))
            }
        }
        .disabled(isExporting)
        .alert("音声の保存に失敗しました", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    @MainActor
    private func runExport(format: AudioExportFormat) async {
        guard let wav = wavProvider(), wav.count > 44 else {
            exportError = "保存できる音声データがありません"
            return
        }
        isExporting = true
        defer { isExporting = false }
        do {
            let url = try await AudioExportHelper.exportFile(
                wavData: wav,
                format: format,
                suggestedName: suggestedName
            )
            AudioExportHelper.presentShareSheet(for: url)
        } catch {
            exportError = error.localizedDescription
        }
    }
}
