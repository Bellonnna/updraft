import Foundation

/// Realtime connections per provider per day. Gemini's free tier allows 20 a day, counted from Pacific midnight
/// (16:00 in China), and the service gives no way to ask how many are left, so we count our own.
public enum ConnectionUsage {
    public static let key = "connectionUsage"
    public static let changed = Notification.Name("dev.updraft.connectionUsageChanged")

    public static func family(_ providerID: String) -> String {
        providerID.hasPrefix("gemini") ? "gemini" : providerID
    }

    /// Published free-tier daily limits we know of.
    public static func limit(_ providerID: String) -> Int? { family(providerID) == "gemini" ? 20 : nil }

    public static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "America/Los_Angeles")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    public static func count(_ providerID: String, on date: Date = Date(), defaults: UserDefaults = .standard) -> Int {
        let all = defaults.dictionary(forKey: key) as? [String: [String: Int]] ?? [:]
        return all[family(providerID)]?[day(date)] ?? 0
    }

    @discardableResult
    public static func record(_ providerID: String, on date: Date = Date(), defaults: UserDefaults = .standard) -> Int {
        var all = defaults.dictionary(forKey: key) as? [String: [String: Int]] ?? [:]
        let today = day(date)
        var days = (all[family(providerID)] ?? [:]).filter { $0.key == today }   // only today is kept
        days[today, default: 0] += 1
        all[family(providerID)] = days
        defaults.set(all, forKey: key)
        NotificationCenter.default.post(name: changed, object: nil)
        return days[today] ?? 0
    }

    /// "今天 3/20 次" for the menu, nil for providers without a known limit.
    public static func summary(_ providerID: String) -> String? {
        guard let limit = limit(providerID) else { return nil }
        return "今天 \(count(providerID))/\(limit) 次"
    }

    /// A connect error in words the user can act on (rate limits especially), else the error itself.
    public static func describe(_ error: Error) -> String {
        let text = "\(error) \(error.localizedDescription)"
        guard text.contains("rate_limit") || text.contains("Rate limit") || text.contains("RESOURCE_EXHAUSTED") else {
            return "连不上模型：\(error.localizedDescription)"
        }
        var line = "今天的免费额度用完了"
        if let r = text.range(of: #"limit: (\d+) requests per day"#, options: .regularExpression) {
            let n = text[r].split(separator: " ")[1]
            line += "（每天 \(n) 次连接）"
        }
        if let r = text.range(of: #"retry in ((\d+h)?(\d+m)?(\d+(\.\d+)?s)?)"#, options: .regularExpression) {
            line += "，\(humanize(String(text[r].dropFirst("retry in ".count))))后恢复"
        }
        return line + "。可以在设置里换一个模型（比如 ChatGPT 订阅）先用着。"
    }

    /// "5h2m16s" → "约 5 小时 2 分钟"
    public static func humanize(_ s: String) -> String {
        func part(_ unit: Character) -> Int? {
            guard let r = s.range(of: #"(\d+)"# + String(unit), options: .regularExpression) else { return nil }
            return Int(s[r].dropLast())
        }
        let h = part("h") ?? 0, m = part("m") ?? 0
        if h > 0 { return "约 \(h) 小时\(m > 0 ? " \(m) 分钟" : "")" }
        if m > 0 { return "约 \(m) 分钟" }
        return "不到 1 分钟"
    }
}
