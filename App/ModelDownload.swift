import Foundation

struct ModelDownloadProgress: Sendable, Equatable {
    let title: String
    let phase: String
    let received: Int64
    let total: Int64?
    let fractionOverride: Double?
    let bytesPerSecond: Double?
    let isPaused: Bool

    init(
        title: String = "",
        phase: String = "ダウンロード中",
        received: Int64,
        total: Int64?,
        fractionOverride: Double? = nil,
        bytesPerSecond: Double?,
        isPaused: Bool = false
    ) {
        self.title = title
        self.phase = phase
        self.received = max(0, received)
        self.total = total.flatMap { $0 > 0 ? $0 : nil }
        self.fractionOverride = fractionOverride
        self.bytesPerSecond = bytesPerSecond
        self.isPaused = isPaused
    }

    var fraction: Double? {
        if let fractionOverride {
            return min(1, max(0, fractionOverride))
        }
        guard let total, total > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(total)))
    }

    var secondsRemaining: TimeInterval? {
        guard !isPaused, let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        if let total, total > 0, received < total {
            return Double(total - received) / bytesPerSecond
        }
        return nil
    }
}

/// Resumable downloader for Hugging Face GGUF / mmproj files supporting pause, resume, and cancel+cleanup.
final class ResumableFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let file: HubModelFile
    private let onProgress: @Sendable (ModelDownloadProgress) -> Void
    private let onComplete: @Sendable (Result<URL, Error>) -> Void

    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var resumeData: Data?
    private var isPaused = false
    private var isCancelled = false
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private var lastBytes: Int64 = 0
    private var lastReportedReceived: Int64 = 0
    private var rate: Double?
    private var finishedFile: Result<URL, Error>?

    init(
        file: HubModelFile,
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void,
        onComplete: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        self.file = file
        self.onProgress = onProgress
        self.onComplete = onComplete
        super.init()
    }

    func start() {
        guard let url = file.url else {
            onComplete(.failure(URLError(.badURL)))
            return
        }
        lock.lock()
        isPaused = false
        isCancelled = false
        lastSample = ProcessInfo.processInfo.systemUptime
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        self.session = session
        self.task = task
        lock.unlock()
        task.resume()
    }

    func pause() {
        lock.lock()
        guard !isPaused, !isCancelled, let currentTask = task else {
            lock.unlock()
            return
        }
        isPaused = true
        let received = lastReportedReceived
        lock.unlock()

        onProgress(ModelDownloadProgress(
            title: file.name,
            phase: "一時停止中（再開できます）",
            received: received,
            total: file.size,
            bytesPerSecond: nil,
            isPaused: true
        ))

        currentTask.cancel { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            self.resumeData = data
            self.task = nil
            self.lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        guard isPaused, !isCancelled else {
            lock.unlock()
            return
        }
        isPaused = false
        lastSample = ProcessInfo.processInfo.systemUptime
        rate = nil
        let savedResumeData = resumeData
        resumeData = nil
        let activeSession = session ?? URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        session = activeSession
        let newTask: URLSessionDownloadTask
        if let savedResumeData {
            newTask = activeSession.downloadTask(withResumeData: savedResumeData)
        } else if let url = file.url {
            newTask = activeSession.downloadTask(with: url)
        } else {
            lock.unlock()
            onComplete(.failure(URLError(.badURL)))
            return
        }
        task = newTask
        let received = lastReportedReceived
        lock.unlock()

        onProgress(ModelDownloadProgress(
            title: file.name,
            phase: "ダウンロードを再開中",
            received: received,
            total: file.size,
            bytesPerSecond: nil,
            isPaused: false
        ))
        newTask.resume()
    }

    func cancelAndDelete() {
        lock.lock()
        isCancelled = true
        isPaused = false
        resumeData = nil
        let currentTask = task
        let currentSession = session
        task = nil
        session = nil
        lock.unlock()

        currentTask?.cancel()
        currentSession?.invalidateAndCancel()
        onComplete(.failure(CancellationError()))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        lock.lock()
        guard !isPaused, !isCancelled else {
            lock.unlock()
            return
        }
        lastReportedReceived = totalBytesWritten
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastSample
        guard elapsed >= 0.5 else {
            lock.unlock()
            return
        }
        let delta = max(0, totalBytesWritten - lastBytes)
        let currentRate = Double(delta) / elapsed
        rate = rate.map { $0 * 0.7 + currentRate * 0.3 } ?? currentRate
        lastSample = now
        lastBytes = totalBytesWritten
        let currentRateCopy = rate
        lock.unlock()

        onProgress(ModelDownloadProgress(
            title: file.name,
            phase: "Hugging Faceからダウンロード中",
            received: totalBytesWritten,
            total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : file.size,
            bytesPerSecond: currentRateCopy,
            isPaused: false
        ))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ConversationError.message("Hugging Faceからモデルを取得できません")
            }
            let count = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard count.map(Int64.init) == file.size else {
                throw ConversationError.message("ダウンロードしたモデルの容量が一致しません")
            }
            let saved = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: saved)
            lock.lock()
            finishedFile = .success(saved)
            lock.unlock()
        } catch {
            lock.lock()
            finishedFile = .failure(error)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let paused = isPaused
        let cancelled = isCancelled
        let result = finishedFile
        if !paused {
            self.task = nil
            self.session = nil
        }
        lock.unlock()

        if paused || cancelled {
            // Pause cancels the current URLSessionTask intentionally; wait for resume() or cancelAndDelete().
            return
        }
        session.finishTasksAndInvalidate()
        if let result {
            onComplete(result)
        } else {
            onComplete(.failure(error ?? URLError(.unknown)))
        }
    }
}

extension HubModelFile {
    func download(progress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let downloader = ResumableFileDownloader(
                file: self,
                onProgress: progress,
                onComplete: { result in
                    continuation.resume(with: result)
                }
            )
            downloader.start()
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
