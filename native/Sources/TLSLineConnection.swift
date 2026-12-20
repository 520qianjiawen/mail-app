import Foundation

enum SocketTransportError: LocalizedError {
    case invalidHost
    case closed
    case timeout
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost: return "服务器地址无效"
        case .closed: return "服务器已断开连接"
        case .timeout: return "连接或读取超时"
        case .network(let message): return message
        }
    }
}

/// Async TCP/TLS buffered socket wrapper built on Foundation's URLSessionStreamTask.
/// Supports both implicit SSL/TLS (465/993) and dynamic STARTTLS upgrade (587/143).
final class TLSLineConnection: @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionStreamTask
    private var buffer = Data()
    private var closed = false
    private let timeout: TimeInterval

    init(host: String, port: Int, implicitTLS: Bool, timeout: TimeInterval = 30) throws {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, (1...65535).contains(port) else {
            throw SocketTransportError.invalidHost
        }
        self.timeout = timeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout * 4, 120)
        self.session = URLSession(configuration: config)
        self.task = session.streamTask(withHostName: cleanHost, port: port)
        if implicitTLS {
            self.task.startSecureConnection()
        }
        self.task.resume()
    }

    deinit {
        close()
    }

    func startTLS() {
        task.startSecureConnection()
    }

    func close() {
        guard !closed else { return }
        closed = true
        task.closeRead()
        task.closeWrite()
        task.cancel()
        session.invalidateAndCancel()
    }

    func write(_ data: Data) async throws {
        guard !closed else { throw SocketTransportError.closed }
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.write(data, timeout: timeout) { error in
                if let error {
                    continuation.resume(throwing: SocketTransportError.network(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func writeLine(_ line: String) async throws {
        try await write(Data((line + "\r\n").utf8))
    }

    private func fillBuffer() async throws {
        guard !closed else { throw SocketTransportError.closed }
        let chunk: Data = try await withCheckedThrowingContinuation { continuation in
            task.readData(ofMinLength: 1, maxLength: 65536, timeout: timeout) { data, atEOF, error in
                if let error {
                    continuation.resume(throwing: SocketTransportError.network(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if atEOF {
                    continuation.resume(throwing: SocketTransportError.closed)
                } else {
                    continuation.resume(throwing: SocketTransportError.closed)
                }
            }
        }
        buffer.append(chunk)
    }

    /// Reads a single CRLF (or LF) terminated line without trailing line ending.
    func readLine(maxBytes: Int = 256 * 1024) async throws -> String {
        while true {
            if let lfIndex = buffer.firstIndex(of: 0x0A) {
                var lineData = buffer[buffer.startIndex..<lfIndex]
                if lineData.last == 0x0D {
                    lineData = lineData.dropLast()
                }
                let result = String(data: lineData, encoding: .utf8)
                    ?? String(data: lineData, encoding: .isoLatin1)
                    ?? ""
                buffer.removeSubrange(buffer.startIndex...lfIndex)
                return result
            }
            if buffer.count > maxBytes {
                throw SocketTransportError.network("服务器响应行过长")
            }
            try await fillBuffer()
        }
    }

    /// Reads an exact number of raw bytes (used for IMAP literals `{N}`).
    func readExact(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while buffer.count < count {
            try await fillBuffer()
        }
        let end = buffer.index(buffer.startIndex, offsetBy: count)
        let slice = Data(buffer[buffer.startIndex..<end])
        buffer.removeSubrange(buffer.startIndex..<end)
        return slice
    }
}
