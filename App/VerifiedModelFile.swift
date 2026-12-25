import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// One model file at a fixed Hugging Face revision, kept in Application Support.
struct VerifiedModelFile: Sendable {
    let title: String
    let repository: String
    let revision: String
    let fileName: String
    let byteCount: Int64
    let sha256: String
    let folder: String

    var url: URL {
        URL.applicationSupportDirectory.appending(path: folder, directoryHint: .isDirectory).appending(path: fileName)
    }

    /// The file only gets its final name after its hash was checked, so its size is enough here.
    var isInstalled: Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        return size?.int64Value == byteCount
    }

    /// Downloads and verifies the file. Wi-Fi only: these are hundreds of megabytes.
    func download() async throws {
        guard let remote = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(fileName)") else {
            throw ConversationError.message("\(title) のURLが不正です")
        }
        var request = URLRequest(url: remote, timeoutInterval: 120)
        request.setValue("TalkWithAI/1.0", forHTTPHeaderField: "User-Agent")
        request.allowsCellularAccess = false
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw ConversationError.message("\(title) のダウンロードに失敗しました (HTTP \(status))")
        }
        #if canImport(CryptoKit)
        guard try Self.hash(of: temporary) == sha256 else {
            throw ConversationError.message("\(title) のファイルが壊れています。次回の会話開始時に再取得します")
        }
        #endif
        let fm = FileManager.default
        var directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        #if !os(Linux)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        #endif
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.moveItem(at: temporary, to: url)
    }

    #if canImport(CryptoKit)
    private static func hash(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
