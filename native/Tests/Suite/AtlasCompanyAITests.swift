import Foundation
import AppKit

func runAtlasCompanyAITests(_ check: (Bool, String) -> Void) async throws {
    var row = AtlasInquiry()
    row.title = "Sensitive message title"; row.name = "Private Name"
    row.email = "private@example.org"; row.notes = "Private inquiry"
    row.country = "IP country"; row.countryIsEstimated = true
    var input = AtlasCompanyInput(row)
    check(input.fields == ["邮箱域名": "example.org"], "AI input excludes full address, name, subject, notes and estimated countries")
    row.email = "example@gmail.com"
    check(AtlasCompanyInput(row).fields.isEmpty, "personal email domain is not sent as company evidence")
    input.evidence = "Official evidence"
    let settings = AtlasAISettings(endpoint: "https://ai.example.org/v1", model: "test", key: "fixture-not-a-key")
    let request = try AtlasCompanyAI.request(input: input, settings: settings)
    check(request.url?.absoluteString == "https://ai.example.org/v1/chat/completions" && request.httpMethod == "POST", "configured API route built")
    check(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-not-a-key", "auth only in header")
    let payload = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    check(payload.contains("Official evidence") && !payload.contains("fixture-not-a-key") && !payload.contains("private@"), "no key or private mailbox data in payload")
    check((try? AtlasAISettings(endpoint: "https://ai.example.org/v1/chat/completions").requestURL().path) == "/v1/chat/completions", "full endpoint accepted")
    for invalid in ["http://ai.example.org/v1", "https://name:secret@ai.example.org", "https://ai.example.org/?x=1", "https://ai.example.org/#token"] {
        check((try? AtlasAISettings(endpoint: invalid).requestURL()) == nil, "unsafe endpoint rejected")
    }
    let content = "{\"company\":\"Acme\",\"website\":\"https://example.org\",\"kind\":\"终端用户\",\"analysis\":\"核对来源\"}"
    let envelope = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
    let result = try AtlasCompanyAI.parse(AtlasAIClient.responseText(envelope))
    check(result.company == "Acme" && result.analysis == "核对来源", "API result decodes")
    check((try? AtlasAIClient.responseText(Data("not JSON".utf8))) == nil, "malformed response rejected")
    row.company = "Manual Company"
    row.stage = .followup
    row.applyCompanyAnalysis(result)
    check(row.company == "Manual Company" && row.website == "https://example.org" && row.kind == "终端用户" &&
          row.companyAnalysis == "核对来源" && row.stage == .followup, "only blank CRM fields populated; stage preserved")
    var other = AtlasInquiry()
    other.applyCompanyAnalysis(.init(company: nil, website: "file:///private/file", kind: "guess", analysis: "不明确"))
    check(other.website.isEmpty && other.kind.isEmpty, "non-web URL and unknown customer identity discarded")
    let original = try JSONEncoder().encode(row)
    var old = try JSONSerialization.jsonObject(with: original) as! [String: Any]
    old.removeValue(forKey: "companyAnalysis")
    let decoded = try JSONDecoder().decode(AtlasInquiry.self, from: JSONSerialization.data(withJSONObject: old))
    check(decoded.companyAnalysis == nil && decoded.company == "Manual Company", "historic CRM records decode without analysis")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AtlasStore(url: dir.appendingPathComponent("crm.sqlite"))
    let savedRow = row
    _ = try await store.write { try $0.save(savedRow, link: nil, existingOnly: false) }
    let reloaded = try await AtlasStore(url: dir.appendingPathComponent("crm.sqlite")).snapshot()
    check(reloaded.inquiry(row.id)?.companyAnalysis == "核对来源", "analysis persists across a CRM database reopen")
}


func runAtlasAIReplyTests(_ check: (Bool, String) -> Void) throws {
    let excerpt = AtlasAIReply.excerpt("<div>New requested capacity</div><div>----- Original Message -----</div><div>Old footer</div>")
    check(excerpt.contains("New requested capacity") && !excerpt.contains("Old footer"), "AI reply removes quoted boilerplate")
    let chosen = AtlasAIReplyExcerpt(id: "local-id-not-sent", direction: "对方来信", date: Date(), text: excerpt)
    let request = try AtlasAIReply.request(requirement: "No quote yet", subject: "PET inquiry", excerpts: [chosen],
                                          settings: .init(model: "fixture", key: "test-only"))
    let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    check(body.contains("No quote yet") && body.contains("PET inquiry") && body.contains("New requested capacity") &&
          !body.contains("local-id-not-sent") && !body.contains("Old footer"), "only chosen excerpts and writing instructions reach the AI")
    check((try? AtlasAIReply.draftText("    ")) == nil && (try? AtlasAIReply.draftText("Reply text")) == "Reply text", "only non-empty reply text accepted")
}

@MainActor func runAtlasAIReplyEditorTest(_ check: (Bool, String) -> Void) async {
    let editor = WebHTMLComposerHandle()
    let rect = NSRect(x: 0, y: 0, width: 650, height: 420)
    let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = editor.webView
    defer { window.contentView = nil; window.close(); editor.dispose() }
    editor.loadReplyHTML(body: "<div>Existing draft</div>", quote: "<blockquote>Quoted source</blockquote>")
    let signature = await editor.replaceManagedSignatureHTML("<div>Managed footer</div>", reference: "signature",
                                                             identity: "fixture", beforeQuote: true, allowInsert: true)
    check(signature == .changed, "AI reply test has real editor signature")
    let inserted = await editor.prependAIReply("Suggested <reply>\nSecond line")
    let snapshot = await editor.flush()
    check(inserted && snapshot.text.contains("Suggested <reply>") && snapshot.text.contains("Second line"),
          "AI draft inserts editable literal text into actual composer")
    let positions = ["Suggested", "Existing draft", "Managed footer", "Quoted source"].compactMap {
        snapshot.outgoingHTML.range(of: $0)?.lowerBound
    }
    check(positions.count == 4 && positions == positions.sorted() && snapshot.signature != nil,
          "AI insertion keeps original draft, managed signature and quote")
}
