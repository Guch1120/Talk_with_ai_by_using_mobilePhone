import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Decides "is somebody other than the speaker talking?" while the AI is speaking.
///
/// Instead of comparing the microphone RMS with hand-tuned dB thresholds, it learns how much of the
/// playback signal leaks past the hardware AEC in each frequency band, predicts the residual echo
/// from what is being played right now, and measures only the energy that prediction cannot explain.
/// Loud playback therefore raises the threshold only by the amount this room actually leaks.
///
/// Not thread-safe: the owner serializes access. Pure Swift apart from the FFT so it can be tested on Linux.
struct NearEndSpeechDetector {
    static let sampleRate = 16_000
    static let fftSize = 512
    static let hop = 256
    static let hopMs = Double(hop) / Double(sampleRate) * 1000.0
    static let bandCount = 20

    /// Leaky-integrated evidence (ms) that the mic holds sound the echo model cannot explain.
    private(set) var evidenceMs: Double = 0
    /// Instantaneous near-end score, 0...1.
    private(set) var score: Float = 0
    /// Time since the current run of evidence started; used to size the ASR pre-roll.
    private(set) var onsetAgeMs: Double = 0
    /// Total playback time the leak model has learned from.
    private(set) var learnedMs: Double = 0
    private(set) var falseAlarmCount = 0

    /// The first moments of playback have no usable leak estimate yet.
    var isConverged: Bool { learnedMs >= 600 }
    var meanLeakDB: Float { leakDB.reduce(0, +) / Float(Self.bandCount) }

    private static let quantile: Float = 0.95
    private static let floorPower: Float = 1e-10
    private static let evidenceCapMs: Double = 400
    private static let refHoldHops = 8          // 128 ms: render-to-capture delay
    private static let refDecayPerHop: Float = 0.69 // -1.6 dB per hop: room tail

    private var leakDB = [Float](repeating: -25, count: bandCount)
    private var noise = [Float](repeating: 1e-7, count: bandCount)
    private var refEnvelope = [Float](repeating: 0, count: bandCount)
    private var refPeak = [Float](repeating: 0, count: bandCount)
    private var refHistory: [[Float]] = []
    private var recentRatios: [[Float]] = []
    private var triggerRatios = [Float](repeating: -120, count: bandCount)
    private var noiseInitialized = false
    private var saturatedMs: Double = 0

    private var micBuffer: [Float] = []
    private var refBuffer: [Float] = []
    private var micTail = [Float](repeating: 0, count: fftSize - hop)
    private var refTail = [Float](repeating: 0, count: fftSize - hop)
    private var overlap = [Float](repeating: 0, count: fftSize - hop)

    private let window: [Float]
    private let binBand: [Int]
    private let bandWidth: [Float]
    private let fft = ComplexFFT512()

    init() {
        window = (0..<Self.fftSize).map { sinf(.pi * (Float($0) + 0.5) / Float(Self.fftSize)) }
        func mel(_ hz: Float) -> Float { 2595 * log10f(1 + hz / 700) }
        let low = mel(200), high = mel(6500)
        var map = [Int](repeating: -1, count: Self.fftSize / 2 + 1)
        var width = [Float](repeating: 0, count: Self.bandCount)
        for bin in map.indices {
            let m = mel(Float(bin) * Float(Self.sampleRate) / Float(Self.fftSize))
            guard m >= low, m < high else { continue }
            let band = min(Self.bandCount - 1, Int((m - low) / (high - low) * Float(Self.bandCount)))
            map[bin] = band
            width[band] += 1
        }
        binBand = map
        bandWidth = width.map { max(1, $0) }
    }

    /// Clears per-turn evidence. The learned leak and noise floor survive, because the room does.
    mutating func resetEvidence() {
        evidenceMs = 0
        score = 0
        onsetAgeMs = 0
        saturatedMs = 0
        recentRatios.removeAll(keepingCapacity: true)
    }

    /// Call when a barge-in fires: remembers what the echo path looked like, then starts afresh.
    mutating func markTriggered() {
        for b in 0..<Self.bandCount {
            triggerRatios[b] = recentRatios.reduce(-120) { max($0, $1[b]) }
        }
        resetEvidence()
    }

    /// Pausing the AI showed that nobody was talking, so whatever triggered was echo:
    /// raise the leak model towards it instead of asking a human to retune a threshold.
    /// The step is capped so one mislabelled cough cannot deafen the detector.
    mutating func learnFromFalseAlarm() {
        falseAlarmCount += 1
        for b in 0..<Self.bandCount where triggerRatios[b] > leakDB[b] {
            leakDB[b] = min(20, min(triggerRatios[b], leakDB[b] + 6))
        }
        resetEvidence()
    }

    /// Feeds microphone audio and whatever was rendered to the speaker since the previous call.
    /// Returns echo-suppressed microphone audio (same rate, one hop of latency) for the neural VAD.
    mutating func process(mic: [Float], ref: [Float], learn: Bool = true) -> [Float] {
        refBuffer.append(contentsOf: ref)
        micBuffer.append(contentsOf: mic)
        var output: [Float] = []
        var refPos = 0
        while refBuffer.count - refPos >= Self.hop {
            consumeRef(refBuffer[refPos..<(refPos + Self.hop)])
            refPos += Self.hop
        }
        if refPos > 0 { refBuffer.removeFirst(refPos) }
        var micPos = 0
        while micBuffer.count - micPos >= Self.hop {
            consumeMic(micBuffer[micPos..<(micPos + Self.hop)], learn: learn, output: &output)
            micPos += Self.hop
        }
        if micPos > 0 { micBuffer.removeFirst(micPos) }
        return output
    }

    private mutating func consumeRef(_ samples: ArraySlice<Float>) {
        let frame = refTail + samples
        refTail = Array(frame.suffix(Self.fftSize - Self.hop))
        var re = [Float](repeating: 0, count: Self.fftSize)
        var im = re
        for i in 0..<Self.fftSize { re[i] = frame[i] * window[i] }
        fft.forward(&re, &im)
        refHistory.append(bandPowers(re, im))
        if refHistory.count > Self.refHoldHops { refHistory.removeFirst() }
        for b in 0..<Self.bandCount {
            var peak: Float = 0
            for past in refHistory { peak = max(peak, past[b]) }
            refEnvelope[b] = max(peak, refEnvelope[b] * Self.refDecayPerHop)
            refPeak[b] = max(peak, refPeak[b] * 0.995)
        }
    }

    private mutating func consumeMic(_ samples: ArraySlice<Float>, learn: Bool, output: inout [Float]) {
        let frame = micTail + samples
        micTail = Array(frame.suffix(Self.fftSize - Self.hop))
        var re = [Float](repeating: 0, count: Self.fftSize)
        var im = re
        for i in 0..<Self.fftSize { re[i] = frame[i] * window[i] }
        fft.forward(&re, &im)
        let mic = bandPowers(re, im)

        if !noiseInitialized {
            noise = mic.map { max(Self.floorPower, $0) }
            noiseInitialized = true
        }

        var predicted = [Float](repeating: 0, count: Self.bandCount)
        var ratios = [Float](repeating: -120, count: Self.bandCount)
        var refActiveBands = 0
        var total: Float = 0
        for b in 0..<Self.bandCount {
            predicted[b] = refEnvelope[b] * powf(10, leakDB[b] / 10)
            let excessDB = 10 * log10f(max(Self.floorPower, mic[b]) / (predicted[b] + 2 * noise[b] + Self.floorPower))
            total += max(0, min(12, excessDB - 3)) / 12
            if refEnvelope[b] > 1e-7 { refActiveBands += 1 }
            // Only clearly audible playback says anything about leakage; in the gaps between words the
            // ratio measures room noise against a decaying tail.
            if refEnvelope[b] > max(1e-7, refPeak[b] * 0.03) {
                ratios[b] = 10 * log10f(max(Self.floorPower, mic[b]) / refEnvelope[b])
            }
        }
        let refActive = refActiveBands >= Self.bandCount / 3
        score = total / Float(Self.bandCount)

        // Integrate rather than demand an unbroken run, so the dips between syllables do not reset it.
        let drift = max(-0.5, min(1, (score - 0.10) / 0.15))
        evidenceMs = max(0, min(Self.evidenceCapMs, evidenceMs + Self.hopMs * Double(drift)))
        onsetAgeMs = evidenceMs > 0 ? onsetAgeMs + Self.hopMs : 0
        saturatedMs = evidenceMs >= Self.evidenceCapMs * 0.75 ? saturatedMs + Self.hopMs : 0

        recentRatios.append(ratios)
        if recentRatios.count > 24 { recentRatios.removeFirst() }

        if learn && refActive {
            // Someone may be talking: hold the model still, unless the "evidence" has gone on so long
            // without ever being confirmed as speech that the echo path itself must have changed.
            let suspected = evidenceMs > 48 && saturatedMs < 1500
            if !suspected {
                // Stay quick for the first seconds: the echo canceller is still converging, so the leak keeps falling.
                let step: Float = learnedMs < 1500 ? 2.0 : (learnedMs < 10_000 ? 0.5 : 0.25)
                for b in 0..<Self.bandCount where ratios[b] > -119 {
                    // At the noise floor the ratio is only an upper bound on the leak: it may lower the estimate, never raise it.
                    if ratios[b] > leakDB[b] && mic[b] < 4 * noise[b] { continue }
                    leakDB[b] += ratios[b] > leakDB[b] ? step * Self.quantile : -step * (1 - Self.quantile)
                    leakDB[b] = max(-70, min(20, leakDB[b]))
                }
                learnedMs += Self.hopMs
            }
        } else if learn && !refActive {
            for b in 0..<Self.bandCount {
                // Fast down, slow up (~1.5 dB/s): follows the room without absorbing speech.
                noise[b] = mic[b] < noise[b]
                    ? max(Self.floorPower, noise[b] * 0.8 + mic[b] * 0.2)
                    : min(mic[b], noise[b] * 1.0055)
            }
        }

        var gains = [Float](repeating: 1, count: Self.bandCount)
        for b in 0..<Self.bandCount {
            gains[b] = max(0.05, 1 - 1.5 * predicted[b] / max(Self.floorPower, mic[b]))
        }
        let half = Self.fftSize / 2
        for bin in 0...half {
            let band = binBand[bin]
            let gain: Float = band >= 0 ? gains[band] : (refActive ? 0.05 : 1)
            re[bin] *= gain
            im[bin] *= gain
            if bin > 0 && bin < half {
                re[Self.fftSize - bin] *= gain
                im[Self.fftSize - bin] *= gain
            }
        }
        fft.inverse(&re, &im)
        for i in 0..<Self.fftSize { re[i] *= window[i] }
        for i in 0..<Self.hop { output.append(re[i] + overlap[i]) }
        overlap = Array(re.suffix(Self.fftSize - Self.hop))
    }

    /// Mean per-bin power in each band, scaled so a full-scale signal is near 1.
    private func bandPowers(_ re: [Float], _ im: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: Self.bandCount)
        for bin in 0...(Self.fftSize / 2) {
            let band = binBand[bin]
            if band >= 0 { out[band] += re[bin] * re[bin] + im[bin] * im[bin] }
        }
        let scale = 1 / Float(Self.fftSize)
        for b in 0..<Self.bandCount { out[b] = out[b] / bandWidth[b] * scale }
        return out
    }
}

/// In-place 512-point complex FFT: vDSP on Apple platforms, radix-2 elsewhere (used by the Linux tests).
/// `inverse` includes the 1/N scale.
final class ComplexFFT512: @unchecked Sendable {
    private static let size = 512
    private static let log2n = 9

    #if canImport(Accelerate)
    private let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2))!
    deinit { vDSP_destroy_fftsetup(setup) }
    #endif

    func forward(_ re: inout [Float], _ im: inout [Float]) { transform(&re, &im, inverse: false) }

    func inverse(_ re: inout [Float], _ im: inout [Float]) {
        transform(&re, &im, inverse: true)
        let scale = 1 / Float(Self.size)
        for i in 0..<Self.size {
            re[i] *= scale
            im[i] *= scale
        }
    }

    private func transform(_ re: inout [Float], _ im: inout [Float], inverse: Bool) {
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                #if canImport(Accelerate)
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, vDSP_Length(Self.log2n),
                             FFTDirection(inverse ? FFT_INVERSE : FFT_FORWARD))
                #else
                Self.radix2(r, i, inverse: inverse)
                #endif
            }
        }
    }

    #if !canImport(Accelerate)
    private static func radix2(_ r: UnsafeMutableBufferPointer<Float>, _ i: UnsafeMutableBufferPointer<Float>, inverse: Bool) {
        var j = 0
        for k in 1..<size {
            var bit = size >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if k < j { r.swapAt(k, j); i.swapAt(k, j) }
        }
        var len = 2
        while len <= size {
            let angle = (inverse ? 2 : -2) * Double.pi / Double(len)
            for start in stride(from: 0, to: size, by: len) {
                for k in 0..<(len / 2) {
                    let wr = Float(cos(angle * Double(k))), wi = Float(sin(angle * Double(k)))
                    let a = start + k, b = a + len / 2
                    let tr = r[b] * wr - i[b] * wi, ti = r[b] * wi + i[b] * wr
                    r[b] = r[a] - tr; i[b] = i[a] - ti
                    r[a] += tr; i[a] += ti
                }
            }
            len <<= 1
        }
    }
    #endif
}
