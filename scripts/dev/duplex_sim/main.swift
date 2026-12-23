import Foundation
// stdin: cmd byte (0=audio,1=false alarm,2=reset) + 2*256 float32; stdout: 256 float32 suppressed + evidence,score,onset,leak
setvbuf(stdout, nil, _IOFBF, 1 << 16)
var d = NearEndSpeechDetector()
func readN(_ n: Int) -> [UInt8]? { var b = [UInt8](repeating: 0, count: n); return fread(&b, 1, n, stdin) == n ? b : nil }
while let c = readN(1) {
    if c[0] == 1 { d.learnFromFalseAlarm(); continue }
    if c[0] == 2 { d.markTriggered(); continue }
    guard let raw = readN(2048) else { break }
    let f = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    var out = d.process(mic: Array(f[0..<256]), ref: Array(f[256..<512]))
    out += [Float(d.evidenceMs), d.score, Float(d.onsetAgeMs), d.meanLeakDB]
    out.withUnsafeBytes { _ = fwrite($0.baseAddress, 1, $0.count, stdout) }
    fflush(stdout)
}
