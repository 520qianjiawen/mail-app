import Foundation

@MainActor func runMailOutboundIntegrityTests(_ require: (Bool, String) -> Void) async {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("mail-outbound-integrity-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    do {
        let origin = URL(string: "https://mail.zoho.com")!
        let source = MailMessage(accountID: "original", remoteID: "30", folderID: "31", id: "32",
                                 origin: origin, subject: "", sender: "", preview: "", date: Date(), attachment: false, unread: false)
        let original = MailboxSession(accountID: "original", remoteID: "30", email: "sender@example.test", origin: origin, folders: [], addresses: [])
        let different = MailboxSession(accountID: "different", remoteID: "31", email: "other@example.test", origin: origin, folders: [], addresses: [])
        let reused = MailboxSession(accountID: "original", remoteID: "31", email: "other@example.test", origin: origin, folders: [], addresses: [])
        var reply = OutboxItem(accountID: "original", from: "sender@example.test", to: "recipient@example.test")
        reply.replySource = source
        reply.replyToMessageID = source.id
        reply.inReplyTo = "<rfc-parent@example.test>"
        require(reply.providerReplyID(in: original) == source.id, "same-account reply has the exact provider message ID")
        require(reply.providerReplyID(in: reused) == nil, "changed provider mailbox identity prevents server reply ID reuse")
        reply.accountID = different.accountID
        require(reply.providerReplyID(in: different) == nil && reply.inReplyTo == "<rfc-parent@example.test>",
                "cross-account reply keeps portable RFC headers and drops the foreign provider ID")
        let newReceipt = try await OutboxOAuthRoute.new.submit(["inReplyTo": reply.inReplyTo!], to: ["recipient@example.test"]) { body, id in
            require(id == nil && body["action"] == nil && body["inReplyTo"] as? String == reply.inReplyTo,
                    "new OAuth endpoint receives only portable reply data")
            return "accepted"
        }
        require(newReceipt == "accepted", "OAuth route forwards a successful receipt unchanged")

        let ambiguous: [Error] = [MailFailure.response, MailFailure.network, MailServerRejection(http: 200, body: [:])]
        for result in ambiguous {
            var invocations = 0
            do {
                _ = try await OutboxOAuthRoute.forward(source.id).submit([:], to: ["recipient@example.test"]) { body, id in
                    invocations += 1
                    require(id == source.id && body["action"] as? String == "forward", "OAuth forward uses the source endpoint exactly")
                    throw result
                }
                require(false, "ambiguous OAuth forward must not be acknowledged")
            } catch {
                require(invocations == 1, "ambiguous OAuth forward never automatically submits through another endpoint")
            }
        }

        let queue = OutboxStore(directory: root)
        var job = OutboxItem(accountID: "original", from: "sender@example.test", to: "recipient@example.test")
        let originalFile = root.appendingPathComponent("catalog.txt")
        try Data("catalog".utf8).write(to: originalFile)
        let copied = URL(fileURLWithPath: try queue.importAttachment(originalFile, id: job.id))
        job.attachmentManifest = [try queue.attachmentSnapshot(copied)]
        require(queue.enqueue(job), "durable queue saves authoritative attachment manifest")
        let reopened = OutboxStore(directory: root)
        let stored = reopened.all().first!
        require(stored.attachmentManifest == job.attachmentManifest, "attachment manifest survives restart")
        let files = try reopened.verifiedAttachments(stored, legacyFiles: nil)
        require(files.count == 1 && files[0].url.path == copied.path, "restored job can find only its verified snapshot")
        try Data("changed length".utf8).write(to: copied)
        require((try? reopened.readAttachment(files[0].url, snapshot: files[0].snapshot)) == nil,
                "attachment size is rechecked before reading for transport")
        try fm.removeItem(at: copied)
        require((try? reopened.verifiedAttachments(stored, legacyFiles: nil)) == nil,
                "missing queued attachments cannot produce an empty send list")
        var oldJob = stored; oldJob.attachmentManifest = nil
        require((try? reopened.verifiedAttachments(oldJob, legacyFiles: ["catalog.txt"])) == nil,
                "legacy queued attachments must agree with the original draft")

        var interrupted: [OutboxItem] = []
        let fences: [Bool?] = [false, true, nil]
        for fence in fences {
            var value = OutboxItem(accountID: "original", from: "sender@example.test", to: "recipient@example.test")
            value.state = "sending"
            value.postStarted = fence
            interrupted.append(value)
            require(reopened.enqueue(value), "test sends persist distinct crash fences")
        }
        let recovered = OutboxStore(directory: root)
        require(interrupted.map { original in recovered.all().first { $0.id == original.id }?.state } == ["failed", "uncertain", "uncertain"],
                "only explicit pre-submit interruption is known unsent after restart")

        let state = AppState(fixture: true)
        defer { _ = state.shutdown(); try? fm.removeItem(at: state.preferences.directory) }
        var calls = 0
        state.outboxSendHook = { _ in calls += 1 }
        var damaged = OutboxItem(accountID: state.accounts[0].id, from: "sender@example.test", to: "recipient@example.test", html: "<p>retain test body</p>")
        damaged.attachmentManifest = [OutboxAttachment(storedName: "missing__catalog.txt", byteCount: 7)]
        require(state.outboxStore.enqueue(damaged), "missing-attachment job starts from a durable outbox")
        await state.sendOutbox(damaged.id)
        let retained = state.outboxStore.all().first { $0.id == damaged.id }
        require(calls == 0 && retained?.state == "failed" && retained?.postStarted == false && retained?.html == damaged.html,
                "production outbox entry point retains the original and never submits after attachment failure")
    } catch {
        require(false, "isolated outbound integrity fixture was incomplete: \(error)")
    }
}
