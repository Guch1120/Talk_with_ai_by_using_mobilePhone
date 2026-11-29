import Foundation

struct ModelDownloadProgress: Sendable {
    let received: Int64
    let total: Int64
    let bytesPerSecond: Double?

    var fraction: Double { min(1, Double(received) / Double(total)) }

    var secondsRemaining: TimeInterval? {
        guard let bytesPerSecond, bytesPerSecond > 0, received < total else { return nil }
        return Double(total - received) / bytesPerSecond
    }
}

private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expected: Int64
    private let report: @Sendable (ModelDownloadProgress) -> Void
    private let continuation: CheckedContinuation<URL, Error>

    // URLSession serializes delegate callbacks for this session.
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private var lastBytes: Int64 = 0
    private var rate: Double?
    private var download: Result<URL, Error>?

    init(expected: Int64, report: @escaping @Sendable (ModelDownloadProgress) -> Void,
         continuation: CheckedContinuation<URL, Error>) {
        self.expected = expected
        self.report = report
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastSample
        guard elapsed >= 0.5 else { return }
        let currentRate = Double(totalBytesWritten - lastBytes) / elapsed
        rate = rate.map { $0 * 0.7 + currentRate * 0.3 } ?? currentRate
        lastSample = now
        lastBytes = totalBytesWritten
        report(ModelDownloadProgress(received: totalBytesWritten,
                                     total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expected,
                                     bytesPerSecond: rate))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ConversationError.message("Hugging Faceからモデルを取得できません")
            }
            let count = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard count.map(Int64.init) == expected else {
                throw ConversationError.message("ダウンロードしたモデルの容量が一致しません")
            }
            let saved = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: saved)
            download = .success(saved)
        } catch {
            download = .failure(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        if let download {
            continuation.resume(with: download)
        } else {
            continuation.resume(throwing: error ?? URLError(.unknown))
        }
    }
}

enum StarterModel {
    static let name = "Qwen2.5 0.5B Instruct · Q4_K_M"
    static let size: Int64 = 491_400_032

    static func download(progress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws -> URL {
        let address = "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/"
            + "9217f5db79a29953eb74d5343926648285ec7e67/qwen2.5-0.5b-instruct-q4_k_m.gguf"
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = ModelDownloadDelegate(expected: size, report: progress, continuation: continuation)
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }
}
