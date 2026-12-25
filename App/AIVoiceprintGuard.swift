import Accelerate
import Foundation

/// Lightweight on-device AI voiceprint & backchannel guard for Full-Duplex Phase 2.
/// Extracts 48-dim log-mel spectral envelope profiles (24-band mean + std) via Accelerate vDSP
/// in <0.5ms with zero extra model downloads, so residual AI speaker echo can be distinguished
/// from human interruptions and short conversational backchannels can pass through seamlessly.
final class AIVoiceprintGuard: @unchecked Sendable {
    static let shared = AIVoiceprintGuard()

    private let lock = NSLock()
    private var aiProfileVector: [Float]?
    private var enrolledCount: Int = 0
    private var lastSimilarity: Float = 0
    private var lastDecisionSummary: String = ""

    private let fftSize = 512
    private let hopSize = 256
    private let numBands = 24

    private init() {}

    var diagnosticsSnapshot: (enrolled: Bool, lastSimilarity: Float, lastDecision: String) {
        lock.lock()
        defer { lock.unlock() }
        return (aiProfileVector != nil, lastSimilarity, lastDecisionSummary)
    }

    func resetProfile() {
        lock.lock()
        aiProfileVector = nil
        enrolledCount = 0
        lastSimilarity = 0
        lastDecisionSummary = ""
        lock.unlock()
    }

    /// Enrolls a newly synthesized AI TTS WAV clip into the running AI voiceprint profile (EMA).
    func enrollAITTSWav(_ wavData: Data) {
        guard let pcm16k = decodeWAVTo16kFloat(wavData), pcm16k.count >= 2400 else { return }
        guard let vec = extractSpectralEnvelope48(samples16k: pcm16k) else { return }
        lock.lock()
        if let existing = aiProfileVector, existing.count == vec.count {
            let alpha: Float = enrolledCount < 4 ? 0.35 : 0.15
            aiProfileVector = zip(existing, vec).map { $0 * (1.0 - alpha) + $1 * alpha }
            enrolledCount += 1
        } else {
            aiProfileVector = vec
            enrolledCount = 1
        }
        lock.unlock()
    }

    /// Computes cosine similarity (0...1) between a 16kHz Int16 PCM capture and the active AI voiceprint.
    func similarityToAI(pcm16kInt16: Data) -> Float? {
        let samples = int16PCMToFloat(pcm16kInt16)
        guard samples.count >= 1600 else { return nil }
        guard let candidate = extractSpectralEnvelope48(samples16k: samples) else { return nil }
        lock.lock()
        let ref = aiProfileVector
        lock.unlock()
        guard let ref, ref.count == candidate.count else { return nil }
        let sim = cosineSimilarity(ref, candidate)
        lock.lock()
        lastSimilarity = sim
        lock.unlock()
        return sim
    }

    /// One or more reactions in a row, and nothing else: "そうそう", "へえそうなんですね", "うんうんでしょうね".
    /// Requests ("待って", "違う"), real questions ("なんで") and answers with content do not match.
    private static let jaReactionPattern: String = {
        let units = [
            "ふふ+", "はは+", "あはは+", "ふっ", "ん[ーん]*", "う+ん", "うー+ん", "あ[ーあっ]*", "お[ーおっ]*", "え[ーえっ]*",
            "へ[ーえぇ]+", "ほ[ーうぉ]+", "ふー?ん", "はい", "ねー?",
            "そう(そう|か|っか|ね|よ|よね|だね|だよ|だよね|だな|です|ですか|ですね|ですよね|なの|なのね|なんだ|なんだね|なんだよ|なんです|なんですか|なんですね|いうことか?|かも|かもね)*ー?",
            "そっ?か+", "(だ|です)?よ?ねー?", "でしょう?ね?", "だろうね", "かもね?", "(たし|確)かにね?", "(なる|成る)(ほど|程)(ね|です|ですね)?ー?",
            "(わか|分か|解)(る|るわ|るよ|ります|りました|った)ー?", "(いい|良い)(ね|よね|な|じゃん|ですね|ですよね)ー?", "いいね", "(すご|凄)(い|ー?い|っ)(ね|な|ですね)?",
            "まじ(か|で|だ)?", "マジ(か|で|だ)?", "(ほんと|本当)(に|だ|だね|ですか|ですね)?", "やばい?(ね|な)?", "さすが(だね|ですね)?",
            "(おもしろ|面白)い?(ね|な|ですね)?", "(たの|楽)しそう(だね|ですね)?", "(おい|美味)しそう(だね|ですね)?", "(オッケー|おっけー|ok|okay|りょうかい|了解)(です)?",
        ]
        return "^(?:" + units.joined(separator: "|") + ")+$"
    }()

    /// Returns true if `text` is a short conversational backchannel (e.g. "うん", "なるほど", "へえ", "yeah")
    /// that should NOT abort the AI's ongoing utterance.
    static func isShortBackchannel(_ rawText: String) -> Bool {
        let cleaned = rawText
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[。、.,!！?？…・\\s]+", with: "", options: .regularExpression)
        guard !cleaned.isEmpty, cleaned.count <= 20 else { return false }
        if cleaned.range(of: jaReactionPattern, options: .regularExpression) != nil { return true }
        let enBackchannels: Set<String> = [
            "uhhuh", "mmhmm", "mhm", "yeah", "yep", "yes", "ok", "okay", "right",
            "sure", "nice", "cool", "wow", "oh", "ah", "isee", "gotit"
        ]
        return enBackchannels.contains(cleaned)
    }

    /// Combined Phase-2 decision: checks short backchannel passthrough first, then guarded AI voiceprint echo rejection.
    func evaluateSoftPauseCandidate(
        transcript: String,
        pcm16kInt16: Data,
        speechContinuedAfterPause: Bool,
        peakRMSDB: Float,
        userRefDB: Float,
        voiceprintThreshold: Float
    ) -> (shouldResumeAI: Bool, similarity: Float, reason: String) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        // Playback has been silent since the pause, so a real speaker would still have been audible.
        // (Clip length cannot decide this: pre-roll plus trailing silence alone exceed 500 ms.)
        if trimmed.isEmpty && !speechContinuedAfterPause {
            recordDecision("empty_noise", sim: 0)
            return (true, 0, "empty_noise")
        }
        if Self.isShortBackchannel(trimmed) {
            recordDecision("backchannel:\(trimmed)", sim: 0)
            return (true, 0, "backchannel:\(trimmed)")
        }

        // Guarded AI voiceprint check: only reject as self-echo if the clip is short (<1.6s),
        // not louder than the user's normal voice + 2 dB, AND spectrally very close to the AI's voice.
        let durationSec = Double(pcm16kInt16.count / 2) / 16_000.0
        if let sim = similarityToAI(pcm16kInt16: pcm16kInt16) {
            if durationSec <= 1.6 && peakRMSDB <= (userRefDB + 2.0) && sim >= voiceprintThreshold {
                recordDecision(String(format: "ai_voiceprint_echo(sim=%.2f)", sim), sim: sim)
                return (true, sim, String(format: "ai_voiceprint_echo(sim=%.2f)", sim))
            }
            recordDecision(String(format: "human_barge_in(sim=%.2f)", sim), sim: sim)
            return (false, sim, String(format: "human_barge_in(sim=%.2f)", sim))
        }

        recordDecision("human_barge_in", sim: 0)
        return (false, 0, "human_barge_in")
    }

    private func recordDecision(_ reason: String, sim: Float) {
        lock.lock()
        lastDecisionSummary = reason
        if sim > 0 { lastSimilarity = sim }
        lock.unlock()
    }

    // MARK: - 24-Band Log-Mel Spectral Envelope (48-dim: mean + std)

    private func extractSpectralEnvelope48(samples16k: [Float]) -> [Float]? {
        let count = samples16k.count
        guard count >= fftSize else { return nil }
        let log2n = vDSP_Length(log2(Double(fftSize)))
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        let halfN = fftSize / 2
        let bandEdges = Self.melBandBinEdges(numBands: numBands, fftSize: fftSize, sampleRate: 16_000.0)
        var bandSums = [Float](repeating: 0, count: numBands)
        var bandSqSums = [Float](repeating: 0, count: numBands)
        var voicedFrames = 0

        var frame = [Float](repeating: 0, count: fftSize)
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var mags = [Float](repeating: 0, count: halfN)

        var pos = 0
        while pos + fftSize <= count {
            // Skip silent frames
            var sumSq: Float = 0
            for i in 0..<fftSize {
                let s = samples16k[pos + i]
                sumSq += s * s
                frame[i] = s * window[i]
            }
            let rms = sqrtf(sumSq / Float(fftSize))
            pos += hopSize
            if rms < 0.002 { continue }

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    frame.withUnsafeBufferPointer { fBuf in
                        fBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                            vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))
                }
            }

            // Compute 24 log-mel band energies and normalize per frame (level-invariant timbre!)
            var frameBands = [Float](repeating: 0, count: numBands)
            var frameMean: Float = 0
            for b in 0..<numBands {
                let lo = bandEdges[b]
                let hi = max(lo + 1, bandEdges[b + 1])
                var energy: Float = 0
                for k in lo..<min(hi, halfN) {
                    energy += mags[k]
                }
                let logE = log10f(energy / Float(max(1, hi - lo)) + 1e-7)
                frameBands[b] = logE
                frameMean += logE
            }
            frameMean /= Float(numBands)
            for b in 0..<numBands {
                let centered = frameBands[b] - frameMean
                bandSums[b] += centered
                bandSqSums[b] += centered * centered
            }
            voicedFrames += 1
        }

        guard voicedFrames >= 3 else { return nil }
        let invF = 1.0 / Float(voicedFrames)
        var out = [Float](repeating: 0, count: numBands * 2)
        for b in 0..<numBands {
            let mean = bandSums[b] * invF
            let variance = max(0, bandSqSums[b] * invF - mean * mean)
            out[b] = mean
            out[numBands + b] = sqrtf(variance)
        }
        return out
    }

    private static func melBandBinEdges(numBands: Int, fftSize: Int, sampleRate: Double) -> [Int] {
        func hzToMel(_ hz: Double) -> Double { 2595.0 * log10(1.0 + hz / 700.0) }
        func melToHz(_ mel: Double) -> Double { 700.0 * (pow(10.0, mel / 2595.0) - 1.0) }
        let lowMel = hzToMel(120.0)
        let highMel = hzToMel(7200.0)
        var edges: [Int] = []
        for i in 0...numBands {
            let m = lowMel + (highMel - lowMel) * Double(i) / Double(numBands)
            let hz = melToHz(m)
            let bin = Int((hz / sampleRate * Double(fftSize)).rounded())
            edges.append(max(1, min(fftSize / 2 - 1, bin)))
        }
        return edges
    }

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        let denom = sqrtf(normA) * sqrtf(normB)
        guard denom > 1e-6 else { return 0 }
        return max(0, min(1, (dot / denom + 1.0) * 0.5))
    }

    private func int16PCMToFloat(_ data: Data) -> [Float] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<count {
                out[i] = Float(Int16(littleEndian: ptr[i])) / 32768.0
            }
        }
        return out
    }

    private func decodeWAVTo16kFloat(_ data: Data) -> [Float]? {
        guard data.count >= 44 else { return nil }
        var offset = 12
        var sampleRate: UInt32 = 24_000
        var numChannels: UInt16 = 1
        var bitsPerSample: UInt16 = 16
        var audioFormat: UInt16 = 1
        var pcmRange: Range<Int>?

        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(UInt32(data[offset + 4]) | (UInt32(data[offset + 5]) << 8) | (UInt32(data[offset + 6]) << 16) | (UInt32(data[offset + 7]) << 24))
            let bodyStart = offset + 8
            let bodyEnd = min(data.count, bodyStart + chunkSize)
            if chunkID == "fmt " && bodyEnd - bodyStart >= 16 {
                audioFormat = UInt16(data[bodyStart]) | (UInt16(data[bodyStart + 1]) << 8)
                numChannels = max(1, UInt16(data[bodyStart + 2]) | (UInt16(data[bodyStart + 3]) << 8))
                sampleRate = max(8_000, UInt32(data[bodyStart + 4]) | (UInt32(data[bodyStart + 5]) << 8) | (UInt32(data[bodyStart + 6]) << 16) | (UInt32(data[bodyStart + 7]) << 24))
                bitsPerSample = UInt16(data[bodyStart + 14]) | (UInt16(data[bodyStart + 15]) << 8)
            } else if chunkID == "data" {
                pcmRange = bodyStart..<bodyEnd
                break
            }
            offset = bodyStart + chunkSize + (chunkSize % 2)
        }

        guard let range = pcmRange, range.count > 0 else { return nil }
        let chCount = Int(numChannels)
        let bytesPerSample = max(1, Int(bitsPerSample) / 8)
        let frameCount = range.count / (chCount * bytesPerSample)
        guard frameCount > 0 else { return nil }

        var mono = [Float](repeating: 0, count: frameCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.advanced(by: range.lowerBound) else { return }
            if audioFormat == 1 && bitsPerSample == 16 {
                let ptr = base.assumingMemoryBound(to: Int16.self)
                for f in 0..<frameCount {
                    mono[f] = Float(Int16(littleEndian: ptr[f * chCount])) / 32768.0
                }
            } else if audioFormat == 3 && bitsPerSample == 32 {
                let ptr = base.assumingMemoryBound(to: UInt32.self)
                for f in 0..<frameCount {
                    mono[f] = Float(bitPattern: UInt32(littleEndian: ptr[f * chCount]))
                }
            }
        }
        if sampleRate == 16_000 { return mono }
        let ratio = Double(sampleRate) / 16_000.0
        let outCount = max(1, Int(Double(mono.count) / ratio))
        var out = [Float](repeating: 0, count: outCount)
        let lastIdx = mono.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = min(lastIdx, Int(pos))
            out[i] = mono[idx]
        }
        return out
    }
}
