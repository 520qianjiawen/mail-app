import Foundation

extension AtlasWorkspace {
    func reconcileQuoteReceipts(_ receipts: [AtlasQuoteReceipt]) {
        guard !receipts.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            while busy {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            }
            let pending = receipts.filter { receipt in
                !self.loaded || self.data.quotes.contains { quote in
                    quote.id == receipt.attachment.quoteID && quote.sentAt == nil &&
                    (try? quote.revision()) == receipt.attachment.revision
                }
            }.sorted { $0.sentAt < $1.sentAt }
            guard !pending.isEmpty else { return }
            change { data in
                for receipt in pending { try data.acknowledgeQuote(receipt) }
            }
        }
    }
}
