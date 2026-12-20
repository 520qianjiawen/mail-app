import Foundation
import UserNotifications

@MainActor
final class AtlasReminders {
    private static let prefix = "atlas-crm-"
    private var reconcile: Task<Void, Never>?
    private struct Target {
        var id: String
        var date: Date
        var title: String
    }

    func update(_ data: AtlasData, enabled: Bool, fixture: Bool) {
        guard !fixture, Bundle.main.bundleURL.pathExtension == "app" else { return }
        reconcile?.cancel()
        reconcile = Task {
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(Self.prefix) }
            let auth = await center.notificationSettings().authorizationStatus
            guard !Task.isCancelled else { return }
            let allowed = enabled && [.authorized, .provisional, .ephemeral].contains(auth)
            let now = Date()
            let tasks = data.followups.compactMap { task -> Target? in
                guard allowed, !task.done, task.due > now, data.inquiry(task.inquiry)?.active == true else { return nil }
                return Target(id: Self.prefix + "followup-" + task.id.uuidString, date: task.due, title: "Atlas CRM：跟进提醒")
            }
            let quotes = data.quotes.compactMap { quote -> Target? in
                guard allowed, let sent = quote.sentAt, quote.response == nil, data.inquiry(quote.inquiry)?.active == true,
                      let due = Calendar.current.date(byAdding: .day, value: -7, to: quote.expires), due > now, due > sent
                else { return nil }
                return Target(id: Self.prefix + "quote-" + quote.id.uuidString, date: due, title: "Atlas CRM：报价即将到期")
            }
            let desired = Array((tasks + quotes).sorted { $0.date < $1.date }.prefix(24))
            let wanted = Set(desired.map(\.id))
            center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { !wanted.contains($0) })
            for item in desired where !Task.isCancelled {
                let rounded = Date(timeIntervalSince1970: ceil(item.date.timeIntervalSince1970))
                if pending.contains(where: { $0.identifier == item.id && ($0.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() == rounded }) { continue }
                let content = UNMutableNotificationContent()
                content.title = item.title
                content.body = "打开 App 查看。"
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                var components = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: rounded)
                components.calendar = calendar; components.timeZone = calendar.timeZone
                let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
                try? await center.add(.init(identifier: item.id, content: content, trigger: trigger))
            }
        }
    }
}
