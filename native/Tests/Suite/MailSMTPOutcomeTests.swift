import Foundation

@MainActor func runMailSMTPOutcomeTests(_ require: (Bool, String) -> Void) async {
    enum Fault: Equatable {
        case none, recipient, data, body, persist, terminator, timeout, temporary, rejected, unexpected
    }
    struct Scenario {
        var events: [String] = []
        var bytes: [Data] = []
        var failure: SMTPSendFailure?
    }
    func run(_ fault: Fault, from: String = "sender@example.test") async -> Scenario {
        var s = Scenario()
        do {
            try await SMTPClient.submitTransaction(
                from: from,
                recipients: ["first@example.test", "second@example.test"],
                rawMessage: Data("abc\r\n.\r.foo\nend\r\n".utf8),
                issue: { line, _ in
                    s.events.append(line)
                    if fault == .recipient, line.contains("second") { throw SMTPClientError.commandFailed(550, "recipient rejected") }
                    if fault == .data, line == "DATA" { throw SMTPClientError.commandFailed(554, "upload rejected") }
                },
                write: { data in
                    let end = data == Data(".\r\n".utf8)
                    s.events.append(end ? "end" : "body")
                    s.bytes.append(data)
                    if fault == .body && !end || fault == .terminator && end { throw SocketTransportError.closed }
                },
                finalReply: {
                    s.events.append("reply")
                    switch fault {
                    case .timeout: throw SocketTransportError.timeout
                    case .temporary: throw SMTPClientError.commandFailed(451, "temporary")
                    case .rejected: throw SMTPClientError.commandFailed(554, "rejected")
                    case .unexpected: throw SMTPClientError.commandFailed(251, "unexpected")
                    default: break
                    }
                },
                beforeCommit: {
                    s.events.append("persist")
                    if fault == .persist { throw MailFailure.response }
                }
            )
        } catch { s.failure = error as? SMTPSendFailure }
        return s
    }

    let auth = SMTPSendFailure(stage: .session, error: SMTPClientError.authFailed(535, "private provider text"))
    require(!auth.acceptanceUncertain && auth.code == 535 && auth.label.contains("认证失败") && !auth.label.contains("private"), "SMTP auth is clearly unsent and uses a safe label")
    let ok = await run(.none)
    require(ok.failure == nil && Array(ok.events.suffix(4)) == ["body", "persist", "end", "reply"], "SMTP persists the outbox fence before the terminator")
    require(ok.bytes.first == Data("abc\r\n..\r\n..foo\r\nend\r\n".utf8), "SMTP dot-stuffs data separately without premature submission or extra line")
    let recipient = await run(.recipient)
    require(recipient.failure?.stage == .recipient && recipient.failure?.code == 550 && recipient.failure?.acceptanceUncertain == false, "SMTP rejected second recipient is clearly unsent")
    require(!recipient.events.contains("DATA") && recipient.bytes.isEmpty, "SMTP sends to no recipients after a recipient rejection")
    let data = await run(.data)
    require(data.failure?.stage == .data && data.failure?.acceptanceUncertain == false && data.bytes.isEmpty, "SMTP refused DATA cannot submit the message")
    let body = await run(.body)
    require(body.failure?.stage == .body && body.failure?.acceptanceUncertain == false && !body.events.contains("end"), "SMTP disconnect before end of DATA is clearly unsent")
    let persist = await run(.persist)
    require(persist.failure?.stage == .prepareCommit && persist.failure?.acceptanceUncertain == false && !persist.events.contains("end"), "SMTP never emits the terminator if the outbox fence cannot persist")
    let terminator = await run(.terminator)
    require(terminator.failure?.acceptanceUncertain == true && !terminator.events.contains("reply"), "SMTP transport error while writing terminator is uncertain")
    let timeout = await run(.timeout)
    require(timeout.failure?.acceptanceUncertain == true, "SMTP timeout awaiting acknowledgement is uncertain")
    let temporary = await run(.temporary)
    require(temporary.failure?.acceptanceUncertain == false && temporary.failure?.code == 451, "SMTP explicit final temporary rejection is clearly unsent")
    let rejected = await run(.rejected)
    require(rejected.failure?.acceptanceUncertain == false && rejected.failure?.code == 554, "SMTP explicit final permanent rejection is clearly unsent")
    let unexpected = await run(.unexpected)
    require(unexpected.failure?.acceptanceUncertain == true, "SMTP unexpected final reply is not proof of no delivery")
    let sender = "sender@example.test"
    let display = "Chen, Lee (office@example.test); Sales"
    let header = MIMECodec.formatAddressHeader(address: sender, displayName: display)
    require(header == "\"\(display)\" <\(sender)>", "MIME handles punctuation and email-like literals in display names")
    let bare = await run(.none, from: sender)
    require(bare.events.first == "MAIL FROM:<\(sender)>", "SMTP uses the selected bare sender independently of the MIME display name")
    let formatted = await run(.none, from: header)
    require(formatted.events.isEmpty && formatted.failure?.stage == .sender, "SMTP never substitutes an address from a formatted display name")
    await runMailOutboundIntegrityTests(require)
}
