import Foundation
// stdin: cmd byte (0=audio, 1=false alarm, 2=triggered) + mic[256] + ref[256] as float32
// stdout per audio cmd: suppressed[256], linear-AEC output[256], evidence, score, onset, leak, AEC reduction
setvbuf(stdout, nil, _IOFBF, 1 << 16)
let useAEC = !CommandLine.arguments.contains("--no-aec")
var detector = NearEndSpeechDetector()
var canceller = LinearEchoCanceller()
func readBytes(_ n: Int) -> [UInt8]? { var b = [UInt8](repeating: 0, count: n); return fread(&b, 1, n, stdin) == n ? b : nil }
while let command = readBytes(1) {
    if command[0] == 1 { detector.learnFromFalseAlarm(); continue }
    if command[0] == 2 { detector.markTriggered(); continue }
    guard let raw = readBytes(2048) else { break }
    let samples = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let mic = Array(samples[0..<256]), ref = Array(samples[256..<512])
    let clean = useAEC ? canceller.process(mic: mic, ref: ref).clean : mic
    var out = detector.process(mic: clean, ref: ref) + clean
    out += [Float(detector.evidenceMs), detector.score, Float(detector.onsetAgeMs), detector.meanLeakDB, canceller.reductionDB]
    out.withUnsafeBytes { _ = fwrite($0.baseAddress, 1, $0.count, stdout) }
    fflush(stdout)
}
