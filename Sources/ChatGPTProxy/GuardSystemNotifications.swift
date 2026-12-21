import AppKit
import Combine
import Foundation
import UserNotifications

private let proxyNotificationID = "chatgpt-proxy-change"

@MainActor
final class GuardSystemNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var status = "正在检查通知权限"
    @Published private(set) var authorized = false
    @Published private(set) var completionStatus = "尚未发送任务结束通知"
    @Published private(set) var proxyStatus = ""
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
    }

    func refresh() {
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async { self?.updateStatus(settings) }
        }
    }

    private func updateStatus(_ settings: UNNotificationSettings) {
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            authorized = settings.alertSetting == .enabled && settings.alertStyle != .none
            status = authorized ? "系统通知已开启" : "系统提醒已关闭，守护提醒改用浮窗"
        case .notDetermined:
            authorized = false
            status = "未授权系统通知，守护提醒改用浮窗"
        case .denied:
            authorized = false
            status = "系统通知已关闭，守护提醒改用浮窗"
        @unknown default:
            authorized = false
            status = "通知状态未知，守护提醒改用浮窗"
        }
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.authorized = false
                    self.status = "通知授权失败：\(error.localizedDescription)"
                } else {
                    self.refresh()
                }
            }
        }
    }

    private func submit(identifier: String, title: String, body: String) async throws -> Bool {
        updateStatus(await center.notificationSettings())
        guard authorized else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        return true
    }

    func send(_ notice: GuardNotice, completion: @escaping (Bool) -> Void) {
        Task {
            do {
                let identifier = notice.kind == .preview ? "chatgpt-guard-preview" : "chatgpt-guard-result"
                let sent = try await submit(identifier: identifier, title: notice.title, body: notice.message)
                if sent { status = "启动守护提醒已发送至通知中心" }
                completion(sent)
            } catch {
                status = "启动守护提醒改用浮窗，通知发送失败：\(error.localizedDescription)"
                completion(false)
            }
        }
    }

    func sendTaskCompletion() {
        Task {
            do {
                let sent = try await submit(identifier: "chatgpt-tasks-finished", title: "本机 Codex 任务已结束",
                                            body: "所有已观察任务已完成或中断。点击查看任务与保活状态。")
                completionStatus = sent ? "任务结束通知已提交" : "任务已结束；系统通知未开启，未发送提醒"
            } catch {
                completionStatus = "任务结束通知发送失败：\(error.localizedDescription)"
            }
        }
    }

    func clearProxyStatus() { proxyStatus = "" }

    func sendProxyChange(reachable: Bool) {
        Task {
            let title = reachable ? "代理连接已恢复" : "代理连接异常"
            let body = reachable ? "已重新通过代理连通 ChatGPT 官网。" : "连续 \(ProxyHealth.failureThreshold) 次无法通过代理连通 ChatGPT 官网，请检查代理。"
            do {
                let sent = try await submit(identifier: proxyNotificationID, title: title, body: body)
                proxyStatus = sent ? "\(title) · 已提交通知" : "系统通知未开启，未发送代理状态提醒"
            } catch {
                proxyStatus = "代理状态通知发送失败：\(error.localizedDescription)"
            }
        }
    }

    func openNotificationSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!
        if !NSWorkspace.shared.open(url) { status = "无法打开系统设置，请手动前往系统设置 → 通知" }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                              withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                              withCompletionHandler completionHandler: @escaping () -> Void) {
        let isProxyNotice = response.notification.request.identifier == proxyNotificationID
        DispatchQueue.main.async {
            ProxyAppDelegate.shared?.showPage(isProxyNotice ? .connection : .protection)
            completionHandler()
        }
    }
}
