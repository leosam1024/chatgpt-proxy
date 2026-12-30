import SwiftUI

@MainActor
struct CodexTaskList: View {
    let active: [CodexTaskMetric]
    let completed: [CodexTaskMetric]
    let capacity: Int
    @State private var reviewCompleted: Bool?
    @State private var showsInspector = false
    @State private var selectedTurn: CodexTaskMetric.TurnKey?

    // 自动跟随当前任务，但用户主动回看时不因新任务开始而跳走。
    private var showingCompleted: Bool { reviewCompleted ?? (active.isEmpty && !completed.isEmpty) }

    var body: some View {
        let tasks = showingCompleted ? completed : active
        let visible = tasks.prefix(capacity)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                SectionHeading(title: "任务", symbol: "list.bullet.rectangle")
                Picker("任务状态", selection: Binding(get: { showingCompleted }, set: { reviewCompleted = $0 })) {
                    Text("进行中 \(active.count)").tag(false)
                    Text("最近完成 \(completed.count)").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 196)
                    .help("按完成时间排序，不含子任务和中断的任务。")
                Spacer(minLength: 4)
                if showingCompleted {
                    Text("仅主任务 · 最多 \(CodexSnapshot.completedLimit) 条").font(.callout).foregroundStyle(Color.supportingText)
                } else if active.count > capacity {
                    let quiet = active.lazy.filter { $0.quietDuration != nil }.count
                    if quiet > 0 {
                        Label("\(quiet)", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange).fixedSize()
                            .accessibilityLabel("\(quiet) 项无新记录").help("\(quiet) 项任务已连续 3 分钟无新记录")
                    }
                    Button("查看全部") {
                        selectedTurn = nil
                        showsInspector = true
                    }.controlSize(.small).fixedSize()
                } else if !active.isEmpty {
                    let cli = active.lazy.filter(\.isCLI).count
                    Text("桌面 \(active.count - cli) · CLI \(cli)").font(.callout).foregroundStyle(Color.supportingText)
                }
            }.lineLimit(1).padding(.bottom, 6)
            if tasks.isEmpty {
                if showingCompleted {
                    codexEmptyState("暂无已完成任务", detail: "主任务完成后，可在这里回看用量和耗时。")
                } else {
                    codexEmptyState("暂无进行中的任务", detail: "运行 Codex 桌面任务或 CLI 后自动显示。")
                }
            } else {
                ForEach(visible, id: \.turnKey) { task in
                    CodexTaskButton(task: task) {
                        selectedTurn = task.turnKey
                        showsInspector = true
                    }
                    if task.turnKey != visible.last?.turnKey { Divider() }
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 11).settingsSurface()
            .onChange(of: active.isEmpty) { idle in
                if idle && reviewCompleted == false { reviewCompleted = nil }
            }
            .popover(isPresented: $showsInspector, arrowEdge: .trailing) {
                CodexTaskInspector(selectedTurn: $selectedTurn, showingCompleted: showingCompleted)
                    .padding(18).frame(width: 440).background(Color(nsColor: .windowBackgroundColor))
            }
    }
}

struct CodexTaskButton: View {
    let task: CodexTaskMetric
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                CodexTaskSummary(task: task)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 4)
        }.buttonStyle(NavigationRowStyle()).padding(.horizontal, -9)
            .accessibilityHint("查看本轮任务的耗时分布")
    }
}

extension CodexImageContext {
    var label: String { self == .current ? "本轮含图片" : "历史含图片" }
}

extension CodexUpload {
    var title: String {
        switch status {
        case .sending:
            if local { return slow ? "本机发送慢" : "发往本机" }
            return slow ? "疑似上传缓慢" : "疑似上传中"
        case .stalled, .queued: return local ? "本机发送积压" : "发送积压"
        case .shared: return "共享进程有发送活动"
        }
    }

    var detail: String {
        switch status {
        case .sending(let rate):
            if rate >= 1_000_000 { return String(format: "↑ %.1f MB/s", rate / 1_000_000) }
            if rate < 1000 { return String(format: "↑ %.0f B/s", rate) }
            return String(format: "↑ %.0f KB/s", rate / 1000)
        case .stalled(let seconds): return (seconds < 60 ? "\(Int(seconds)) 秒" : codexElapsed(seconds)) + "无进展"
        case .queued: return "等待发送"
        case .shared: return title
        }
    }

    var tint: Color {
        switch status {
        case .stalled: return .red
        case .queued: return .orange
        default: return slow ? .orange : .supportingText
        }
    }

    var explanation: String {
        if status == .shared { return "多个任务或连接同时活动，无法把上行流量归到这项任务。" }
        if local { return "只看到 Codex 发往本机的数据，外网进度未知。" }
        return retransmitting ? "连接出现重传，估算速率已扣除重传量。" : "按 Codex 连接估算，无法区分图片和其他数据。"
    }
}

struct CodexTaskSummary: View {
    let task: CodexTaskMetric
    var expanded = false

    private var waitingImage: CodexImageContext? {
        guard let wait = task.currentWait, let turn = task.turn, task.waitTrace == nil,
              turn.elapsedSeconds - wait.start.timeIntervalSince(turn.startedAt) >= 15 else { return nil }
        return task.imageContext
    }

    private var status: String {
        if let end = task.completedAt {
            if expanded { return "已完成" }
            if Calendar.current.isDateInYesterday(end) { return "昨天 " + end.formatted(date: .omitted, time: .standard) + " 完成" }
            return end.formatted(date: Calendar.current.isDateInToday(end) ? .omitted : .numeric, time: .standard) + " 完成"
        }
        if task.quietDuration != nil && task.phase == .generating { return "上次进展：模型输出" }
        let phase = task.attention?.title ?? (task.turn == nil && task.phase == .waiting ? "等待响应" : task.phase.title)
        guard let start = task.phaseStartedAt, task.phase != .finished else { return phase }
        let duration = task.turn.map { $0.elapsedSeconds - start.timeIntervalSince($0.startedAt) } ?? Date().timeIntervalSince(start)
        if let upload = task.upload, upload.status != .shared { return upload.title + " · 已等 " + codexElapsed(duration) }
        if let trace = task.waitTrace, trace.succeeded {
            return "响应头后等待 · " + codexElapsed(duration - trace.date.timeIntervalSince(start))
        }
        if task.quietDuration != nil { return phase }
        if expanded && start == task.turn?.startedAt { return phase }
        return phase + " · " + codexElapsed(duration)
    }

    var body: some View {
        let title = task.displayTitle
        let quiet = task.quietDuration
        let attention = task.attention != nil || task.warning != nil || quiet != nil
        HStack(spacing: 7) {
            if task.parentID != nil && !expanded {
                Image(systemName: "arrow.turn.down.right").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("子任务")
            }
            if task.phase == .finished {
                Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else if let upload = task.upload, upload.status != .shared {
                Image(systemName: "arrow.up.circle.fill").font(.caption).foregroundStyle(upload.tint)
                    .accessibilityHidden(true)
            } else if attention {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            } else {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                    .frame(width: 11).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).fontWeight(.medium).lineLimit(expanded ? nil : 1)
                        .fixedSize(horizontal: false, vertical: expanded).help(title)
                    Spacer(minLength: 0)
                    Text(status).font(.callout).monospacedDigit().fixedSize().foregroundStyle(task.upload == nil ? Color.supportingText : Color.primary)
                }
                HStack(spacing: 8) {
                    Text([task.isCLI ? "CLI" : "桌面", task.model, task.effort].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1).truncationMode(.middle)
                    if task.fastMode {
                        Image(systemName: "bolt.fill").foregroundStyle(.orange)
                            .accessibilityLabel("Fast 模式").help("Fast 模式")
                    }
                    if let transport = task.transport {
                        let protocolName = transport == .webSocket ? "WebSocket" : "HTTP"
                        Text(verbatim: transport.rawValue)
                            .font(.caption.weight(.semibold)).fixedSize()
                            .foregroundStyle(transport == .webSocket ? Color.accentColor : Color.supportingText)
                            .accessibilityLabel("最近请求使用 " + protocolName)
                            .help("本轮最近记录：Codex 通过 " + protocolName + " 请求服务商")
                    }
                    Spacer(minLength: 0)
                    Group {
                        if task.phase == .finished, let turn = task.turn {
                            if !expanded {
                                Text((turn.requestCount > 0 ? "\(turn.requestCount) 次请求 · " : "") + codexElapsed(turn.elapsedSeconds))
                            }
                        } else if let warning = task.warning {
                            Text(warning).fontWeight(.medium).foregroundStyle(.primary)
                        } else if let upload = task.upload, upload.status != .shared || quiet == nil {
                            if let image = upload.image {
                                Image(systemName: "photo").accessibilityLabel(image.label).help(image.label)
                            }
                            Text(upload.detail).foregroundStyle(.primary).help(upload.explanation)
                        } else if let quiet {
                            Text("无新记录 · " + codexElapsed(quiet)).fontWeight(.medium).foregroundStyle(.primary)
                                .help("连续 3 分钟没有新的任务进展。长时间推理也可能出现这种情况。")
                        } else if let trace = task.waitTrace {
                            Text(trace.status.map { "HTTP \($0)" } ?? "请求失败")
                                .foregroundStyle(trace.succeeded ? Color.supportingText : Color.orange)
                        } else if let image = waitingImage {
                            Label(image.label, systemImage: "photo")
                                .help("只标记会话中的图片，尚不能确认是否正在上传。")
                        } else if task.phase == .generating, let rate = task.outputTokensPerSecond {
                            Text(codexSpeed(rate, estimated: task.speedEstimated) + " tok/s").foregroundStyle(.primary)
                                .help("最近 3 秒的输出速度；≈ 表示包含估算。")
                        } else if !expanded, let average = task.averageTokensPerSecond {
                            Text("均速 " + codexSpeed(average, estimated: false) + " tok/s")
                                .help("当前任务近 10 分钟的平均输出速度")
                        }
                    }.monospacedDigit().fixedSize()
                }.font(.subheadline).foregroundStyle(Color.supportingText)
            }
        }.accessibilityElement(children: .combine)
    }
}
