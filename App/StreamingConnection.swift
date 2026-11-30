import Foundation
import Network

struct StreamingConnection {
    let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func readUtterance(maximumBytes: Int) async throws -> Data {
        var pcm = Data()
        while true {
            try Task.checkCancellation()
            let header = try await receive(4)
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            if count == 0, !pcm.isEmpty { return pcm }
            guard count > 0, count <= 4096, count.isMultiple(of: 2),
                  pcm.count + count <= maximumBytes else {
                throw ConversationError.message("音声フレームの長さが範囲外です")
            }
            pcm.append(try await receive(count))
        }
    }

    private func receive(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: ConversationError.message("PCとの接続が切れました"))
                }
            }
        }
    }

    func send(kind: UInt8, data: Data) async throws {
        guard data.count <= 4_000_000 else { throw ConversationError.message("音声フレームが大きすぎます") }
        var length = UInt32(data.count + 1).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(kind)
        frame.append(data)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}
