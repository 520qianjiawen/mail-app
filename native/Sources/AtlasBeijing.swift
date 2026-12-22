import Foundation

/// CRM reporting uses the business day in China, not the computer's zone.
enum AtlasBeijing {
    static let zone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3_600)!
    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = zone
        return value
    }()

    static func shortDate(_ date: Date, includeYear: Bool = true) -> String {
        let fields = calendar.dateComponents([.year, .month, .day], from: date)
        let monthDay = String(format: "%02d/%02d", fields.month ?? 0, fields.day ?? 0)
        return includeYear ? "\(fields.year ?? 0)/\(monthDay)" : monthDay
    }

    static func shortDateTime(_ date: Date) -> String {
        let fields = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(format: "%02d/%02d %02d:%02d", fields.month ?? 0, fields.day ?? 0, fields.hour ?? 0, fields.minute ?? 0)
    }

    static func elapsedRecentText(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "刚刚" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        return "\(hours) 小时前"
    }

    static func day(for date: Date) -> DateInterval {
        calendar.dateInterval(of: .day, for: date)!
    }

    static func includes(_ time: Date, on day: DateInterval, through now: Date) -> Bool {
        time >= day.start && time < day.end && time <= now
    }

    static func isPending(received: Date?, active: Bool, replied: Bool, todayOnly: Bool, now: Date) -> Bool {
        guard active, !replied, let received, received <= now else { return false }
        return !todayOnly || includes(received, on: day(for: now), through: now)
    }

    static func isRecentUnreplied(received: Date?, active: Bool, replied: Bool, now: Date, window: TimeInterval = 86_400) -> Bool {
        guard active, !replied, let received else { return false }
        return received >= now.addingTimeInterval(-window) && received <= now.addingTimeInterval(300)
    }

    private static let automatedSenderPattern = #"(?i)(?:^|[\s<"'])(?:no[._-]?reply|mailer[._-]?daemon|postmaster|dmarc(?:[._-]?report)?|bounce(?:s)?)(?:[._-][a-z0-9-]+)*@"#
    private static let automatedSubjectPattern = #"(?i)^(?:\s*\[preview\]\s*)?report domain:|undelivered mail returned to sender"#

    /// Excludes bounces, DMARC reports, auto-replies, and system/newsletter notices
    /// when counting newly received unreplied inbox emails.
    static func isAutomatedNoise(subject: String, from: String, sender: String) -> Bool {
        let addrText = from + " " + sender
        if addrText.range(of: automatedSenderPattern, options: .regularExpression) != nil { return true }
        if subject.range(of: automatedSubjectPattern, options: .regularExpression) != nil { return true }
        return AtlasHistoryIntake.contains(AtlasHistoryIntake.excluded, subject + " " + sender)
    }

    static func isReplyTimestamp(_ sentDate: Date?, after received: Date) -> Bool {
        guard let sentDate else { return false }
        return sentDate >= received.addingTimeInterval(-60)
    }
}
