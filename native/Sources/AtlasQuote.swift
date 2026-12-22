import Foundation
import CryptoKit

struct AtlasQuote: Identifiable, Codable, Sendable {
    struct Line: Identifiable, Codable, Sendable {
        var id = UUID()
        var equipment = "", specification = ""
        var quantity = 1
        var unitPrice: Decimal = 0
    }
    var id = UUID()
    var inquiry: UUID
    var number = "Q-" + String(UUID().uuidString.prefix(8)).uppercased()
    var version = 1
    var buyer = "", seller = "", currency = "USD", tradeTerm = "FOB", port = ""
    var delivery = "", payment = "", warranty = "", notes = ""
    var expires = AtlasBeijing.calendar.date(byAdding: .day, value: 30, to: Date()) ?? Date()
    var lines = [Line()]
    var sentAt: Date?
    var response: Response?
    var receipt: AtlasQuoteReceipt?
    enum Response: String, Codable, CaseIterable, Sendable {
        case accepted = "已接受", rejected = "已拒绝"
    }
    static let currencies = ["USD","EUR","CNY","JPY","KRW","GBP","CAD","AUD","CHF","KWD"]
    var precision: Int { ["JPY","KRW"].contains(currency) ? 0 : currency == "KWD" ? 3 : 2 }
    func subtotal(_ line: Line) -> Decimal {
        var exact = line.unitPrice * Decimal(line.quantity), rounded: Decimal = 0
        NSDecimalRound(&rounded, &exact, precision, .plain)
        return rounded
    }
    var total: Decimal { lines.reduce(0) { $0 + subtotal($1) } }
    func formatted(_ amount: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = precision
        formatter.maximumFractionDigits = precision
        return "\(currency) \(formatter.string(from: amount as NSDecimalNumber) ?? "\(amount)")"
    }
    var ready: Bool {
        let terms = [buyer,seller,tradeTerm,delivery,payment]
        return number.range(of: "^Q-[A-F0-9]{8}$", options: .regularExpression) != nil && version > 0 &&
            terms.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } &&
            lines.allSatisfy { !$0.equipment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } && total > 0
    }
    var dueSoon: Bool {
        let calendar = AtlasBeijing.calendar
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: Date()), to: calendar.startOfDay(for: expires)).day ?? -1
        return sentAt != nil && response == nil && (0...7).contains(days)
    }
    var pdfName: String { "\(number)-V\(version).pdf" }
    func revision() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return AtlasQuoteAttachment.digest(try encoder.encode(self))
    }
    var status: String { response?.rawValue ?? (sentAt == nil ? "草稿" : "已发送") }
}

extension AtlasData {
    mutating func saveQuote(_ quote: AtlasQuote) throws {
        guard inquiry(quote.inquiry) != nil, quote.sentAt == nil, quote.response == nil, quote.version > 0,
              quote.receipt == nil, AtlasQuote.currencies.contains(quote.currency), !quote.lines.isEmpty, quote.lines.count <= 250,
              quote.lines.allSatisfy({ (1...100000).contains($0.quantity) && !$0.unitPrice.isNaN && $0.unitPrice >= 0 && $0.unitPrice < Decimal(1_000_000_000_000 as Int64) && $0.equipment.utf16.count <= 1000 && $0.specification.utf16.count <= 12_000 }) else { throw AtlasError.invalid }
        if let index = quotes.firstIndex(where: { $0.id == quote.id }) {
            let old = quotes[index]
            guard old.sentAt == nil, old.number == quote.number, old.version == quote.version, old.inquiry == quote.inquiry else { throw AtlasError.invalid }
            quotes[index] = quote
        } else {
            let prior = quotes.filter { $0.number == quote.number }
            guard prior.allSatisfy({ $0.inquiry == quote.inquiry }),
                  quote.version == (prior.map(\.version).max() ?? 0) + 1 else { throw AtlasError.invalid }
            quotes.append(quote)
            history.append(.init(inquiry: quote.inquiry, text: "创建报价草稿 \(quote.number) V\(quote.version)"))
        }
    }

    @discardableResult mutating func acknowledgeQuote(_ receipt: AtlasQuoteReceipt) throws -> Bool {
        guard let i = quotes.firstIndex(where: { $0.id == receipt.attachment.quoteID }),
              quotes[i].sentAt == nil, quotes[i].ready, try quotes[i].revision() == receipt.attachment.revision,
              let j = inquiries.firstIndex(where: { $0.id == quotes[i].inquiry }) else { return false }
        quotes[i].sentAt = receipt.sentAt
        quotes[i].receipt = receipt
        history.append(.init(inquiry: quotes[i].inquiry, text: "Atlas Mail 已发送 \(quotes[i].number) V\(quotes[i].version)"))
        if inquiries[j].active && inquiries[j].stage != .negotiation { inquiries[j].stage = .quoted }
        return true
    }
    mutating func markQuoteSentExternally(_ id: UUID, at date: Date) throws {
        guard let i = quotes.firstIndex(where: { $0.id == id }), quotes[i].ready,
              let j = inquiries.firstIndex(where: { $0.id == quotes[i].inquiry }) else { throw AtlasError.invalid }
        // Idempotent; drafts, previews and PDF exports never call this method.
        guard quotes[i].sentAt == nil else { return }
        quotes[i].sentAt = date
        history.append(.init(inquiry: quotes[i].inquiry, text: "人工确认外部发送 \(quotes[i].number) V\(quotes[i].version)"))
        if inquiries[j].active && inquiries[j].stage != .negotiation {
            inquiries[j].stage = .quoted
        }
    }

    mutating func setQuoteResponse(_ id: UUID, response: AtlasQuote.Response) throws {
        guard let i = quotes.firstIndex(where: { $0.id == id }), quotes[i].sentAt != nil else { throw AtlasError.invalid }
        guard quotes[i].response != response else { return }
        quotes[i].response = response
        history.append(.init(inquiry: quotes[i].inquiry, text: "\(quotes[i].number) V\(quotes[i].version) \(response.rawValue)"))
    }
}

struct AtlasQuoteAttachment: Codable, Equatable, Sendable {
    let quoteID: UUID
    let revision: String
    let pdfDigest: String
    let filename: String
    let recipient: String

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    func matches(filename: String, data: Data) -> Bool {
        filename == self.filename && Self.digest(data) == pdfDigest
    }
    func matchesEnvelope(_ to: String, cc: String, bcc: String, replyByID: Bool) -> Bool {
        !replyByID && MailAddresses.validated(to)?.map({ $0.lowercased() }) == [recipient.lowercased()] &&
        MailAddresses.validated(cc) == [] && MailAddresses.validated(bcc) == []
    }
}

struct AtlasQuoteReceipt: Codable, Equatable, Sendable {
    let attachment: AtlasQuoteAttachment
    let outboxID: String
    let accountID: String
    let messageID: String
    let sentAt: Date
}

extension Notification.Name {
    static let atlasQuoteAcknowledged = Notification.Name("MailLite.AtlasQuoteAcknowledged")
}
