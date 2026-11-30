import Foundation

struct ModelDownloadProgress: Sendable, Equatable {
    let title: String
    let phase: String
    let received: Int64
    let total: Int64?
    let fractionOverride: Double?
    let bytesPerSecond: Double?

    init(
        title: String = "",
        phase: String = "ダウンロード中",
        received: Int64,
        total: Int64?,
        fractionOverride: Double? = nil,
        bytesPerSecond: Double?
    ) {
        self.title = title
        self.phase = phase
        self.received = max(0, received)
        self.total = total.flatMap { $0 > 0 ? $0 : nil }
        self.fractionOverride = fractionOverride
        self.bytesPerSecond = bytesPerSecond
    }

    var fraction: Double? {
        if let fractionOverride {
            return min(1, max(0, fractionOverride))
        }
        guard let total, total > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(total)))
    }

    var secondsRemaining: TimeInterval? {
        guard let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        if let total, total > 0, received < total {
            return Double(total - received) / bytesPerSecond
        }
        return nil
    }
}

private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let title: String
    private let expected: Int64
    private let report: @Sendable (ModelDownloadProgress) -> Void
    private let continuation: CheckedContinuation<URL, Error>

    // URLSession serializes delegate callbacks for this session.
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private var lastBytes: Int64 = 0
    private var rate: Double?
    private var download: Result<URL, Error>?

    init(title: String, expected: Int64, report: @escaping @Sendable (ModelDownloadProgress) -> Void,
         continuation: CheckedContinuation<URL, Error>) {
        self.title = title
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
        report(ModelDownloadProgress(
            title: title,
            phase: "Hugging Faceからダウンロード中",
            received: totalBytesWritten,
            total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expected,
            bytesPerSecond: rate
        ))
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

extension HubModelFile {
    func download(progress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws -> URL {
        guard let url else { throw URLError(.badURL) }
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = ModelDownloadDelegate(title: name, expected: size, report: progress, continuation: continuation)
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }
}

/// Tracks disk growth in a target directory so SDK-managed downloads (WhisperKit, FluidAudio)
/// can present the same speed, received bytes, and ETA indicators as direct GGUF downloads.
final class DirectoryDownloadMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let title: String
    private var phase: String
    private let expectedTotal: Int64?
    private let baselineBytes: Int64
    private var lastSampleTime: TimeInterval
    private var lastReceivedBytes: Int64 = 0
    private var smoothedRate: Double?
    private var externalFraction: Double?
    private var task: Task<Void, Never>?

    init(directory: URL, title: String, phase: String, expectedTotal: Int64? = nil) {
        self.directory = directory
        self.title = title
        self.phase = phase
        self.expectedTotal = expectedTotal.flatMap { $0 > 0 ? $0 : nil }
        self.baselineBytes = Self.directorySize(at: directory)
        self.lastSampleTime = ProcessInfo.processInfo.systemUptime
    }

    func updateExternalFraction(_ fraction: Double?) {
        lock.lock()
        externalFraction = fraction
        lock.unlock()
    }

    func updatePhase(_ newPhase: String) {
        lock.lock()
        phase = newPhase
        lock.unlock()
    }

    func start(onUpdate: @escaping @Sendable (ModelDownloadProgress) -> Void) {
        stop()
        task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { break }
                let progress = self.sample()
                onUpdate(progress)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func sample() -> ModelDownloadProgress {
        let currentSize = Self.directorySize(at: directory)
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        defer { lock.unlock() }

        let receivedFromDisk = max(0, currentSize - baselineBytes)
        let received: Int64
        if receivedFromDisk > 0 {
            received = receivedFromDisk
        } else if let externalFraction, let expectedTotal {
            received = Int64(Double(expectedTotal) * min(1, max(0, externalFraction)))
        } else {
            received = 0
        }

        let elapsed = now - lastSampleTime
        if elapsed >= 0.4 {
            let delta = max(0, received - lastReceivedBytes)
            if delta > 0 {
                let currentRate = Double(delta) / elapsed
                smoothedRate = smoothedRate.map { $0 * 0.7 + currentRate * 0.3 } ?? currentRate
            } else if smoothedRate != nil, elapsed > 3.0 {
                smoothedRate = smoothedRate.map { $0 * 0.5 }
            }
            lastSampleTime = now
            lastReceivedBytes = received
        }

        let effectiveTotal: Int64?
        if let expectedTotal {
            effectiveTotal = max(expectedTotal, received)
        } else if let externalFraction, externalFraction > 0.02, received > 0 {
            effectiveTotal = Int64(Double(received) / externalFraction)
        } else {
            effectiveTotal = nil
        }

        return ModelDownloadProgress(
            title: title,
            phase: phase,
            received: received,
            total: effectiveTotal,
            fractionOverride: externalFraction,
            bytesPerSecond: smoothedRate
        )
    }

    static func directorySize(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }
}
