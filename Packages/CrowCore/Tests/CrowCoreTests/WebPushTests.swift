import Foundation
import Testing
@testable import CrowCore

@Suite struct WebPushTests {
    @Test func needsYouLeavesOutWhatNeedsNobody() {
        let quiet: Set<NotificationEvent> = [
            .taskComplete, .autoWorkspaceCreated, .autoMergeEnabled, .autoRebasePushed, .configReloaded,
        ]
        for event in NotificationEvent.allCases {
            #expect(WebPushEvents.needsYou.includes(event) == !quiet.contains(event), "\(event)")
            #expect(WebPushEvents.all.includes(event) == (event != .configReloaded), "\(event)")
        }
    }

    @Test func everyLevelOfTheCascadeStopsABanner() {
        #expect(NotificationSettings().postsBanner(for: .agentWaiting))
        #expect(!NotificationSettings(globalMute: true).postsBanner(for: .agentWaiting))
        #expect(!NotificationSettings(systemNotificationsEnabled: false).postsBanner(for: .agentWaiting))
        for off in [EventNotificationConfig(enabled: false), EventNotificationConfig(systemNotificationEnabled: false)] {
            let settings = NotificationSettings(eventSettings: [.agentWaiting: off])
            #expect(!settings.postsBanner(for: .agentWaiting))
            #expect(settings.postsBanner(for: .checksFailing))
        }
    }

    @Test func messageLinksAndFits() {
        let id = UUID().uuidString
        let message = WebPushMessage(
            event: .agentWaiting, key: id, title: "t", body: String(repeating: "é", count: 5000))
        #expect(message.url == "/#/sessions/\(id)")
        #expect(message.tag == "\(id)|agentWaiting")
        #expect(message.body.count == WebPushMessage.maxBodyLength)
        #expect(WebPushMessage(event: .reviewRequested, key: "github:a/b#1", title: "", body: "").url == "/#/reviews")
        #expect(WebPushMessage(event: .ciQueueDecision, key: "a/b", title: "", body: "").url == "/#/merge-train")
        #expect(WebPushMessage(event: .autoMergeBlocked, key: "x", title: "", body: "").url == "/#/inbox")
    }

    @Test(arguments: [
        ("https://web.push.apple.com/abc", true),
        ("https://fcm.googleapis.com/fcm/send/abc", true),
        ("https://updates.push.services.mozilla.com/wpush/v2/abc", true),
        ("https://wns2-by3p.notify.windows.com/w/?token=abc", true),
        ("http://web.push.apple.com/abc", false),
        ("https://web.push.apple.com:8443/abc", false),
        ("https://127.0.0.1/abc", false),
        ("https://web.push.apple.com.evil.example/abc", false),
        ("https://evilnotify.windows.com/abc", false),
        ("https://fcm.googleapis.com@evil.example/abc", false),
        ("", false),
    ])
    func onlyPushServicesAreEndpoints(raw: String, ok: Bool) {
        #expect((WebPushEndpoint.url(raw) != nil) == ok)
    }

    private func events(_ old: WebPushSessionState, _ new: WebPushSessionState) -> [NotificationEvent] {
        WebPushSessionState.changes(from: old, to: new).map(\.event)
    }

    @Test func eachEventFiresOnItsWayUpOnly() {
        let calm = WebPushSessionState(name: "s", changesRequested: false, checksFailing: false)
        let busy = WebPushSessionState(
            name: "s", ask: "Use Bash?", isDone: true, changesRequested: true, checksFailing: true)
        #expect(events(calm, busy) == [.agentWaiting, .taskComplete, .changesRequested, .checksFailing])
        #expect(events(busy, busy).isEmpty)
        #expect(events(busy, calm).isEmpty)
        #expect(WebPushSessionState.changes(from: calm, to: busy).first?.body == "Use Bash?")
    }

    /// crowd restarts with no PR status; the first poll must not re-announce
    /// every PR that was already red.
    @Test func aFirstPRReadIsNotAChange() {
        let unread = WebPushSessionState(name: "s")
        let red = WebPushSessionState(name: "s", changesRequested: true, checksFailing: true)
        #expect(events(unread, red).isEmpty)
    }
}
