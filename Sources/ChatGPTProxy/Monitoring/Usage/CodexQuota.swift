import Foundation

struct CodexQuotaMetric: Identifiable, Equatable {
    let id: String
    let usedPercent: Double
    let minutes: Int?
    let resetsAt: Date?
    let observedAt: Date
    let provider: String
    let planType: String?

    init?(key: String, usedPercent: Double, minutes: Double?, resetsAt: Date?, observedAt: Date, provider: String, planType: String?) {
        guard (0...100).contains(usedPercent) else { return nil }
        if let resetsAt, !(.distantPast ... Date.distantFuture).contains(resetsAt) { return nil }
        self.id = provider + ":" + key
        self.usedPercent = usedPercent
        self.minutes = minutes.flatMap { $0 >= 1 && $0 < 10_000_000 ? Int($0) : nil }
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.provider = provider
        self.planType = planType
    }

    var startsAt: Date? {
        guard let resetsAt, let minutes else { return nil }
        return resetsAt.addingTimeInterval(-Double(minutes) * 60)
    }

    func periodText(timeZone: TimeZone = .autoupdatingCurrent) -> String? {
        guard let resetsAt else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var format = Date.FormatStyle(locale: Locale(identifier: "zh_CN"), calendar: calendar, timeZone: timeZone)
            .month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        guard let startsAt else { return "重置于 " + resetsAt.formatted(format) }
        if !calendar.isDate(startsAt, equalTo: resetsAt, toGranularity: .year) { format = format.year() }
        return startsAt.formatted(format) + " → " + resetsAt.formatted(format)
    }

    var name: String {
        guard let minutes else { return "使用额度" }
        if minutes % 1440 == 0 { return "\(minutes / 1440) 天额度" }
        if minutes % 60 == 0 { return "\(minutes / 60) 小时额度" }
        return "\(minutes) 分钟额度"
    }

    // 与 Codex CLI /status 的套餐名称一致，不根据窗口数量推断会员档位。
    var planName: String? {
        switch planType?.lowercased() {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "prolite": return "Pro 100"
        case "pro": return "Pro 200"
        case "promax": return "Pro 500"
        case "team", "self_serve_business_usage_based": return "Business"
        case "self_serve_business_prolite": return "Business Premium"
        case "business", "enterprise", "ent26", "enterprise_cbp_usage_based": return "Enterprise"
        case "enterprise_cbp_automation": return "Enterprise (Automation)"
        case "edu": return "Edu"
        case "edu_plus": return "Edu Plus"
        case "edu_pro": return "Edu Pro"
        default: return nil
        }
    }
}

extension Array where Element == CodexQuotaMetric {
    func activeWindows(at now: Date) -> Self {
        filter { ($0.resetsAt ?? .distantFuture) > now }
            .sorted { ($0.minutes ?? .max) < ($1.minutes ?? .max) }
    }
}
