import Foundation

extension CodexSnapshot {
    func currentQuotas(provider: ProviderEndpoint?, now: Date = Date()) -> [CodexQuotaMetric] {
        let name = provider?.name ?? "openai"
        return quotas.filter { $0.provider == name }.activeWindows(at: now)
    }

    func quotaSummary(provider: ProviderEndpoint?, login: LoginQuotaReading, now: Date = Date()) -> String? {
        let local = currentQuotas(provider: provider, now: now)
        let choices = local.isEmpty ? login.windows.activeWindows(at: now) : local
        guard let window = choices.max(by: { $0.usedPercent < $1.usedPercent }) else {
            return login.windows.isEmpty ? nil : "账号额度已到重置时间 · 等待更新"
        }
        let source = local.isEmpty ? (login.failed ? "账号上次" : "登录账号") : "当前服务"
        let amount = String(format: "%.0f%%", 100 - window.usedPercent)
        let reset = window.resetsAt.map { " · " + $0.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) + " 重置" } ?? ""
        return "\(source) · \(window.name)剩余 \(amount)" + reset
    }

    func menuTitle(mode: String, activity: TaskActivitySnapshot, provider: ProviderEndpoint?) -> String {
        guard activity.wakeState == .active else { return "" }
        switch mode {
        case "tasks": return " \(activity.activeCount)"
        case "speed":
            guard let speed = outputTokensPerSecond, speed > 0 else { return "" }
            return " " + (speedEstimated ? "≈" : "") + String(format: "%.0f t/s", speed)
        case "quota":
            guard let used = currentQuotas(provider: provider).map(\.usedPercent).max() else { return "" }
            return String(format: " %.0f%%", max(0, 100 - used))
        default: return ""
        }
    }
}
