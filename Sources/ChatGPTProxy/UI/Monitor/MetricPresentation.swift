import SwiftUI

func codexTokenCount(_ value: Int, precise: Bool = false) -> String {
    guard value >= 1_000 else { return String(value) }
    let (unit, suffix) = value >= 1_000_000_000 ? (1e9, "B") : value >= 1_000_000 ? (1e6, "M") : (1e3, "K")
    let number = Double(value) / unit
    let decimals = precise || number < 10 ? 2 : number < 100 ? 1 : 0
    return String(format: "%.*f", decimals, number) + suffix
}

func codexConfidence(_ count: Int) -> String {
    if count == 0 { return "暂无实测样本" }
    if count < 3 { return "\(count) 次 · 样本不足" }
    if count < 10 { return "\(count) 次 · 有限参考" }
    return "\(count) 次 · 较充分"
}

func codexElapsed(_ seconds: Double) -> String {
    let value = max(0, seconds)
    if value > 0 && value < 0.1 { return "<0.1 秒" }
    if value < 59.95 { return String(format: "%.1f 秒", value) }
    let whole = Int(value.rounded())
    if whole < 3600 { return "\(whole / 60) 分 \(whole % 60) 秒" }
    return "\(whole / 3600) 时 \(whole / 60 % 60) 分"
}

func codexEmptyState(_ title: String, detail: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
        Text(title).font(.callout.weight(.medium))
        Text(detail).font(.caption).foregroundStyle(Color.supportingText)
    }.padding(.vertical, 8)
}

func codexSpeed(_ value: Double?, estimated: Bool) -> String {
    guard let value else { return "—" }
    return (estimated ? "≈" : "") + String(format: "%.0f", value)
}
