import SwiftUI

struct ProxyConsistencyView: View {
    let model: ProxyModel
    @State private var rows: [ConsistencyRow] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("配置检查").font(.headline)
                Spacer()
                Button("刷新") { rows = model.consistencyRows() }
            }
            Divider()
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.id).fontWeight(row.id == "保存配置" ? .semibold : .regular)
                    Spacer(minLength: 8)
                    if row.id != "保存配置" && row.detail != "未运行" {
                        let matches = row.detail == "一致"
                        Image(systemName: matches ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(matches ? .green : .orange).accessibilityHidden(true)
                    }
                    Text(row.detail).multilineTextAlignment(.trailing).textSelection(.enabled)
                }.font(.callout)
            }
            Divider()
            Text("只对照已保存的配置、Codex .env 和运行参数，不检测实际流量。")
                .font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 418)
        .onAppear { rows = model.consistencyRows() }
    }
}
