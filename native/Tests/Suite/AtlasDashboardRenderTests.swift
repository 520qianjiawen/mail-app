import AppKit
import SwiftUI
import Foundation
import Vision

@MainActor
func runAtlasDashboardRenderTests(_ check: (Bool, String) -> Void) async {
    let mail = AppState(fixture: true)
    let directory = mail.preferences.directory
    let workspace = AtlasWorkspace(directory: directory)
    let buyer = AtlasInquiry(company: "Northwind Recycling Ltd.", name: "Casey Buyer", email: "casey@example.test",
                             country: "France", website: "https://buyer.example.test", title: "PET recycling line", source: "energycle.com",
                             countryIsEstimated: true, jobTitle: "Plant manager", phone: "+33 555 0100")
    let repeatBuyer = AtlasInquiry(name: "Casey Buyer", email: "CASEY@example.test", title: "Second project", source: "rumtoo.com")
    let missing = AtlasInquiry(title: "Manual inquiry without contact details", source: AtlasIntake.direct)
    let link = AtlasLink(key: "fixture-a", account: "fixture-work", stableID: "fixture-1",
                         inquiry: buyer.id, source: buyer.source, url: "", subject: buyer.title, date: buyer.created)
    let store = AtlasStore(url: directory.appendingPathComponent("crm.sqlite"))
    do {
        _ = try await store.write { data in
            data.configuration.setIncluded(true, accountID: "fixture-work")
            data.configuration.setIncluded(true, accountID: "fixture-personal")
            try data.save(buyer, link: link, existingOnly: false)
            try data.save(repeatBuyer, link: nil, existingOnly: false)
            try data.save(missing, link: nil, existingOnly: false)
            // Enough records to exercise contact rows with a vertical scroll gutter.
            for number in 0..<52 {
                let sample = AtlasInquiry(company: "Example Materials \(number)", name: "Contact \(number)", email: "sample\(number)@example.test",
                                          title: "Wash line inquiry", created: buyer.created.addingTimeInterval(-Double(number + 2) * 86_400))
                try data.save(sample, link: nil, existingOnly: false)
            }
            data.followups.append(.init(inquiry: buyer.id, title: "Confirm material dimensions"))
            var sent = AtlasQuote(inquiry: buyer.id)
            sent.buyer = buyer.company; sent.seller = "Sample Manufacturer"; sent.sentAt = Date()
            sent.lines = [.init(equipment: "PET Recycling Line", quantity: 1, unitPrice: 1250)]
            data.quotes.append(sent)
        }
    } catch {
        check(false, "native dashboard fixture could not load")
        return
    }
    workspace.reload()
    for _ in 0..<100 where workspace.busy {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    check(workspace.loaded && workspace.data.inquiries.count == 55 && workspace.data.links.count == 1, "native render uses fixture data only")
    for page in AtlasWorkspace.Page.allCases {
        workspace.page = page
        for width: CGFloat in (page == .contacts ? [960, 1320, 1645] : [960, 1320]) {
            let frame = CGSize(width: width, height: 750)
            let view = AtlasDashboard(crm: workspace, mail: mail)
                .frame(width: frame.width, height: frame.height)
                .environment(\.colorScheme, width == 960 ? .dark : .light)
            let host = NSHostingView(rootView: view)
            let rect = NSRect(origin: .zero, size: frame)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = rect
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in: rect)
            if let bitmap { host.cacheDisplay(in: rect, to: bitmap) }
            check(bitmap != nil, "native dashboard renders \(page.rawValue) at \(Int(width)) pt")
            if let bitmap, let dir = ProcessInfo.processInfo.environment["ATLAS_TEST_SCREENSHOT_DIR"],
               let bytes = bitmap.representation(using: .png, properties: [:]) {
                let names: [AtlasWorkspace.Page: String] = [.inquiries: "inquiries", .contacts: "contacts", .followups: "followups", .quotes: "quotes", .statistics: "statistics"]
                let url = URL(fileURLWithPath: dir).appendingPathComponent("crm-\(names[page] ?? "page")-\(Int(width)).png")
                try? bytes.write(to: url)
            }
            if page == .contacts && width == 1320, let cgImage = bitmap?.cgImage {
                let recognition = VNRecognizeTextRequest()
                recognition.recognitionLanguages = ["en-US", "zh-Hans"]
                try? VNImageRequestHandler(cgImage: cgImage).perform([recognition])
                let rendered = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                check(rendered.contains("Casey Buyer") && rendered.contains("Northwind Recycling"),
                      "customer page visibly renders the named buyer and company in the native app")
            }
            window.contentView = nil
            window.close()
        }
    }
    try? FileManager.default.removeItem(at: directory)
}
