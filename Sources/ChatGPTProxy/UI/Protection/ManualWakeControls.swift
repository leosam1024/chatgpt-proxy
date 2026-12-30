import SwiftUI

struct ManualWakeControls: View {
    @ObservedObject var wake: GlobalWake
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let session = wake.session {
                HStack(spacing: 6) {
                    if paused { Image(systemName: "pause.circle.fill").foregroundStyle(.orange).accessibilityLabel("合盖已暂停") }
                    if session.seconds == 0 {
                        Text(session.summary)
                    } else {
                        TimelineView(.periodic(from: session.start, by: 60)) { context in
                            Text(session.countdown(at: context.date)).monospacedDigit()
                        }
                    }
                    Spacer()
                    Button("结束手动保活", action: wake.stop)
                        .help("不影响开盖、接电和任务保活")
                }.font(.callout)
            } else {
                Text("选择时长立即开始，或在「更多」中指定截止时间。")
                    .font(.callout).foregroundStyle(Color.supportingText)
            }
            HStack(spacing: 7) {
                ForEach(WakeDuration.quick, id: \.self) { duration in
                    let selected = wake.session?.presetSeconds == duration.rawValue
                    Button {
                        wake.select(duration)
                    } label: {
                        HStack(spacing: 4) {
                            if selected { Image(systemName: "checkmark") }
                            Text(duration.title)
                        }.frame(maxWidth: .infinity)
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help("从现在起计时：" + duration.title)
                }
                Menu("更多") { WakeChoices(quickHidden: true) }.fixedSize()
            }
            if let error = wake.error { InlineWarning(message: error) }
        }
    }
}

private struct WakeChoices: View {
    let quickHidden: Bool

    var body: some View {
        ForEach(WakeDuration.allCases.filter { !quickHidden || !WakeDuration.quick.contains($0) }, id: \.self) { duration in
            if duration == .today || duration == .untilRestart { Divider() }
            Button(duration.title) { GlobalWake.shared.select(duration) }
        }
    }
}

struct GlobalWakeMenu: View {
    @ObservedObject var wake = GlobalWake.shared
    @ObservedObject var lid = LidWake.shared
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("手动保活")
                Spacer()
                Menu(wake.session?.menuTitle(closed: lid.closed) ?? "选择时长") {
                    WakeChoices(quickHidden: false)
                    if wake.session != nil {
                        Divider()
                        Button("结束手动保活", action: wake.stop)
                    }
                }.fixedSize()
            }
            if let error = wake.error { InlineWarning(message: error) }
        }
    }
}

private struct DeadlinePicker: View {
    @State var date: Date
    let changed: (Date) -> Void

    var body: some View {
        VStack(spacing: 12) {
            DatePicker("截止时间", selection: $date, displayedComponents: [.date, .hourAndMinute])
                .labelsHidden().datePickerStyle(.field)
            HStack {
                Button("今晚 24:00") {
                    if let midnight = WakeDuration.midnight(after: Date()) { date = midnight }
                }
                Button("明天 12:00") {
                    if let midnight = WakeDuration.midnight(after: Date()),
                       let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: midnight) { date = noon }
                }
            }
        }
        .padding(5)
        .onChange(of: date) { changed($0) }
    }
}

extension GlobalWake {
    func select(_ duration: WakeDuration) {
        switch duration {
        case .today, .deadline:
            guard let midnight = WakeDuration.midnight(after: Date()) else {
                let alert = NSAlert()
                alert.messageText = "无法计算今天的结束时间，请选择其他时长。"
                alert.runModal()
                return
            }
            if duration == .today { start(until: midnight) }
            else if let end = chooseDeadline(initial: midnight) { start(until: end) }
        case .custom:
            chooseMinutes()
        default:
            start(seconds: duration.rawValue)
        }
    }

    private func chooseMinutes() {
        let dialog = NSAlert()
        dialog.messageText = "自定义手动保活"
        dialog.informativeText = "输入 1 至 1440 分钟。确认后从现在开始计时。"
        let field = NSTextField(string: "45")
        field.frame.size = NSSize(width: 240, height: 24)
        dialog.accessoryView = field
        dialog.window.initialFirstResponder = field
        dialog.addButton(withTitle: "开始计时")
        dialog.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        while dialog.runModal() == .alertFirstButtonReturn {
            if let value = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), (1...1440).contains(value) {
                start(seconds: value * 60)
                return
            }
            dialog.informativeText = "请输入 1 至 1440 之间的整数。"
        }
    }

    private func chooseDeadline(initial: Date) -> Date? {
        var end = initial
        let dialog = NSAlert()
        dialog.messageText = "设置保活截止时间"
        let confirm = dialog.addButton(withTitle: session == nil ? "开始保活" : "更新截止时间")
        dialog.addButton(withTitle: "取消")
        func update(_ value: Date) {
            guard let start = Calendar.current.dateInterval(of: .minute, for: value)?.start else {
                confirm.isEnabled = false
                dialog.informativeText = "请选择有效的截止时间。"
                return
            }
            end = start
            confirm.isEnabled = WakeDuration.seconds(until: end, now: Date()) != nil
            dialog.informativeText = confirm.isEnabled
                ? "保活至 " + end.formatted(.dateTime.year().month().day().weekday().hour().minute())
                : "请选择未来的有效时间。"
        }
        update(end)
        defer { dialog.accessoryView = nil }
        let picker = NSHostingView(rootView: DeadlinePicker(date: end, changed: update))
        picker.setFrameSize(picker.fittingSize)
        dialog.accessoryView = picker
        NSApp.activate(ignoringOtherApps: true)
        while dialog.runModal() == .alertFirstButtonReturn {
            if WakeDuration.seconds(until: end, now: Date()) != nil { return end }
            update(end)
        }
        return nil
    }
}
