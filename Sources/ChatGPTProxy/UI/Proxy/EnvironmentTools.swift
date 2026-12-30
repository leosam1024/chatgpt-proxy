import SwiftUI

extension ContentView {
    var environmentTools: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeading(title: "Codex 环境变量", symbol: "terminal")
                Spacer(minLength: 8)
                Toggle("自动同步", isOn: $model.preferences.autoSyncCodexEnvironment)
                    .font(.callout).toggleStyle(.switch).controlSize(.small)
                    .disabled(model.settingsStorageError != nil || model.isUpdatingCodexEnvironment)
                    .help("代理和跳过规则变更后自动写入 .env，重启 ChatGPT 或 CLI 后生效。")
            }
            HStack(spacing: 8) {
                Text(model.displayCodexEnvironmentPath).font(.callout).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(model.displayCodexEnvironmentPath)
                Spacer(minLength: 0)
                Button {
                    do {
                        let file = try codexHomeURL().appendingPathComponent(".env")
                        guard FileManager.default.fileExists(atPath: file.path) else {
                            model.showError("尚未创建 .env，请先点击「创建 / 更新」。")
                            return
                        }
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    } catch { model.showError(error.localizedDescription) }
                } label: {
                    Image(systemName: "folder")
                }.accessibilityLabel("在 Finder 显示 .env").help("在 Finder 显示 .env")
                Button(model.isUpdatingCodexEnvironment ? "更新中…" : "创建 / 更新") {
                    Task { await model.createOrUpdateCodexEnvironment() }
                }.disabled(model.isBusy).help("保留非代理配置，修改前自动备份。")
            }
            Text(model.environmentSyncStatus.isEmpty ? "仅同步代理变量，自动备份；重启 ChatGPT 或 CLI 后生效。" : model.environmentSyncStatus)
                .font(.callout).foregroundStyle(model.environmentSyncFailed ? Color.red : Color.supportingText)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .topLeading).settingsSurface()
    }

}
