import SwiftUI

struct ExitIPView: View {
    @ObservedObject var model: ProxyModel
    @State private var manualQuery = false

    var body: some View {
        let report = model.exitIPReport
        let checking = model.isCheckingExitIP
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("出口 IP 对比").font(.headline)
                Spacer()
                if checking {
                    ProgressView().controlSize(.small)
                    Text("查询中…")
                } else if let report {
                    Text(report.summary).fontWeight(.medium)
                    Text(report.date.formatted(date: Calendar.current.isDateInToday(report.date) ? .omitted : .abbreviated, time: .standard))
                        .monospacedDigit().foregroundStyle(Color.supportingText)
                }
            }
            Divider()
            resultRow("直连", report?.direct, beforeQuery: "不使用本页设置的 HTTP 代理")
            Divider()
            resultRow("代理", report?.proxy, beforeQuery: model.installerProxyConfiguration.map(proxyEndpoint(for:)) ?? "代理设置无效")
            Divider()
            HStack {
                Label(model.preferences.serviceCheckMinutes == .manual ? "仅手动查询" : "随服务检测 · \(model.preferences.serviceCheckMinutes.title)",
                      systemImage: model.preferences.serviceCheckMinutes == .manual ? "hand.tap" : "clock")
                    .font(.callout).foregroundStyle(Color.supportingText)
                Spacer()
                Button(report == nil ? "立即查询" : "重新查询") { manualQuery = true }
                    .disabled(checking || model.installerProxyConfiguration == nil)
                    .buttonStyle(.borderedProminent)
            }
            Text("查询服务会看到相应的公网 IP。先查 IPinfo，失败再试 IP.SB、ipify。直连仍可能经过 VPN 或 TUN。")
                .font(.callout).foregroundStyle(Color.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 398, alignment: .leading)
        .task(id: manualQuery) {
            guard manualQuery else { return }
            await model.checkExitIP()
            manualQuery = false
        }
    }

    private func resultRow(_ title: String, _ result: ExitIPResult?, beforeQuery: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).fontWeight(.medium)
            if case let .success(ip, source) = result {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(verbatim: ip.address).monospacedDigit().textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        CopyAddressButton(value: ip.address, label: "复制\(title)出口 IP")
                    }
                    HStack {
                        Text(ip.location.isEmpty ? "地区未知" : ip.location)
                            .lineLimit(1).help(ip.location)
                        Spacer(minLength: 4)
                        Text(source).fixedSize()
                    }.font(.callout).foregroundStyle(Color.supportingText)
                }
            } else if case let .failure(message) = result {
                Text("查询失败 · " + message).foregroundStyle(Color.supportingText)
                    .lineLimit(2).help(message)
            } else {
                Text(model.isCheckingExitIP ? "查询中…" : beforeQuery).foregroundStyle(Color.supportingText)
                    .lineLimit(1).truncationMode(.middle).help(beforeQuery)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }
}
