import Foundation

/// Adaptive linear echo canceller (partitioned-block frequency-domain NLMS, 16 kHz).
///
/// Subtracts the part of the microphone signal that is a filtered copy of the playback. Unlike spectral
/// suppression this leaves the user's voice undistorted, so its output is also safe for speech recognition.
/// It backs up the hardware AEC: when iOS already removed the echo there is nothing left to learn and it
/// stays near zero; when iOS silently runs without AEC it keeps the user audible over the AI.
///
/// Not thread-safe: the owner serializes access.
struct LinearEchoCanceller {
    static let block = 256
    private static let size = 512
    private static let bins = size / 2 + 1
    /// 160 ms: speaker-to-mic latency (~45 ms measured on iPhone 17 Pro) plus the early room response.
    private static let partitions = 10
    private static let maxBacklogBlocks = 6

    /// Smoothed echo reduction in dB while playback is audible.
    private(set) var reductionDB: Float = 0

    private var micBuffer: [Float] = []
    private var refBuffer: [Float] = []
    private var refTail = [Float](repeating: 0, count: block)
    private var xr = [Float](repeating: 0, count: partitions * bins)
    private var xi = [Float](repeating: 0, count: partitions * bins)
    private var wr = [Float](repeating: 0, count: partitions * bins)
    private var wi = [Float](repeating: 0, count: partitions * bins)
    private var refPower = [Float](repeating: 0, count: bins)
    private var echoPower = [Float](repeating: 0, count: bins)
    private var errorPower = [Float](repeating: 0, count: bins)
    private var head = 0
    private var constrainNext = 0
    private var activeBlocks = 0
    private let fft = ComplexFFT512()

    /// Returns cleaned microphone audio and the playback aligned with it, in multiples of `block` samples.
    mutating func process(mic: [Float], ref: [Float]) -> (clean: [Float], ref: [Float]) {
        micBuffer.append(contentsOf: mic)
        refBuffer.append(contentsOf: ref)
        // The render and capture callbacks jitter by a few ms. Wait for the playback side, but not forever.
        if micBuffer.count - refBuffer.count > Self.maxBacklogBlocks * Self.block {
            refBuffer.append(contentsOf: [Float](repeating: 0, count: micBuffer.count - refBuffer.count))
        } else if refBuffer.count - micBuffer.count > Self.maxBacklogBlocks * Self.block {
            refBuffer.removeFirst(refBuffer.count - micBuffer.count)
        }
        var clean: [Float] = []
        var aligned: [Float] = []
        while micBuffer.count >= Self.block && refBuffer.count >= Self.block {
            let micBlock = Array(micBuffer.prefix(Self.block))
            let refBlock = Array(refBuffer.prefix(Self.block))
            micBuffer.removeFirst(Self.block)
            refBuffer.removeFirst(Self.block)
            clean.append(contentsOf: cancel(mic: micBlock, ref: refBlock))
            aligned.append(contentsOf: refBlock)
        }
        return (clean, aligned)
    }

    private mutating func cancel(mic: [Float], ref: [Float]) -> [Float] {
        let n = Self.size, bins = Self.bins, parts = Self.partitions, block = Self.block
        var re = refTail + ref
        var im = [Float](repeating: 0, count: n)
        refTail = ref
        fft.forward(&re, &im)
        head = (head + parts - 1) % parts
        for k in 0..<bins {
            xr[head * bins + k] = re[k]
            xi[head * bins + k] = im[k]
            refPower[k] = 0.8 * refPower[k] + 0.2 * (re[k] * re[k] + im[k] * im[k])
        }

        var yr = [Float](repeating: 0, count: n)
        var yi = yr
        for p in 0..<parts {
            let x = ((head + p) % parts) * bins, w = p * bins
            for k in 0..<bins {
                yr[k] += xr[x + k] * wr[w + k] - xi[x + k] * wi[w + k]
                yi[k] += xr[x + k] * wi[w + k] + xi[x + k] * wr[w + k]
            }
        }
        var tr = yr, ti = yi
        for k in 1..<(bins - 1) {
            tr[n - k] = tr[k]
            ti[n - k] = -ti[k]
        }
        fft.inverse(&tr, &ti)

        var error = [Float](repeating: 0, count: block)
        var micEnergy: Float = 0, errorEnergy: Float = 0, refEnergy: Float = 0
        for i in 0..<block {
            error[i] = mic[i] - tr[block + i]
            micEnergy += mic[i] * mic[i]
            errorEnergy += error[i] * error[i]
            refEnergy += ref[i] * ref[i]
        }
        guard errorEnergy.isFinite else {
            self = LinearEchoCanceller()
            return mic
        }

        var er = [Float](repeating: 0, count: block) + error
        var ei = [Float](repeating: 0, count: n)
        fft.forward(&er, &ei)

        let meanRefPower = refPower.reduce(0, +) / Float(bins)
        if meanRefPower > 1e-4 {
            activeBlocks += 1
            let floor = meanRefPower * 0.01 + 1e-6
            for k in 0..<bins {
                echoPower[k] = 0.8 * echoPower[k] + 0.2 * (yr[k] * yr[k] + yi[k] * yi[k])
                errorPower[k] = 0.8 * errorPower[k] + 0.2 * (er[k] * er[k] + ei[k] * ei[k])
                // Slow down where the error is much larger than our echo estimate: that is the user's
                // voice or room noise, and chasing it would cancel the user.
                let confidence = min(1, echoPower[k] / (errorPower[k] + 1e-9))
                let rate: Float = activeBlocks < 60 ? 0.5 : 0.03 + 0.37 * confidence
                let step = rate / (Float(parts) * (refPower[k] + floor))
                er[k] *= step
                ei[k] *= step
            }
            for p in 0..<parts {
                let x = ((head + p) % parts) * bins, w = p * bins
                for k in 0..<bins {
                    wr[w + k] += xr[x + k] * er[k] + xi[x + k] * ei[k]
                    wi[w + k] += xr[x + k] * ei[k] - xi[x + k] * er[k]
                }
            }
            // Full constraint costs two FFTs per partition; rotating through two per block is enough.
            for _ in 0..<2 {
                constrain(partition: constrainNext)
                constrainNext = (constrainNext + 1) % parts
            }
            if refEnergy > 1e-3 {
                // Blocks the filter would make worse are passed through unchanged, so they count as 0 dB.
                let db = max(0, 10 * log10f((micEnergy + 1e-9) / (errorEnergy + 1e-9)))
                reductionDB = 0.98 * reductionDB + 0.02 * db
            }
        }
        // Never make things worse, e.g. right after the echo path changed.
        return errorEnergy <= micEnergy ? error : mic
    }

    /// Forces the partition's impulse response to stay within one block (removes circular wrap-around).
    private mutating func constrain(partition p: Int) {
        let n = Self.size, bins = Self.bins, w = p * bins
        var re = [Float](repeating: 0, count: n), im = re
        for k in 0..<bins {
            re[k] = wr[w + k]
            im[k] = wi[w + k]
        }
        for k in 1..<(bins - 1) {
            re[n - k] = re[k]
            im[n - k] = -im[k]
        }
        fft.inverse(&re, &im)
        for i in 0..<n {
            im[i] = 0
            if i >= Self.block { re[i] = 0 }
        }
        fft.forward(&re, &im)
        for k in 0..<bins {
            wr[w + k] = re[k]
            wi[w + k] = im[k]
        }
    }
}
