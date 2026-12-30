import SwiftUI

@MainActor
struct CodexTaskInspector: View {
    @Binding var selectedTurn: CodexTaskMetric.TurnKey?
    let showingCompleted: Bool
    @ObservedObject private var monitor = TaskActivityMonitor.shared
    @State private var showsWaits = false

    var body: some View {
        let active = monitor.metrics.activeTasks
        let recent = monitor.metrics.recentCompleted
        let tasks = showingCompleted ? recent : active
        let listTitle = showingCompleted ? "最近完成" : "进行中任务"
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeading(title: selectedTurn == nil ? listTitle : "任务详情", symbol: selectedTurn == nil ? "list.bullet.rectangle" : "timer")
                Spacer()
                if selectedTurn != nil && tasks.contains(where: { $0.turnKey != selectedTurn }) {
                    Button(listTitle) { selectedTurn = nil }.controlSize(.small)
                }
            }
            if let selectedTurn {
                // 只跟随选中的轮次：即使同一会话开始下一轮，也继续显示刚完成的详情。
                if let task = active.first(where: { $0.turnKey == selectedTurn }) ?? recent.first(where: { $0.turnKey == selectedTurn }) {
                    taskDetails(task)
                } else {
                    codexEmptyState("该任务已不在列表中", detail: "仅保留最近完成的 \(CodexSnapshot.completedLimit) 个主任务。")
                }
            } else if tasks.isEmpty {
                Text("暂无可观察任务").foregroundStyle(Color.supportingText)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(tasks, id: \.turnKey) { task in
                            CodexTaskButton(task: task) { selectedTurn = task.turnKey }
                            if task.turnKey != tasks.last?.turnKey { Divider() }
                        }
                    }.padding(.horizontal, 9)
                }.frame(height: min(320, CGFloat(tasks.count) * 43))
            }
        }.onChange(of: selectedTurn) { _ in showsWaits = false }
    }

    @ViewBuilder
    private func taskDetails(_ task: CodexTaskMetric) -> some View {
        CodexTaskSummary(task: task, expanded: true)
        if let end = task.completedAt, let turn = task.turn {
            let date: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(turn.startedAt) ? .omitted : .numeric
            let sameDay = Calendar.current.isDate(turn.startedAt, inSameDayAs: end)
            VStack(alignment: .leading, spacing: 5) {
                Text(turn.startedAt.formatted(date: date, time: .standard) + " → " + end.formatted(date: sameDay ? .omitted : .numeric, time: .standard))
                if turn.requestCount > 0 {
                    Text("输入 \(turn.inputTokens) · 输出 \(turn.outputTokens) token")
                        .help("仅统计本轮主任务的用量，不含子任务。")
                }
            }.font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
        } else {
            let latest = task.firstOutputWaitSeconds.map(codexElapsed)
            let repeated = task.turn.map { $0.requestCount <= 1 && latest == codexElapsed($0.initialWaitSeconds) } ?? false
            if task.averageTokensPerSecond != nil || (latest != nil && !repeated) {
                HStack(spacing: 5) {
                    if let average = task.averageTokensPerSecond {
                        Text("10 分钟均速 " + codexSpeed(average, estimated: false) + " tok/s")
                            .help(codexConfidence(task.averageSampleCount) + "，按响应时长加权。")
                        if let ratio = task.slowdownRatio, ratio < 0.8 {
                            Image(systemName: "arrow.down.right").foregroundStyle(ratio < 0.5 ? Color.red : Color.orange)
                                .accessibilityLabel("上次响应变慢")
                                .help("上次响应速度为同服务商、同模型前 \(task.baselineSampleCount) 个样本均速的 \(Int((ratio * 100).rounded()))%。")
                        }
                    }
                    Spacer()
                    if let latest, !repeated {
                        Text("最近首条输出 " + latest)
                            .help("最近一次观察到首条模型输出的等待时间，不是网络首字节延迟。")
                    }
                }.font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
            }
        }
        Divider()
        if let turn = task.turn {
            timingBreakdown(turn, task: task)
        } else {
            codexEmptyState("本轮计时不完整", detail: "未观察到本轮开始事件，暂不计算耗时占比。")
        }
    }

    private func timingBreakdown(_ turn: CodexTurnMetric, task: CodexTaskMetric) -> some View {
        let stages: [(title: String, seconds: Double, color: Color, help: String)] = [
            ("首次等待", turn.initialWaitSeconds, .orange, "从任务开始到首次观察到输出或工具活动。"),
            ("工具后等待", turn.afterToolSeconds, .yellow, "最后一个并行工具返回后，到下一步的累计等待时间，不等同于网络延迟。"),
            ("模型生成", turn.generatingSeconds, .blue, "从观察到模型输出到工具调用或用量结算。"),
            ("工具执行", turn.executionSeconds, .teal, "并行执行的工具不重复计时。"),
            ("等待子任务", turn.agentWaitSeconds, .green, "主任务等待子任务返回的时间。"),
            ("等待审批或输入", turn.promptSeconds, .purple, "需要人工确认或回答的时间。"),
            ("上下文压缩", turn.compactionSeconds, .indigo, "Codex 整理上下文的时间，不计入普通响应的耗时和速度。"),
            ("请求间隔", turn.intervalSeconds, .secondary, "用量结算后到下一步的时间，不代表新请求已发出。")
        ]
        let parts = stages.filter { $0.seconds > 0 }
        let total = turn.elapsedSeconds
        let longest = turn.longestWait.flatMap { $0.duration >= 30 ? $0 : nil }
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text((task.phase == .finished ? "总耗时 " : "已用 ") + codexElapsed(total)).font(.headline)
                if turn.requestCount > 0 {
                    Text("·  \(turn.requestCount) 次请求").font(.callout).foregroundStyle(Color.supportingText)
                        .help("按本轮用量记录去重，包含有用量的上下文压缩。")
                }
                Spacer()
                if task.currentWait != nil || longest != nil {
                    Button(showsWaits ? "收起记录" : "等待记录") { showsWaits.toggle() }
                        .controlSize(.small).help("按需查看本机等待记录与 HTTP 状态")
                }
            }
            if !parts.isEmpty && total > 0 {
                GeometryReader { bar in
                    HStack(spacing: 0) {
                        ForEach(parts.indices, id: \.self) { index in
                            parts[index].color.frame(width: bar.size.width * parts[index].seconds / total)
                        }
                    }
                }.frame(height: 9).clipShape(Capsule()).accessibilityHidden(true)
                ForEach(parts.indices, id: \.self) { index in
                    let part = parts[index]
                    HStack(spacing: 8) {
                        Circle().fill(part.color).frame(width: 8, height: 8)
                        Text(part.title)
                        Spacer()
                        Text(codexElapsed(part.seconds))
                        Text(part.seconds < total / 100 ? "<1%" : String(format: "%.0f%%", 100 * part.seconds / total))
                            .frame(width: 47, alignment: .trailing).foregroundStyle(Color.supportingText)
                    }.accessibilityElement(children: .combine)
                        .help(part.help)
                }
            }
            if let first = turn.firstOutputWaitSeconds, codexElapsed(first) != codexElapsed(turn.initialWaitSeconds) {
                HStack {
                    Text("本轮首次输出")
                    Spacer()
                    Text(codexElapsed(first))
                }.font(.callout).foregroundStyle(Color.supportingText)
            }
            if showsWaits {
                if let wait = task.currentWait {
                    Divider()
                    WaitEvidence(wait: wait, threadID: task.id, turnID: task.turnID, automaticTrace: task.waitTrace,
                                 upload: task.waitUpload, image: task.imageContext).id(wait)
                }
                if let longest {
                    Divider()
                    WaitEvidence(wait: longest, threadID: task.id, turnID: task.turnID, upload: task.longestWaitUpload).id(longest)
                }
            }
        }.monospacedDigit()
    }
}

@MainActor
private struct WaitEvidence: View {
    let wait: CodexWait
    let threadID: String
    let turnID: String?
    var automaticTrace: CodexRequestTrace?
    var upload: CodexUpload?
    var image: CodexImageContext?
    @State private var manualTrace: CodexRequestTrace?
    @State private var refresh = 0

    private var trace: CodexRequestTrace? {
        if let manualTrace, manualTrace.date > (automaticTrace?.date ?? .distantPast) { return manualTrace }
        return automaticTrace
    }

    private var timeline: String {
        let origin = wait.phase == .afterTool ? "工具返回" : wait.phase == .betweenRequests ? "请求结算" : "任务开始"
        var steps = [wait.start.formatted(date: .omitted, time: .standard) + " " + origin]
        if let trace {
            steps.append(trace.date.formatted(date: .omitted, time: .standard) + " " + (trace.status.map { "HTTP \($0)" } ?? "请求失败"))
        }
        if let end = wait.end, let next = wait.next {
            let event = next == .generating ? "新输出" : next == .betweenRequests ? "请求结算" : next.title
            steps.append(end.formatted(date: .omitted, time: .standard) + " " + event)
        }
        return steps.joined(separator: "  →  ")
    }

    private func explanation(_ trace: CodexRequestTrace) -> String {
        guard let status = trace.status else { return "请求失败，未取得 HTTP 状态码。请检查服务连通性。" }
        switch status {
        case 200..<300:
            let before = codexElapsed(trace.date.timeIntervalSince(wait.start))
            if let end = wait.end { return "响应头前 " + before + " · 响应头后 " + codexElapsed(end.timeIntervalSince(trace.date)) }
            return before + "后收到响应头，尚未记录到下一步。"
        case 401, 403: return "服务拒绝访问，请检查登录状态或服务商权限。"
        case 429: return "请求受限，请检查请求频率和可用额度。"
        case 500...599: return "服务端或网关返回错误。"
        default: return "本段最近一次模型请求未返回成功状态。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(wait.end == nil ? "本次等待" : "最长等待 · " + codexElapsed(wait.duration)).fontWeight(.medium)
                Spacer()
                if wait.end == nil && turnID != nil {
                    Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .controlSize(.small).help("重新读取本机请求记录，不发起网络请求")
                        .accessibilityLabel("刷新请求记录")
                }
            }
            Text(timeline).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if let upload {
                let sample = upload.date.formatted(date: .omitted, time: .standard)
                let pieces = [sample, upload.image?.label, upload.status == .shared ? nil : upload.title, upload.detail]
                Text(pieces.compactMap { $0 }.joined(separator: " · ")).foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(upload.explanation).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
            } else if let image, trace == nil {
                Text(image.label + "，尚无可确认的上传进度。").foregroundStyle(Color.supportingText)
            }
            if let trace {
                Text(explanation(trace)).foregroundStyle(trace.succeeded ? Color.supportingText : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .task(id: refresh) {
            guard let turnID, automaticTrace == nil || refresh > 0 else { return }
            let evidence = await Task.detached(priority: .utility) { [threadID, wait] () -> CodexRequestTrace? in
                guard let file = try? codexHomeURL().appendingPathComponent("logs_2.sqlite") else { return nil }
                return CodexRequestTrace.latest(in: file, threadID: threadID, turnID: turnID, from: wait.start, through: wait.end ?? Date())
            }.value
            if !Task.isCancelled { manualTrace = evidence }
        }
    }
}
