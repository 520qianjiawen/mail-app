import AppKit
import UserNotifications

/// macOS notifications and Dock badge. Nothing is scheduled while the user has
/// notifications disabled, and no message body ever leaves the process.
@MainActor final class Notifier {
    nonisolated static let messageKeyUserInfoKey = "mailLiteMessageKey"
    private var available: Bool { Bundle.main.bundleIdentifier != nil }
    private var authorized = false

    func requestAuthorization() async -> Bool {
        guard available else { return false }
        do {
            authorized = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            return authorized
        } catch { return false }
    }

    func checkAuthorization() async -> Bool {
        guard available else { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            authorized = true
            return true
        case .notDetermined:
            return await requestAuthorization()
        default:
            authorized = false
            return false
        }
    }

    func notifyNewMessages(_ messages: [MailMessage], accounts: [MailAccount], sound: Bool) {
        guard available, !messages.isEmpty else { return }
        let names = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let items = Array(messages)
        Task { @MainActor [weak self] in
            guard let self, await self.checkAuthorization() else { return }
            let center = UNUserNotificationCenter.current()
            for message in items.prefix(3) {
                let content = UNMutableNotificationContent()
                content.title = message.sender.isEmpty ? (names[message.accountID] ?? "新邮件") : message.sender
                content.subtitle = message.subject
                content.body = message.preview.isEmpty ? (names[message.accountID] ?? "") : message.preview
                content.userInfo = [Self.messageKeyUserInfoKey: message.key]
                if sound { content.sound = .default }
                let request = UNNotificationRequest(identifier: "mail-\(message.key)", content: content, trigger: nil)
                try? await center.add(request)
            }
            if items.count > 3 {
                let content = UNMutableNotificationContent()
                content.title = "还有 \(items.count - 3) 封新邮件"
                content.body = "打开 Atlas Mail 查看所有收件箱"
                try? await center.add(UNNotificationRequest(identifier: "mail-more-\(UUID().uuidString)", content: content, trigger: nil))
            }
        }
    }

    func sendTestNotification(sound: Bool) async -> Bool {
        guard await checkAuthorization() else { return false }
        let content = UNMutableNotificationContent()
        content.title = "Atlas Mail 通知已就绪"
        content.body = "收到新邮件时将在此显示提醒。"
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: "mail-test-\(UUID().uuidString)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
        return true
    }

    func setBadge(_ count: Int, enabled: Bool) {
        guard let app = NSApp else { return }
        app.dockTile.badgeLabel = enabled && count > 0 ? (count > 999 ? "999+" : "\(count)") : nil
        app.dockTile.display()
    }
}
