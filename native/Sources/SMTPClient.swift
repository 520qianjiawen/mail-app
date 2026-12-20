import Foundation

enum SMTPClientError: LocalizedError {
    case greeting(String)
    case startTLSUnsupported
    case authFailed(Int, String)
    case commandFailed(Int, String)

    var errorDescription: String? {
        switch self {
        case .greeting(let msg): return "SMTP 握手失败：\(msg)"
        case .startTLSUnsupported: return "服务器不支持 STARTTLS 加密"
        case .authFailed(let code, let msg): return "SMTP 登录认证失败 (\(code))：\(msg)"
        case .commandFailed(let code, let msg): return "SMTP 错误 (\(code))：\(msg)"
        }
    }
}

enum SMTPSendStage: String {
    case session = "建立 SMTP 会话"
    case sender = "确认 SMTP 发件人"
    case recipient = "确认 SMTP 收件人"
    case data = "请求 SMTP 上传"
    case body = "上传 SMTP 正文"
    case prepareCommit = "保存 SMTP 发送状态"
    case finalReply = "确认 SMTP 接收结果"
}

struct SMTPSendFailure: Error {
    let stage: SMTPSendStage
    let code: Int?
    let authenticationFailed: Bool
    let requiresSTARTTLS: Bool

    init(stage: SMTPSendStage, error: Error) {
        self.stage = stage
        if let smtp = error as? SMTPClientError {
            switch smtp {
            case .commandFailed(let value, _): code = value; authenticationFailed = false
            case .authFailed(let value, _): code = value; authenticationFailed = true
            default: code = nil; authenticationFailed = false
            }
            if case .startTLSUnsupported = smtp { requiresSTARTTLS = true } else { requiresSTARTTLS = false }
        } else {
            code = nil
            authenticationFailed = false
            requiresSTARTTLS = false
        }
    }

    var acceptanceUncertain: Bool {
        stage == .finalReply && !(code.map { (400...599).contains($0) } ?? false)
    }

    var label: String {
        if authenticationFailed {
            let suffix = code.map { "（SMTP \($0)）" } ?? ""
            if let code, (400...499).contains(code) { return "服务器暂时无法完成登录认证\(suffix)，请稍后重试" }
            return "登录认证失败\(suffix)，请检查账号、密码或应用专用密码"
        }
        if requiresSTARTTLS { return "服务器未提供所需的 STARTTLS 加密" }
        if let code, (400...599).contains(code) {
            switch stage {
            case .sender: return "服务器拒绝发件地址（SMTP \(code)）"
            case .recipient: return "服务器拒绝收件地址（SMTP \(code)）；这封邮件未发给任何收件人"
            default: return "服务器拒绝本次提交（SMTP \(code)）"
            }
        }
        if acceptanceUncertain { return "未收到服务器明确回执，请先核对已发送邮件" }
        if stage == .prepareCommit { return "发送状态未保存，邮件未提交" }
        return "连接中断或服务器响应异常，邮件未提交"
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
        var code: Int?
        while true {
            let line = try await conn.readLine()
            guard let parsed = Int(line.prefix(3)), line.count >= 3, (200...599).contains(parsed),
                  code == nil || code == parsed else { throw SMTPClientError.greeting(line) }
            code = parsed
            guard line.count > 3 else { return Reply(code: parsed, lines: lines) }
            let separator = line[line.index(line.startIndex, offsetBy: 3)]
            guard separator == " " || separator == "-" else { throw SMTPClientError.greeting(line) }
            lines.append(String(line.dropFirst(4)))
            if separator == " " { return Reply(code: parsed, lines: lines) }
        }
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
                } catch SMTPClientError.commandFailed(let code, let message) {
                    if !authLine.contains("LOGIN") || !(500...599).contains(code) {
                        throw SMTPClientError.authFailed(code, message)
                    }
                }
            }
            // AUTH LOGIN fallback
            do {
                _ = try await command(conn, "AUTH LOGIN", expected: [334])
                _ = try await command(conn, Data(user.utf8).base64EncodedString(), expected: [334])
                _ = try await command(conn, Data(password.utf8).base64EncodedString(), expected: [235])
                return conn
            } catch SMTPClientError.commandFailed(let code, let message) {
                throw SMTPClientError.authFailed(code, message)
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
        rawMessage: Data,
        beforeCommit: @MainActor () throws -> Void
    ) async throws {
        let conn: TLSLineConnection
        do { conn = try await connectAndAuthenticate(config: config, password: password) }
        catch { throw SMTPSendFailure(stage: .session, error: error) }
        var cleanupDeferred = false
        defer { if !cleanupDeferred { conn.close() } }

        try await submitTransaction(
            from: envelopeFrom,
            recipients: recipients,
            rawMessage: rawMessage,
            issue: { line, expected in _ = try await command(conn, line, expected: expected) },
            write: { data in try await conn.write(data) },
            finalReply: {
                let reply = try await readReply(conn)
                guard reply.code == 250 else { throw SMTPClientError.commandFailed(reply.code, reply.message) }
            },
            beforeCommit: beforeCommit
        )
        // The final DATA reply accepted the mail; do not block persistence of
        // that receipt on the server's reply to best-effort socket cleanup.
        cleanupDeferred = true
        Task {
            defer { conn.close() }
            _ = try? await command(conn, "QUIT", expected: [221, 250])
        }
    }

    static func submitTransaction(
        from: String,
        recipients: [String],
        rawMessage: Data,
        issue: (String, Set<Int>) async throws -> Void,
        write: (Data) async throws -> Void,
        finalReply: () async throws -> Void,
        beforeCommit: @MainActor () throws -> Void
    ) async throws {
        var stage: SMTPSendStage = .sender
        do {
            guard SenderIdentityPolicy.normalizedAddress(from) != nil else { throw MailFailure.rejected }
            try await issue("MAIL FROM:<\(from)>", [250])
            stage = .recipient
            guard !recipients.isEmpty, recipients.allSatisfy({ SenderIdentityPolicy.normalizedAddress($0) != nil }) else {
                throw MailFailure.rejected
            }
            for recipient in recipients {
                try await issue("RCPT TO:<\(recipient)>", [250, 251, 252])
            }
            stage = .data
            try await issue("DATA", [354])
            stage = .body
            try await write(stuffedBody(rawMessage))
            stage = .prepareCommit
            // Persist the uncertainty fence before the first byte of the DATA
            // terminator can reach the server. A crash after that point may
            // leave the app unable to know whether the server accepted.
            try await beforeCommit()
            stage = .finalReply
            try await write(Data([0x2E, 0x0D, 0x0A]))
            try await finalReply()
        } catch {
            throw SMTPSendFailure(stage: stage, error: error)
        }
    }

    private static func stuffedBody(_ rawMessage: Data) -> Data {
        // Work at byte level to preserve MIME bytes. Normalize line endings and
        // dot-stuff all lines, so no line can submit DATA before the fence.
        var stuffed = Data()
        stuffed.reserveCapacity(rawMessage.count + 256)
        var atLineStart = true
        var previousCR = false
        for byte in rawMessage {
            if byte == 0x0A && previousCR {
                previousCR = false
                continue
            }
            previousCR = byte == 0x0D
            if byte == 0x0D || byte == 0x0A {
                stuffed.append(contentsOf: [0x0D, 0x0A])
                atLineStart = true
            } else {
                if atLineStart && byte == 0x2E { stuffed.append(0x2E) }
                stuffed.append(byte)
                atLineStart = false
            }
        }
        if !atLineStart { stuffed.append(contentsOf: [0x0D, 0x0A]) }
        return stuffed
    }
}
