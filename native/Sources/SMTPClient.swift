import Foundation

enum SMTPClientError: LocalizedError {
    case greeting(String)
    case startTLSUnsupported
    case authFailed(String)
    case commandFailed(Int, String)

    var errorDescription: String? {
        switch self {
        case .greeting(let msg): return "SMTP 握手失败：\(msg)"
        case .startTLSUnsupported: return "服务器不支持 STARTTLS 加密"
        case .authFailed(let msg): return "SMTP 登录认证失败：\(msg)"
        case .commandFailed(let code, let msg): return "SMTP 错误 (\(code))：\(msg)"
        }
    }
}

/// Pure Swift async SMTP client supporting SSL/TLS (465), STARTTLS (587), AUTH PLAIN & AUTH LOGIN.
enum SMTPClient {
    private struct Reply {
        let code: Int
        let lines: [String]
        var message: String { lines.joined(separator: " ") }
    }

    private static func readReply(_ conn: TLSLineConnection) async throws -> Reply {
        var lines: [String] = []
        var code = 0
        while true {
            let line = try await conn.readLine()
            guard line.count >= 3, let parsed = Int(line.prefix(3)) else {
                throw SMTPClientError.greeting(line)
            }
            code = parsed
            let text = line.count > 4 ? String(line.dropFirst(4)) : ""
            lines.append(text)
            if line.count < 4 || line[line.index(line.startIndex, offsetBy: 3)] == " " {
                break
            }
        }
        return Reply(code: code, lines: lines)
    }

    private static func command(_ conn: TLSLineConnection, _ cmd: String, expected: Set<Int>) async throws -> Reply {
        try await conn.writeLine(cmd)
        let reply = try await readReply(conn)
        guard expected.contains(reply.code) else {
            throw SMTPClientError.commandFailed(reply.code, reply.message)
        }
        return reply
    }

    private static func connectAndAuthenticate(config: IMAPSMTPConfig, password: String) async throws -> TLSLineConnection {
        let conn = try TLSLineConnection(
            host: config.smtpHost,
            port: config.smtpPort,
            implicitTLS: config.smtpSecurity == .sslTls,
            timeout: 30
        )
        do {
            let greeting = try await readReply(conn)
            guard greeting.code == 220 else {
                throw SMTPClientError.greeting(greeting.message)
            }
            var ehlo = try await command(conn, "EHLO mail-lite.local", expected: [250])
            if config.smtpSecurity == .startTLS {
                let supportsStartTLS = ehlo.lines.contains { $0.uppercased().contains("STARTTLS") }
                guard supportsStartTLS else { throw SMTPClientError.startTLSUnsupported }
                _ = try await command(conn, "STARTTLS", expected: [220])
                conn.startTLS()
                ehlo = try await command(conn, "EHLO mail-lite.local", expected: [250])
            }

            let authLine = ehlo.lines.first { $0.uppercased().hasPrefix("AUTH") }?.uppercased() ?? ""
            let user = config.effectiveSMTPUsername
            if authLine.contains("PLAIN") || !authLine.contains("LOGIN") {
                var plainBytes = Data()
                plainBytes.append(0)
                plainBytes.append(contentsOf: user.utf8)
                plainBytes.append(0)
                plainBytes.append(contentsOf: password.utf8)
                let b64 = plainBytes.base64EncodedString()
                do {
                    _ = try await command(conn, "AUTH PLAIN \(b64)", expected: [235])
                    return conn
                } catch {
                    if !authLine.contains("LOGIN") {
                        throw SMTPClientError.authFailed(error.localizedDescription)
                    }
                }
            }
            // AUTH LOGIN fallback
            do {
                _ = try await command(conn, "AUTH LOGIN", expected: [334])
                _ = try await command(conn, Data(user.utf8).base64EncodedString(), expected: [334])
                _ = try await command(conn, Data(password.utf8).base64EncodedString(), expected: [235])
                return conn
            } catch {
                throw SMTPClientError.authFailed(error.localizedDescription)
            }
        } catch {
            conn.close()
            throw error
        }
    }

    static func testConnection(config: IMAPSMTPConfig, password: String) async throws {
        let conn = try await connectAndAuthenticate(config: config, password: password)
        defer { conn.close() }
        _ = try? await command(conn, "QUIT", expected: [221, 250])
    }

    static func send(
        config: IMAPSMTPConfig,
        password: String,
        envelopeFrom: String,
        recipients: [String],
        rawMessage: Data
    ) async throws {
        let conn = try await connectAndAuthenticate(config: config, password: password)
        defer { conn.close() }

        let cleanFrom = MailAddresses.extract(envelopeFrom).first ?? config.email
        _ = try await command(conn, "MAIL FROM:<\(cleanFrom)>", expected: [250])
        for rcpt in recipients {
            let clean = MailAddresses.extract(rcpt).first ?? rcpt
            guard !clean.isEmpty else { continue }
            _ = try await command(conn, "RCPT TO:<\(clean)>", expected: [250, 251])
        }
        _ = try await command(conn, "DATA", expected: [354])

        // RFC 5321 dot-stuffing: any line starting with '.' gets an extra '.'
        let text = String(data: rawMessage, encoding: .utf8) ?? String(data: rawMessage, encoding: .isoLatin1) ?? ""
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var stuffed = Data()
        stuffed.reserveCapacity(rawMessage.count + 256)
        for line in normalized.components(separatedBy: "\n") {
            if line.hasPrefix(".") {
                stuffed.append(0x2E)
            }
            stuffed.append(contentsOf: line.utf8)
            stuffed.append(contentsOf: [0x0D, 0x0A])
        }
        stuffed.append(contentsOf: [0x2E, 0x0D, 0x0A]) // ".\r\n"
        try await conn.write(stuffed)

        let dataReply = try await readReply(conn)
        guard dataReply.code == 250 else {
            throw SMTPClientError.commandFailed(dataReply.code, dataReply.message)
        }
        _ = try? await command(conn, "QUIT", expected: [221, 250])
    }
}
