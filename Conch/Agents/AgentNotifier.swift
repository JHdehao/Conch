import Foundation

#if os(iOS)
import UIKit
import UserNotifications

/// 系统通知：App 不在前台时，agent 等你回答/批准就弹一条横幅，不用一直盯着。
/// 实时活动（灵动岛/锁屏）只在 App 还活着时更新；这一层补上被切到后台、
/// 锁屏之后才等你的那一段。点通知回到 App，收件箱里就在最上面。
@MainActor
enum AgentNotifier {
    private static var requested = false
    /// 已经弹过的决策，同一个请求只打扰一次。
    private static var notified: Set<String> = []
    /// 启动时就挂上，点通知进来才认得出是哪条。
    static let delegate = AgentNotifierDelegate()

    /// 进工作台时请求一次权限；用户拒绝了就安静地退回只靠收件箱。
    static func prepare() {
        guard !requested else { return }
        requested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            Task { @MainActor in refreshBadge() }
        }
    }

    static func decision(_ decision: AgentDecision, conversation: AgentConversation) {
        guard UIApplication.shared.applicationState != .active else { return }
        guard notified.insert(decision.id).inserted else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(conversation.kind.label) 在等你")
        content.subtitle = conversation.projectName
        switch decision.kind {
        case .questions(let questions):
            content.body = questions.first?.text ?? String(localized: "有问题要问你")
        case .approval(let approval):
            content.body = approval.isPlan ? String(localized: "计划待你批准") : String(localized: "想运行 \(approval.tool.name)")
        }
        content.sound = .default
        content.threadIdentifier = conversation.id.uuidString
        content.userInfo = ["conversation": conversation.id.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "decision-\(decision.id)", content: content, trigger: nil))
        refreshBadge()
    }

    /// 这一轮跑完（或失败）：App 不在前台时告诉一声，附最后一句回复。
    static func finished(_ conversation: AgentConversation, failure: String?) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = failure == nil
            ? String(localized: "\(conversation.kind.label) 跑完了")
            : String(localized: "\(conversation.kind.label) 出错了")
        content.subtitle = conversation.projectName
        content.body = failure.map(Self.firstLine) ?? Self.lastReply(in: conversation) ?? String(localized: "回到对话看看结果。")
        content.sound = .default
        content.threadIdentifier = conversation.id.uuidString
        content.userInfo = ["conversation": conversation.id.uuidString]
        let id = "finished-\(conversation.id.uuidString)-\(Int(Date.now.timeIntervalSince1970))"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// 最后一段普通回复的第一句，当通知正文。
    private static func lastReply(in conversation: AgentConversation) -> String? {
        for item in conversation.items.reversed() {
            if case .text(let text) = item.kind,
               let line = text.components(separatedBy: "\n").first(where: {
                   !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("```")
               }) {
                return Self.firstLine(line)
            }
        }
        return nil
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.components(separatedBy: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }

    /// 已经答过：还没点的通知一并撤回。
    static func resolved(_ id: String) {
        notified.remove(id)
        let center = UNUserNotificationCenter.current()
        let key = "decision-\(id)"
        center.removeDeliveredNotifications(withIdentifiers: [key])
        center.removePendingNotificationRequests(withIdentifiers: [key])
        refreshBadge()
    }

    /// 回到前台：已经看到收件箱了，横幅收回，角标按真实待答数重算。
    static func appBecameActive() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        refreshBadge()
    }

    /// 角标 = 还有几条在等你（回到前台清掉）。
    static func refreshBadge() {
        let count = AgentHub.shared.conversations.filter { !$0.decisions.isEmpty }.count
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    }
}
#endif

/// 点「agent 在等你」的通知：回到 App 并打开那个对话。
final class AgentNotifierDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// App 正在前台：收件箱就在眼前，不再弹横幅。
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        guard let raw = request.content.userInfo["conversation"] as? String,
              let id = UUID(uuidString: raw) else { return }
        await MainActor.run {
            center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
            AgentNotifier.refreshBadge()
            NotificationCenter.default.post(name: .conchOpenAgentConversation, object: id)
        }
    }
}
