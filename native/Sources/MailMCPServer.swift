import Foundation
import Network
import AppKit
import PDFKit
import ImageIO

/// Local-only Streamable HTTP MCP server bound strictly to the loopback interface.
@MainActor final class MailMCPServer: ObservableObject {
    private unowned let state: AppState
    @Published private(set) var isRunning = false
    @Published private(set) var activePort: Int = 53683
    @Published private(set) var lastError: String? = nil
    @Published private(set) var requestCount: Int = 0

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.maillite.mcp.server", qos: .userInitiated)

    static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    static let serverName = "mail-lite"
    static let serverVersion: String = {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.97"
    }()
    nonisolated static let loopbackHost = [127, 0, 0, 1].map(String.init).joined(separator: ".")

    init(state: AppState) {
        self.state = state
        self.activePort = state.preferences.value.mcpPort
    }

    var endpointURL: String {
        let port = isRunning ? activePort : state.preferences.value.mcpPort
        return "http://\(Self.loopbackHost):\(port)/mcp"
    }

    func start() {
        guard !state.fixture else { return }
        guard state.preferences.value.mcpEnabled else {
            stop()
            return
        }
        let port = clampedPort(state.preferences.value.mcpPort)
        if isRunning && activePort == port && listener != nil { return }
        stop()

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            lastError = "端口 \(port) 无效"
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self, self.listener === newListener else { return }
                    switch newState {
                    case .ready:
                        self.activePort = port
                        self.isRunning = true
                        self.lastError = nil
                    case .failed(let error):
                        self.isRunning = false
                        self.lastError = "端口 \(port) 启动失败：\(error.localizedDescription)"
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            listener = newListener
            activePort = port
            newListener.start(queue: queue)
        } catch {
            lastError = "端口 \(port) 启动失败：\(error.localizedDescription)"
            isRunning = false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    func applyPreferencesAndRestart() {
        stop()
        if state.preferences.value.mcpEnabled {
            start()
        } else {
            lastError = nil
        }
    }

    private func clampedPort(_ raw: Int) -> Int {
        (1024...65535).contains(raw) ? raw : 53683
    }

    // MARK: - HTTP Connection Handling

    nonisolated private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTP(connection: connection, buffer: Data())
    }

    nonisolated private func receiveHTTP(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            var nextBuffer = buffer
            if let data, !data.isEmpty {
                nextBuffer.append(data)
            }
            if nextBuffer.count > 2 * 1024 * 1024 {
                self.sendHTTP(connection: connection, status: "413 Payload Too Large", body: Data("{\"error\":\"payload too large\"}".utf8))
                return
            }
            if let request = Self.tryParseHTTPRequest(nextBuffer) {
                Task { @MainActor [weak self] in
                    guard let self else { connection.cancel(); return }
                    await self.routeHTTPRequest(request, connection: connection)
                }
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receiveHTTP(connection: connection, buffer: nextBuffer)
        }
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    nonisolated private static func tryParseHTTPRequest(_ data: Data) -> HTTPRequest? {
        let separator = Data([13, 10, 13, 10])
        guard let range = data.range(of: separator) else { return nil }
        let headerData = data[..<range.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let bodyStart = range.upperBound
        let rawBody = Data(data[bodyStart...])

        if (headers["transfer-encoding"] ?? "").lowercased().contains("chunked") {
            guard let decoded = decodeChunked(rawBody) else { return nil }
            return HTTPRequest(method: method, path: path, headers: headers, body: decoded)
        }

        let contentLength = Int(headers["content-length"] ?? "") ?? 0
        if rawBody.count < contentLength { return nil }
        let body = contentLength > 0 ? Data(rawBody.prefix(contentLength)) : Data()
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    nonisolated private static func decodeChunked(_ data: Data) -> Data? {
        var result = Data()
        var index = data.startIndex
        let crlf = Data([13, 10])
        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { return nil }
            guard let sizeStr = String(data: data[index..<lineEnd.lowerBound], encoding: .utf8)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces),
                  let size = Int(sizeStr, radix: 16) else { return nil }
            index = lineEnd.upperBound
            if size == 0 {
                return result
            }
            guard index + size + 2 <= data.endIndex else { return nil }
            result.append(data[index..<(index + size)])
            index += size + 2
        }
        return nil
    }

    nonisolated private func sendHTTP(
        connection: NWConnection,
        status: String,
        contentType: String = "application/json; charset=utf-8",
        extraHeaders: [String: String] = [:],
        body: Data = Data()
    ) {
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, Authorization, Mcp-Session-Id, MCP-Protocol-Version",
            "Connection: close"
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        var payload = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func routeHTTPRequest(_ req: HTTPRequest, connection: NWConnection) async {
        if req.method == "OPTIONS" {
            sendHTTP(connection: connection, status: "204 No Content")
            return
        }
        if req.method == "GET" && req.path == "/health" {
            let info: [String: Any] = [
                "status": "ok",
                "server": Self.serverName,
                "version": Self.serverVersion,
                "accounts": state.accounts.count
            ]
            sendHTTP(connection: connection, status: "200 OK", body: Self.jsonBytes(info))
            return
        }
        guard req.path == "/mcp" || req.path == "/" else {
            sendHTTP(connection: connection, status: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
            return
        }
        if req.method == "GET" {
            sendHTTP(connection: connection, status: "405 Method Not Allowed", body: Data("{\"error\":\"SSE stream not enabled; use POST\"}".utf8))
            return
        }
        if req.method == "DELETE" {
            sendHTTP(connection: connection, status: "200 OK", body: Data("{\"ok\":true}".utf8))
            return
        }
        guard req.method == "POST" else {
            sendHTTP(connection: connection, status: "405 Method Not Allowed", body: Data("{\"error\":\"method not allowed\"}".utf8))
            return
        }

        let expectedToken = state.preferences.value.mcpToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !expectedToken.isEmpty {
            let auth = req.headers["authorization"] ?? ""
            let provided = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
            guard provided == expectedToken else {
                sendHTTP(connection: connection, status: "401 Unauthorized", body: Data("{\"error\":\"invalid bearer token\"}".utf8))
                return
            }
        }

        requestCount += 1
        guard let parsed = try? JSONSerialization.jsonObject(with: req.body, options: []) else {
            let err = Self.rpcError(id: NSNull(), code: -32700, message: "Parse error")
            sendHTTP(connection: connection, status: "400 Bad Request", body: Self.jsonBytes(err))
            return
        }

        let negotiatedVersion = Self.supportedProtocolVersions.first ?? "2025-06-18"
        if let single = parsed as? [String: Any] {
            if let response = await handleRPC(single) {
                sendHTTP(connection: connection, status: "200 OK", extraHeaders: ["MCP-Protocol-Version": negotiatedVersion], body: Self.jsonBytes(response))
            } else {
                sendHTTP(connection: connection, status: "202 Accepted")
            }
        } else if let batch = parsed as? [[String: Any]] {
            var responses: [[String: Any]] = []
            for item in batch {
                if let resp = await handleRPC(item) {
                    responses.append(resp)
                }
            }
            if responses.isEmpty {
                sendHTTP(connection: connection, status: "202 Accepted")
            } else {
                sendHTTP(connection: connection, status: "200 OK", extraHeaders: ["MCP-Protocol-Version": negotiatedVersion], body: Self.jsonBytes(responses))
            }
        } else {
            let err = Self.rpcError(id: NSNull(), code: -32600, message: "Invalid Request")
            sendHTTP(connection: connection, status: "400 Bad Request", body: Self.jsonBytes(err))
        }
    }

    // MARK: - JSON-RPC 2.0 & MCP Protocol

    private func handleRPC(_ req: [String: Any]) async -> [String: Any]? {
        guard let method = req["method"] as? String else {
            let id = req["id"] ?? NSNull()
            return Self.rpcError(id: id, code: -32600, message: "Invalid Request: missing method")
        }
        let hasID = req["id"] != nil && !(req["id"] is NSNull)
        let id: Any = req["id"] ?? NSNull()
        let params = req["params"] as? [String: Any] ?? [:]

        if method.hasPrefix("notifications/") {
            return nil
        }

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let protocolVersion: String
            if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
                protocolVersion = requestedVersion
            } else {
                protocolVersion = Self.supportedProtocolVersions.first ?? "2025-06-18"
            }
            let result: [String: Any] = [
                "protocolVersion": protocolVersion,
                "capabilities": [
                    "tools": ["listChanged": true]
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "version": Self.serverVersion
                ],
                "instructions": "Mail Lite local MCP server. Use list_accounts first to discover connected email accounts, then list_messages or search_messages, get_message / get_thread to read full email content, and get_attachment to inspect attachments or inline images (returns native MCP image blocks for images, extracted text for PDF/text files, and local temp file paths for Office/binary files). Sending emails directly is disabled; use create_draft to save a draft for user review."
            ]
            return hasID ? Self.rpcResult(id: id, result: result) : nil

        case "ping":
            return hasID ? Self.rpcResult(id: id, result: [String: Any]()) : nil

        case "resources/list":
            return hasID ? Self.rpcResult(id: id, result: ["resources": []]) : nil

        case "prompts/list":
            return hasID ? Self.rpcResult(id: id, result: ["prompts": []]) : nil

        case "tools/list":
            return hasID ? Self.rpcResult(id: id, result: ["tools": buildToolDefinitions()]) : nil

        case "tools/call":
            guard let name = params["name"] as? String else {
                return hasID ? Self.rpcError(id: id, code: -32602, message: "Missing tool name") : nil
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = await executeTool(name: name, arguments: arguments)
            return hasID ? Self.rpcResult(id: id, result: toolResult) : nil

        default:
            return hasID ? Self.rpcError(id: id, code: -32601, message: "Method not found: \(method)") : nil
        }
    }

    private func buildToolDefinitions() -> [[String: Any]] {
        var tools: [[String: Any]] = [
            toolSchema(
                name: "list_accounts",
                description: "List all email accounts configured in Mail Lite, including account IDs, email addresses, connection status, and unread counts.",
                properties: [:],
                required: []
            ),
            toolSchema(
                name: "list_folders",
                description: "List mailbox folders (Inbox, Sent, Drafts, Archive, Trash, custom folders) and unread counts.",
                properties: [
                    "account_id": ["type": "string", "description": "Optional account ID or email address to filter folders."]
                ],
                required: []
            ),
            toolSchema(
                name: "list_labels",
                description: "List available email labels/tags for connected accounts.",
                properties: [
                    "account_id": ["type": "string", "description": "Optional account ID or email address to filter labels."]
                ],
                required: []
            ),
            toolSchema(
                name: "list_messages",
                description: "List recent emails from Mail Lite's synchronized store with optional filtering by account, folder, unread status, flagged status, or attachments.",
                properties: [
                    "account_id": ["type": "string", "description": "Optional account ID or email address."],
                    "folder": ["type": "string", "description": "Optional folder ID, system name (Inbox, Sent, Drafts, Trash, Spam), or folder title."],
                    "unread_only": ["type": "boolean", "description": "If true, return only unread messages."],
                    "flagged_only": ["type": "boolean", "description": "If true, return only flagged/starred messages."],
                    "has_attachment": ["type": "boolean", "description": "If true, return only messages with attachments."],
                    "limit": ["type": "integer", "description": "Maximum number of messages to return (1-100, default 20)."]
                ],
                required: []
            ),
            toolSchema(
                name: "search_messages",
                description: "Search emails across connected accounts by keyword in subject, sender, or preview snippet.",
                properties: [
                    "query": ["type": "string", "description": "Search query text (keywords, sender name, email address, or subject terms)."],
                    "account_id": ["type": "string", "description": "Optional account ID or email address."],
                    "unread_only": ["type": "boolean", "description": "If true, restrict matches to unread emails."],
                    "limit": ["type": "integer", "description": "Maximum number of results (1-100, default 20)."]
                ],
                required: ["query"]
            ),
            toolSchema(
                name: "get_message",
                description: "Read the full content of a specific email message by its message_key (returned by list_messages/search_messages) or message_id.",
                properties: [
                    "message_key": ["type": "string", "description": "The unique message_key from list_messages or search_messages."],
                    "message_id": ["type": "string", "description": "Optional fallback raw message ID if message_key is not provided."],
                    "max_body_chars": ["type": "integer", "description": "Optional max characters for plain text body (default 20000)."]
                ],
                required: []
            ),
            toolSchema(
                name: "get_thread",
                description: "Read all messages in the same email conversation/thread given any message_key in that thread.",
                properties: [
                    "message_key": ["type": "string", "description": "The message_key of any message in the thread."],
                    "include_bodies": ["type": "boolean", "description": "If true, load full plain-text bodies for each message in the thread (default true)."]
                ],
                required: ["message_key"]
            ),
            toolSchema(
                name: "get_attachment",
                description: "Download and read an email attachment or inline image. Images are returned as native MCP image content; PDFs and text files return extracted text (plus page 1 image for scanned PDFs); Office/binary files are saved to a local temp path for inspection.",
                properties: [
                    "message_key": ["type": "string", "description": "The message_key of the email containing the attachment."],
                    "attachment_id": ["type": "string", "description": "The attachment id (or cid) from attachments or inline_images returned by get_message/get_thread."],
                    "filename": ["type": "string", "description": "Optional filename to match if attachment_id is omitted."],
                    "save_to_disk": ["type": "boolean", "description": "If true, also save the raw attachment file to a local temp directory and return saved_path (default false; always true for PDF and binary/Office files)."],
                    "max_text_chars": ["type": "integer", "description": "Max extracted text characters for PDF/text attachments (default 30000)."],
                    "max_image_dimension": ["type": "integer", "description": "Max pixel width/height when resizing images before returning (default 1600)."]
                ],
                required: ["message_key"]
            )
        ]

        if state.preferences.value.mcpAllowDrafts {
            tools.append(toolSchema(
                name: "create_draft",
                description: "Save a new email draft locally in Mail Lite for user review. Never sends email automatically.",
                properties: [
                    "account_id": ["type": "string", "description": "Optional account ID or email address to draft from (defaults to first account)."],
                    "to": ["type": "string", "description": "Recipient email address(es), comma-separated."],
                    "cc": ["type": "string", "description": "Optional CC email address(es), comma-separated."],
                    "bcc": ["type": "string", "description": "Optional BCC email address(es), comma-separated."],
                    "subject": ["type": "string", "description": "Email subject line."],
                    "body": ["type": "string", "description": "Plain text email body."],
                    "open_window": ["type": "boolean", "description": "If true, open the draft composer window in Mail Lite (default false)."]
                ],
                required: ["to", "subject", "body"]
            ))
        }

        if state.preferences.value.mcpAllowMutations {
            tools.append(toolSchema(
                name: "mark_read",
                description: "Mark one or more emails as read or unread.",
                properties: [
                    "message_keys": ["type": "array", "items": ["type": "string"], "description": "Array of message_key values to update."],
                    "read": ["type": "boolean", "description": "True to mark as read, false to mark as unread (default true)."]
                ],
                required: ["message_keys"]
            ))
            tools.append(toolSchema(
                name: "archive_message",
                description: "Archive one or more email messages.",
                properties: [
                    "message_keys": ["type": "array", "items": ["type": "string"], "description": "Array of message_key values to archive."]
                ],
                required: ["message_keys"]
            ))
            tools.append(toolSchema(
                name: "set_label",
                description: "Add or remove a label on one or more email messages.",
                properties: [
                    "message_keys": ["type": "array", "items": ["type": "string"], "description": "Array of message_key values."],
                    "label_id": ["type": "string", "description": "Label ID or label name from list_labels."],
                    "add": ["type": "boolean", "description": "True to add label, false to remove label (default true)."]
                ],
                required: ["message_keys", "label_id"]
            ))
        }

        return tools
    }

    private func toolSchema(name: String, description: String, properties: [String: Any], required: [String]) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": properties,
                "required": required
            ]
        ]
    }

    nonisolated static func rpcResult(id: Any, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    nonisolated static func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    nonisolated static func jsonBytes(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
    }

    private func toolSuccess(_ payload: Any) -> [String: Any] {
        let text: String
        if let str = payload as? String {
            text = str
        } else if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                  let json = String(data: data, encoding: .utf8) {
            text = json
        } else {
            text = "{}"
        }
        return [
            "content": [["type": "text", "text": text]],
            "isError": false
        ]
    }

    private func toolError(_ message: String) -> [String: Any] {
        [
            "content": [["type": "text", "text": message]],
            "isError": true
        ]
    }

    // MARK: - Tool Implementations

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private func executeTool(name: String, arguments args: [String: Any]) async -> [String: Any] {
        switch name {
        case "list_accounts":
            return handleListAccounts()
        case "list_folders":
            return handleListFolders(args)
        case "list_labels":
            return handleListLabels(args)
        case "list_messages":
            return handleListMessages(args)
        case "search_messages":
            return handleSearchMessages(args)
        case "get_message":
            return await handleGetMessage(args)
        case "get_thread":
            return await handleGetThread(args)
        case "get_attachment":
            return await handleGetAttachment(args)
        case "create_draft":
            guard state.preferences.value.mcpAllowDrafts else {
                return toolError("Draft creation is disabled in Mail Lite Settings -> MCP.")
            }
            return handleCreateDraft(args)
        case "mark_read":
            guard state.preferences.value.mcpAllowMutations else {
                return toolError("Message mutations are disabled in Mail Lite Settings -> MCP.")
            }
            return await handleMarkRead(args)
        case "archive_message":
            guard state.preferences.value.mcpAllowMutations else {
                return toolError("Message mutations are disabled in Mail Lite Settings -> MCP.")
            }
            return await handleArchiveMessage(args)
        case "set_label":
            guard state.preferences.value.mcpAllowMutations else {
                return toolError("Message mutations are disabled in Mail Lite Settings -> MCP.")
            }
            return await handleSetLabel(args)
        default:
            return toolError("Unknown tool: \(name)")
        }
    }

    private func resolveAccountID(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if state.accounts.contains(where: { $0.id == raw }) { return raw }
        let lower = raw.lowercased()
        if let matched = state.accounts.first(where: {
            $0.name.lowercased() == lower || state.email(for: $0.id).lowercased() == lower
        }) {
            return matched.id
        }
        return raw
    }

    private func folderName(accountID: String, folderID: String) -> String {
        if let f = state.folders(accountID).first(where: { $0.id == folderID }) {
            return f.systemName ?? f.name
        }
        return folderID
    }

    private func messageSummaryDict(_ msg: MailMessage) -> [String: Any] {
        var dict: [String: Any] = [
            "message_key": msg.key,
            "message_id": msg.id,
            "account_id": msg.accountID,
            "account_email": state.email(for: msg.accountID),
            "folder_id": msg.folderID,
            "folder": folderName(accountID: msg.accountID, folderID: msg.folderID),
            "subject": msg.subject,
            "sender": msg.sender,
            "preview": msg.preview,
            "date": Self.isoFormatter.string(from: msg.date),
            "unread": msg.unread,
            "has_attachment": msg.attachment,
            "flagged": msg.hasFlag,
            "replied": msg.replied,
            "forwarded": msg.forwarded
        ]
        if let fromAddr = msg.fromAddress { dict["from_address"] = fromAddr }
        if let threadID = msg.threadID { dict["thread_id"] = threadID }
        if let threadCount = msg.threadCount { dict["thread_count"] = threadCount }
        if let labels = msg.labels, !labels.isEmpty { dict["labels"] = labels }
        return dict
    }

    private func handleListAccounts() -> [String: Any] {
        let items: [[String: Any]] = state.accounts.map { account in
            let email = state.email(for: account.id)
            let inbox = state.sessions[account.id]?.inbox
            let unread = inbox.map { state.folderUnread(account.id, $0) } ?? 0
            let connected = state.sessions[account.id] != nil && state.accountErrors[account.id] == nil
            let provider = account.isIMAPSMTP ? "imap_smtp" : (state.isZohoOAuth(account) ? "zoho_oauth" : "zoho_web")
            var item: [String: Any] = [
                "account_id": account.id,
                "name": account.name,
                "email": email,
                "provider": provider,
                "connected": connected,
                "inbox_unread": unread,
                "cached_messages": state.messageStore.values.filter { $0.accountID == account.id }.count
            ]
            if let err = state.accountErrors[account.id] {
                item["error"] = err
            }
            return item
        }
        return toolSuccess([
            "accounts": items,
            "total_unread": state.unreadTotal
        ])
    }

    private func handleListFolders(_ args: [String: Any]) -> [String: Any] {
        let targetAccountID = resolveAccountID(args["account_id"] as? String)
        let accounts = state.accounts.filter { targetAccountID == nil || $0.id == targetAccountID }
        var rows: [[String: Any]] = []
        for account in accounts {
            let email = state.email(for: account.id)
            for folder in state.folders(account.id) {
                var item: [String: Any] = [
                    "account_id": account.id,
                    "account_email": email,
                    "folder_id": folder.id,
                    "name": folder.name,
                    "title": folder.title,
                    "path": folder.path,
                    "unread": state.folderUnread(account.id, folder)
                ]
                if let sys = folder.systemName { item["system_name"] = sys }
                if let total = folder.total { item["total"] = total }
                rows.append(item)
            }
        }
        return toolSuccess(["folders": rows])
    }

    private func handleListLabels(_ args: [String: Any]) -> [String: Any] {
        let targetAccountID = resolveAccountID(args["account_id"] as? String)
        let accounts = state.accounts.filter { targetAccountID == nil || $0.id == targetAccountID }
        var rows: [[String: Any]] = []
        for account in accounts {
            let email = state.email(for: account.id)
            for label in state.labelsByAccount[account.id] ?? [] {
                rows.append([
                    "account_id": account.id,
                    "account_email": email,
                    "label_id": label.id,
                    "name": label.name,
                    "color": label.color
                ])
            }
        }
        return toolSuccess(["labels": rows])
    }

    private func handleListMessages(_ args: [String: Any]) -> [String: Any] {
        let targetAccountID = resolveAccountID(args["account_id"] as? String)
        let folderFilter = (args["folder"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unreadOnly = (args["unread_only"] as? Bool) ?? false
        let flaggedOnly = (args["flagged_only"] as? Bool) ?? false
        let hasAttachment = (args["has_attachment"] as? Bool) ?? false
        let limit = min(100, max(1, (args["limit"] as? Int) ?? 20))

        let validAccountIDs = Set(state.accounts.map(\.id))
        var candidates = state.messageStore.values.filter { msg in
            guard validAccountIDs.contains(msg.accountID) else { return false }
            if let targetAccountID, msg.accountID != targetAccountID { return false }
            if unreadOnly && !msg.unread { return false }
            if flaggedOnly && !msg.hasFlag { return false }
            if hasAttachment && !msg.attachment { return false }
            if let folderFilter, !folderFilter.isEmpty {
                let f = state.folders(msg.accountID).first(where: { $0.id == msg.folderID })
                let matches = msg.folderID.lowercased() == folderFilter ||
                    (f?.systemName?.lowercased() == folderFilter) ||
                    (f?.name.lowercased() == folderFilter) ||
                    (f?.title.lowercased() == folderFilter)
                if !matches { return false }
            }
            return true
        }
        candidates.sort { $0.date > $1.date }
        let slice = candidates.prefix(limit).map { messageSummaryDict($0) }
        return toolSuccess([
            "count": slice.count,
            "total_matched": candidates.count,
            "messages": slice
        ])
    }

    private func handleSearchMessages(_ args: [String: Any]) -> [String: Any] {
        guard let rawQuery = args["query"] as? String else {
            return toolError("Missing required parameter: query")
        }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return toolError("Query must not be empty")
        }
        let targetAccountID = resolveAccountID(args["account_id"] as? String)
        let unreadOnly = (args["unread_only"] as? Bool) ?? false
        let limit = min(100, max(1, (args["limit"] as? Int) ?? 20))
        let terms = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)

        let validAccountIDs = Set(state.accounts.map(\.id))
        var matches = state.messageStore.values.filter { msg in
            guard validAccountIDs.contains(msg.accountID) else { return false }
            if let targetAccountID, msg.accountID != targetAccountID { return false }
            if unreadOnly && !msg.unread { return false }
            let haystack = "\(msg.subject)\n\(msg.sender)\n\(msg.fromAddress ?? "")\n\(msg.preview)".lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
        matches.sort { $0.date > $1.date }
        let slice = matches.prefix(limit).map { messageSummaryDict($0) }
        return toolSuccess([
            "query": query,
            "count": slice.count,
            "total_matched": matches.count,
            "messages": slice
        ])
    }

    private func findMessage(key: String?, id: String?) -> MailMessage? {
        if let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            if let exact = state.messageStore[key] { return exact }
        }
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            if let byID = state.messageStore.values.first(where: { $0.id == id }) { return byID }
        }
        return nil
    }

    private func handleGetMessage(_ args: [String: Any]) async -> [String: Any] {
        let key = args["message_key"] as? String
        let id = args["message_id"] as? String
        guard let message = findMessage(key: key, id: id) else {
            return toolError("Message not found. Call list_messages or search_messages first to obtain a valid message_key.")
        }
        let maxChars = min(100_000, max(500, (args["max_body_chars"] as? Int) ?? 20_000))
        var result = messageSummaryDict(message)
        if let detail = await state.loadDetail(message) {
            result["from"] = detail.from
            result["to"] = detail.to
            result["cc"] = detail.cc
            if let bcc = detail.bcc, !bcc.isEmpty { result["bcc"] = bcc }
            if !detail.replyTo.isEmpty { result["reply_to"] = detail.replyTo }
            let plain = MailHTML.plainText(detail.html)
            if plain.count > maxChars {
                result["body_text"] = String(plain.prefix(maxChars)) + "\n...[truncated]"
                result["truncated"] = true
            } else {
                result["body_text"] = plain
                result["truncated"] = false
            }
            let (attachmentsList, inlineList) = attachmentMetadataLists(for: detail)
            result["attachments"] = attachmentsList
            if !inlineList.isEmpty {
                result["inline_images"] = inlineList
            }
        } else {
            result["body_text"] = message.preview
            result["body_warning"] = "Full message body could not be fetched; showing cached preview snippet."
        }
        return toolSuccess(result)
    }

    private func handleGetThread(_ args: [String: Any]) async -> [String: Any] {
        guard let key = args["message_key"] as? String,
              let anchor = findMessage(key: key, id: nil) else {
            return toolError("Message not found for message_key.")
        }
        let includeBodies = (args["include_bodies"] as? Bool) ?? true
        let members = state.threadMembers(for: anchor).sorted { $0.date < $1.date }
        var output: [[String: Any]] = []
        for member in members {
            var item = messageSummaryDict(member)
            if includeBodies, let detail = await state.loadDetail(member) {
                item["from"] = detail.from
                item["to"] = detail.to
                item["cc"] = detail.cc
                let plain = MailHTML.plainText(detail.html)
                item["body_text"] = plain.count > 12_000 ? String(plain.prefix(12_000)) + "\n...[truncated]" : plain
                let (attachmentsList, inlineList) = attachmentMetadataLists(for: detail)
                item["attachments"] = attachmentsList
                if !inlineList.isEmpty {
                    item["inline_images"] = inlineList
                }
            }
            output.append(item)
        }
        return toolSuccess([
            "thread_id": anchor.threadID ?? anchor.id,
            "count": output.count,
            "messages": output
        ])
    }

    private func attachmentMetadataLists(for detail: MailDetail) -> ([[String: Any]], [[String: Any]]) {
        let visibleIDs = Set(detail.visibleAttachments.map(\.id))
        let attachmentsList: [[String: Any]] = detail.visibleAttachments.map { att in
            var item: [String: Any] = [
                "id": att.id,
                "name": att.name,
                "size": att.size,
                "mime_type": Self.inferMimeType(name: att.name, data: nil),
                "inline": false
            ]
            if !att.cid.isEmpty { item["cid"] = att.cid }
            return item
        }
        let inlineList: [[String: Any]] = detail.inline.filter { !visibleIDs.contains($0.id) }.map { att in
            var item: [String: Any] = [
                "id": att.id,
                "name": att.name,
                "size": att.size,
                "mime_type": Self.inferMimeType(name: att.name, data: nil),
                "inline": true
            ]
            if !att.cid.isEmpty { item["cid"] = att.cid }
            return item
        }
        return (attachmentsList, inlineList)
    }

    private func handleGetAttachment(_ args: [String: Any]) async -> [String: Any] {
        let key = args["message_key"] as? String
        let id = args["message_id"] as? String
        guard let message = findMessage(key: key, id: id) else {
            return toolError("Message not found. Call list_messages or search_messages first to obtain a valid message_key.")
        }
        guard let detail = await state.loadDetail(message) else {
            return toolError("Could not load message detail to resolve attachments.")
        }

        var seen = Set<String>()
        var allAttachments: [MailAttachment] = []
        for att in detail.visibleAttachments + detail.attachments + detail.inline {
            if seen.insert(att.id).inserted {
                allAttachments.append(att)
            }
        }
        guard !allAttachments.isEmpty else {
            return toolError("This email has no attachments or inline images.")
        }

        let requestedID = (args["attachment_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedName = (args["filename"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let target: MailAttachment?
        if let requestedID, !requestedID.isEmpty {
            target = allAttachments.first(where: { $0.id == requestedID || $0.cid == requestedID })
        } else if let requestedName, !requestedName.isEmpty {
            target = allAttachments.first(where: { $0.name.caseInsensitiveCompare(requestedName) == .orderedSame })
                ?? allAttachments.first(where: { $0.name.localizedCaseInsensitiveContains(requestedName) })
        } else if allAttachments.count == 1 {
            target = allAttachments[0]
        } else {
            let available = allAttachments.map { "\($0.id): \($0.name) (\($0.size) bytes)" }.joined(separator: "; ")
            return toolError("Multiple attachments found. Please specify attachment_id or filename. Available: \(available)")
        }

        guard let file = target else {
            let available = allAttachments.map { "\($0.id): \($0.name)" }.joined(separator: ", ")
            return toolError("Attachment not found on this message. Available: \(available)")
        }

        let rawData: Data
        do {
            rawData = try await state.attachmentData(file, message: message)
        } catch {
            return toolError("Failed to download attachment '\(file.name)': \(error.localizedDescription)")
        }

        let mime = Self.inferMimeType(name: file.name, data: rawData)
        let saveToDisk = (args["save_to_disk"] as? Bool) ?? false
        let maxTextChars = min(100_000, max(500, (args["max_text_chars"] as? Int) ?? 30_000))
        let maxImageDim = min(2400, max(256, (args["max_image_dimension"] as? Int) ?? 1600))

        var meta: [String: Any] = [
            "message_key": message.key,
            "attachment_id": file.id,
            "filename": file.name,
            "mime_type": mime,
            "size_bytes": rawData.count
        ]

        // 1. Image attachment or inline image -> return native MCP image content block
        if mime.hasPrefix("image/") {
            if saveToDisk, let saved = Self.saveTempAttachment(data: rawData, name: file.name, messageID: message.id, attachmentID: file.id) {
                meta["saved_path"] = saved
            }
            if let encoded = Self.prepareImageForMCP(data: rawData, maxDimension: maxImageDim) {
                meta["returned_mime_type"] = encoded.mimeType
                meta["width"] = encoded.width
                meta["height"] = encoded.height
                meta["returned_bytes"] = encoded.data.count
                let metaJSON = Self.prettyJSONString(meta)
                return [
                    "content": [
                        ["type": "text", "text": metaJSON],
                        ["type": "image", "data": encoded.data.base64EncodedString(), "mimeType": encoded.mimeType]
                    ],
                    "isError": false
                ]
            }
            if let saved = Self.saveTempAttachment(data: rawData, name: file.name, messageID: message.id, attachmentID: file.id) {
                meta["saved_path"] = saved
            }
            if mime == "image/svg+xml", let svgText = String(data: rawData, encoding: .utf8) {
                meta["extracted_text"] = svgText.count > maxTextChars ? String(svgText.prefix(maxTextChars)) + "\n...[truncated]" : svgText
            } else {
                meta["note"] = "Could not rasterize image for inline MCP preview; saved raw file to saved_path."
            }
            return toolSuccess(meta)
        }

        // 2. PDF attachment -> extract text via PDFKit + save temp copy + render page 1 if scanned
        if mime == "application/pdf" {
            if let saved = Self.saveTempAttachment(data: rawData, name: file.name, messageID: message.id, attachmentID: file.id) {
                meta["saved_path"] = saved
            }
            if let pdf = PDFDocument(data: rawData) {
                let pageCount = pdf.pageCount
                meta["page_count"] = pageCount
                var chunks: [String] = []
                var totalLen = 0
                var truncated = false
                for idx in 0..<pageCount {
                    if let pageText = pdf.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pageText.isEmpty {
                        let block = "--- Page \(idx + 1) ---\n\(pageText)"
                        if totalLen + block.count > maxTextChars {
                            let remaining = max(0, maxTextChars - totalLen)
                            if remaining > 0 { chunks.append(String(block.prefix(remaining))) }
                            truncated = true
                            break
                        }
                        chunks.append(block)
                        totalLen += block.count + 2
                    }
                }
                let extracted = chunks.joined(separator: "\n\n")
                meta["extracted_text"] = extracted
                meta["truncated"] = truncated

                if extracted.isEmpty, let firstPage = pdf.page(at: 0),
                   let pageImage = Self.renderPDFPageForMCP(firstPage, maxDimension: maxImageDim) {
                    meta["note"] = "PDF has no selectable text layer (likely scanned). Page 1 is attached as an image; full PDF is saved at saved_path."
                    let metaJSON = Self.prettyJSONString(meta)
                    return [
                        "content": [
                            ["type": "text", "text": metaJSON],
                            ["type": "image", "data": pageImage.data.base64EncodedString(), "mimeType": pageImage.mimeType]
                        ],
                        "isError": false
                    ]
                }
            } else {
                meta["note"] = "Could not parse PDF document; raw file saved to saved_path."
            }
            return toolSuccess(meta)
        }

        // 3. Plain text / structured text files
        if Self.isTextLikeMime(mime, filename: file.name) {
            if saveToDisk, let saved = Self.saveTempAttachment(data: rawData, name: file.name, messageID: message.id, attachmentID: file.id) {
                meta["saved_path"] = saved
            }
            let decoded = String(data: rawData, encoding: .utf8) ?? String(data: rawData, encoding: .isoLatin1) ?? ""
            if decoded.count > maxTextChars {
                meta["extracted_text"] = String(decoded.prefix(maxTextChars)) + "\n...[truncated]"
                meta["truncated"] = true
            } else {
                meta["extracted_text"] = decoded
                meta["truncated"] = false
            }
            return toolSuccess(meta)
        }

        // 4. Office documents, archives, and other binary attachments -> save to temp disk
        if let saved = Self.saveTempAttachment(data: rawData, name: file.name, messageID: message.id, attachmentID: file.id) {
            meta["saved_path"] = saved
            meta["note"] = "Binary/Office attachment saved locally to saved_path so your AI client can inspect or parse it directly."
        } else {
            meta["note"] = "Could not save binary attachment to temporary directory."
        }
        return toolSuccess(meta)
    }

    private static func prettyJSONString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private static func saveTempAttachment(data: Data, name: String, messageID: String, attachmentID: String) -> String? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("mail-lite-mcp-attachments", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let safeBase = (name as NSString).lastPathComponent
                .replacingOccurrences(of: "[^A-Za-z0-9._\\-\\u{4e00}-\\u{9fff} ]", with: "_", options: .regularExpression)
            let finalName = safeBase.isEmpty ? "attachment.bin" : safeBase
            let prefix = "\(messageID.prefix(12))_\(attachmentID.prefix(12))"
            let url = dir.appendingPathComponent("\(prefix)_\(finalName)")
            try data.write(to: url, options: .atomic)
            return url.path
        } catch {
            return nil
        }
    }

    private static func prepareImageForMCP(data: Data, maxDimension: Int) -> (data: Data, mimeType: String, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let width = cgImage.width
        let height = cgImage.height
        let alpha = cgImage.alphaInfo
        let hasAlpha = alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast

        if hasAlpha, let png = rep.representation(using: .png, properties: [:]), png.count <= 2_500_000 {
            return (png, "image/png", width, height)
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            return (jpeg, "image/jpeg", width, height)
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            return (png, "image/png", width, height)
        }
        return nil
    }

    private static func renderPDFPageForMCP(_ page: PDFPage, maxDimension: Int) -> (data: Data, mimeType: String)? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(CGFloat(maxDimension) / max(bounds.width, bounds.height), 2.5)
        let size = NSSize(width: max(200, bounds.width * scale), height: max(200, bounds.height * scale))
        let img = page.thumbnail(of: size, for: .mediaBox)
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
            return (jpeg, "image/jpeg")
        }
        return nil
    }

    private static func inferMimeType(name: String, data: Data?) -> String {
        if let data, data.count >= 4 {
            let b = [UInt8](data.prefix(12))
            if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
            if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
            if b.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
            if b.count >= 12, b[0...3] == [0x52, 0x49, 0x46, 0x46], b[8...11] == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
            if b.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "application/pdf" }
        }
        switch (name as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heic"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "txt", "log": return "text/plain"
        case "csv": return "text/csv"
        case "tsv": return "text/tab-separated-values"
        case "md", "markdown": return "text/markdown"
        case "html", "htm": return "text/html"
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "yaml", "yml": return "text/yaml"
        case "ics": return "text/calendar"
        case "vcf": return "text/vcard"
        case "eml": return "message/rfc822"
        case "doc": return "application/msword"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls": return "application/vnd.ms-excel"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "ppt": return "application/vnd.ms-powerpoint"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    private static func isTextLikeMime(_ mime: String, filename: String) -> Bool {
        if mime.hasPrefix("text/") { return true }
        if ["application/json", "application/xml", "message/rfc822"].contains(mime) { return true }
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["txt", "csv", "tsv", "json", "xml", "md", "html", "htm", "log", "yaml", "yml", "ics", "vcf", "eml"].contains(ext)
    }

    private func handleCreateDraft(_ args: [String: Any]) -> [String: Any] {
        guard let to = (args["to"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty else {
            return toolError("Missing required parameter: to")
        }
        let subject = (args["subject"] as? String) ?? ""
        let body = (args["body"] as? String) ?? ""
        let cc = (args["cc"] as? String) ?? ""
        let bccInput = (args["bcc"] as? String) ?? ""
        let openWindow = (args["open_window"] as? Bool) ?? false

        let targetID = resolveAccountID(args["account_id"] as? String) ?? state.accounts.first?.id
        guard let accountID = targetID,
              let account = state.accounts.first(where: { $0.id == accountID }) else {
            return toolError("No email account is configured in Mail Lite.")
        }
        let from = state.sessions[accountID]?.addresses.first ?? state.email(for: accountID)
        var draft = MailDraft(
            accountID: accountID,
            from: from,
            mode: ComposeMode.new.rawValue,
            source: nil,
            to: to,
            cc: cc,
            bcc: bccInput.isEmpty ? state.defaultBcc(for: accountID, from: from) : bccInput,
            subject: subject,
            body: body
        )
        draft.trackingEnabled = state.tracking.defaultEnabled
        do {
            try state.draftStore.save(draft)
            state.draftsVersion += 1
            if openWindow {
                state.editDraft(draft)
            }
            return toolSuccess([
                "saved": true,
                "draft_id": draft.id,
                "account_id": account.id,
                "from": from,
                "to": to,
                "subject": subject,
                "note": "Draft saved locally in Mail Lite. Emails are never sent automatically by MCP."
            ])
        } catch {
            return toolError("Failed to save draft: \(error.localizedDescription)")
        }
    }

    private func resolveMessages(_ args: [String: Any]) -> [MailMessage] {
        let keys = (args["message_keys"] as? [String]) ?? []
        return keys.compactMap { state.messageStore[$0] }
    }

    private func handleMarkRead(_ args: [String: Any]) async -> [String: Any] {
        let targets = resolveMessages(args)
        guard !targets.isEmpty else { return toolError("No matching messages found for message_keys.") }
        let markAsRead = (args["read"] as? Bool) ?? true
        await state.performAndWait(markAsRead ? .read : .unread, on: targets, quiet: true)
        return toolSuccess([
            "updated": targets.count,
            "read": markAsRead
        ])
    }

    private func handleArchiveMessage(_ args: [String: Any]) async -> [String: Any] {
        let targets = resolveMessages(args)
        guard !targets.isEmpty else { return toolError("No matching messages found for message_keys.") }
        await state.performAndWait(.archive, on: targets, quiet: true)
        return toolSuccess([
            "archived": targets.count
        ])
    }

    private func handleSetLabel(_ args: [String: Any]) async -> [String: Any] {
        let targets = resolveMessages(args)
        guard !targets.isEmpty else { return toolError("No matching messages found for message_keys.") }
        guard let rawLabel = (args["label_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLabel.isEmpty else {
            return toolError("Missing required parameter: label_id")
        }
        let add = (args["add"] as? Bool) ?? true
        let accountID = targets[0].accountID
        let resolvedLabelID = state.labelsByAccount[accountID]?.first(where: {
            $0.id == rawLabel || $0.name.caseInsensitiveCompare(rawLabel) == .orderedSame
        })?.id ?? rawLabel
        await state.performAndWait(.label(resolvedLabelID, add), on: targets, quiet: true)
        return toolSuccess([
            "updated": targets.count,
            "label_id": resolvedLabelID,
            "added": add
        ])
    }
}

/// Stdio-to-HTTP bridge invoked when Mail Lite is launched with `--mcp-stdio`.
/// Allows stdio-based MCP clients (Claude Desktop, Gemini CLI, Cursor, etc.) to
/// talk directly to the running Mail Lite GUI app without any external runtime.
enum MailMCPStdioBridge {
    static func runIfRequested() -> Bool {
        guard CommandLine.arguments.contains("--mcp-stdio") else { return false }
        run()
        return true
    }

    private static func run() {
        let prefs = PreferenceFile().value
        var port = prefs.mcpPort
        var token = prefs.mcpToken.trimmingCharacters(in: .whitespacesAndNewlines)

        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--port"), idx + 1 < args.count, let parsed = Int(args[idx + 1]), (1024...65535).contains(parsed) {
            port = parsed
        }
        if let idx = args.firstIndex(of: "--token"), idx + 1 < args.count {
            token = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let endpoint = URL(string: "http://\(MailMCPServer.loopbackHost):\(port)/mcp") else {
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let stdinHandle = FileHandle.standardInput
        let stdoutHandle = FileHandle.standardOutput
        var buffer = Data()

        while true {
            let chunk = stdinHandle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let message = extractNextMessage(from: &buffer) {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                guard let payload = trimmed.data(using: .utf8) else { continue }
                if let reply = forward(payload: payload, to: endpoint, token: token, session: session) {
                    var line = reply
                    line.append(0x0A)
                    stdoutHandle.write(line)
                }
            }
        }
    }

    private static func extractNextMessage(from buffer: inout Data) -> String? {
        while let first = buffer.first, first == 0x0A || first == 0x0D {
            buffer.removeFirst()
        }
        guard !buffer.isEmpty else { return nil }

        if let prefix = String(data: buffer.prefix(15), encoding: .utf8),
           prefix.lowercased().hasPrefix("content-length:") {
            let sep = Data([13, 10, 13, 10])
            guard let headerEnd = buffer.range(of: sep) else { return nil }
            guard let headerStr = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
            var length: Int? = nil
            for line in headerStr.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                    length = Int(val)
                }
            }
            guard let contentLength = length else {
                buffer.removeSubrange(..<headerEnd.upperBound)
                return nil
            }
            let bodyStart = headerEnd.upperBound
            guard buffer.count >= bodyStart + contentLength else { return nil }
            let bodyData = buffer[bodyStart..<(bodyStart + contentLength)]
            buffer.removeSubrange(..<(bodyStart + contentLength))
            return String(data: bodyData, encoding: .utf8)
        }

        guard let nl = buffer.firstIndex(of: 0x0A) else { return nil }
        let lineData = buffer[..<nl]
        buffer.removeSubrange(...nl)
        return String(data: lineData, encoding: .utf8)
    }

    private static func forward(payload: Data, to endpoint: URL, token: String, session: URLSession) -> Data? {
        let parsed = try? JSONSerialization.jsonObject(with: payload, options: []) as? [String: Any]
        let hasID = parsed?["id"] != nil && !(parsed?["id"] is NSNull)
        let reqID: Any = parsed?["id"] ?? NSNull()

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var statusCode = 0
        var transportError: Error?

        let task = session.dataTask(with: request) { data, response, error in
            responseData = data
            statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            transportError = error
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()

        if !hasID {
            return nil
        }

        if let transportError {
            let err = MailMCPServer.rpcError(
                id: reqID,
                code: -32000,
                message: "Cannot connect to Mail Lite local MCP server (\(transportError.localizedDescription)). Please make sure Mail Lite is running and MCP is enabled in Settings -> MCP."
            )
            return MailMCPServer.jsonBytes(err)
        }

        if statusCode == 202 {
            return nil
        }

        if statusCode == 401 {
            let err = MailMCPServer.rpcError(
                id: reqID,
                code: -32001,
                message: "Unauthorized: MCP access token mismatch. Check Settings -> MCP in Mail Lite."
            )
            return MailMCPServer.jsonBytes(err)
        }

        if let responseData, !responseData.isEmpty,
           let obj = try? JSONSerialization.jsonObject(with: responseData, options: []) {
            return MailMCPServer.jsonBytes(obj)
        }

        let err = MailMCPServer.rpcError(
            id: reqID,
            code: -32603,
            message: "Mail Lite MCP server returned HTTP \(statusCode)."
        )
        return MailMCPServer.jsonBytes(err)
    }
}

