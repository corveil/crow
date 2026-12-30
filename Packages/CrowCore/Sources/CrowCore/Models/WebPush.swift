import Foundation

/// Which notifications a device that turned on push gets. The operator's
/// notification settings still apply on top (`NotificationSettings.postsBanner`).
public enum WebPushEvents: String, Codable, Sendable, CaseIterable {
    /// Only what waits on the operator. The default: a phone that buzzes at
    /// every finished turn of every session gets muted.
    case needsYou = "needs_you"
    /// Everything but `configReloaded`, which only says a save worked.
    case all

    public func includes(_ event: NotificationEvent) -> Bool {
        switch event {
        case .configReloaded:
            false
        case .taskComplete, .autoWorkspaceCreated, .autoMergeEnabled, .autoRebasePushed:
            self == .all
        case .agentWaiting, .reviewRequested, .changesRequested, .checksFailing, .autoMergeBlocked,
             .autoRebaseConflicts, .autoRebaseStuck, .claudeOutsideReadsBlocked, .agentExited,
             .agentRuntimeFallback, .ciQueueDecision, .reviewFailed:
            true
        }
    }
}

extension NotificationSettings {
    /// Whether `event` posts a system notification: the whole cascade the web
    /// client applies before it shows a banner.
    public func postsBanner(for event: NotificationEvent) -> Bool {
        let config = config(for: event)
        return !globalMute && systemNotificationsEnabled && config.enabled && config.systemNotificationEnabled
    }
}

/// One notification as a device's service worker (`sw.js`) reads it.
public struct WebPushMessage: Codable, Sendable, Equatable {
    public static let maxTitleLength = 120
    public static let maxBodyLength = 300

    public let title: String
    public let body: String
    /// The same tag the web client gives its own banner, so on a device with
    /// Crow open one replaces the other instead of showing twice.
    public let tag: String
    /// Where a tap goes: a same-origin path into the web client's hash routes.
    public let url: String

    public init(event: NotificationEvent, key: String, title: String, body: String) {
        self.title = Self.clip(title, to: Self.maxTitleLength)
        self.body = Self.clip(body, to: Self.maxBodyLength)
        tag = key + "|" + event.rawValue
        url = Self.link(event: event, key: key)
    }

    static func link(event: NotificationEvent, key: String) -> String {
        if UUID(uuidString: key) != nil { return "/#/sessions/" + key }
        switch event {
        case .reviewRequested: return "/#/reviews"
        case .ciQueueDecision: return "/#/merge-train"
        default: return "/#/inbox"
        }
    }

    private static func clip(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : text.prefix(limit - 1) + "…"
    }
}

/// The push services browsers use. A subscription's endpoint comes from a
/// client, and crowd then posts to it, so anything else is refused.
public enum WebPushEndpoint {
    static let hosts = [
        "web.push.apple.com", "fcm.googleapis.com", "updates.push.services.mozilla.com",
    ]
    static let hostSuffixes = [".push.apple.com", ".push.services.mozilla.com", ".notify.windows.com"]

    /// The endpoint as a URL, or nil when it isn't one of those services over https.
    public static func url(_ raw: String) -> URL? {
        guard raw.utf8.count <= 2048, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.user == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return nil }
        return hosts.contains(host) || hostSuffixes.contains(where: host.hasSuffix) ? url : nil
    }
}

/// What push watches of one session. The web client works the same events out
/// of `list-sessions` (`detectSessionSounds`), but only while a page is open.
public struct WebPushSessionState: Sendable, Equatable {
    public var name: String
    /// What the agent asks for; nil when it waits on nothing.
    public var ask: String?
    public var isDone: Bool
    /// Nil until crowd has read the PR's status, so the first read after a
    /// restart isn't taken for a change.
    public var changesRequested: Bool?
    public var checksFailing: Bool?

    public init(
        name: String, ask: String? = nil, isDone: Bool = false,
        changesRequested: Bool? = nil, checksFailing: Bool? = nil
    ) {
        self.name = name
        self.ask = ask
        self.isDone = isDone
        self.changesRequested = changesRequested
        self.checksFailing = checksFailing
    }

    /// The events between two looks at one session, with what to say.
    public static func changes(
        from old: WebPushSessionState, to new: WebPushSessionState
    ) -> [(event: NotificationEvent, body: String)] {
        var out: [(event: NotificationEvent, body: String)] = []
        if let ask = new.ask, old.ask == nil {
            out.append((.agentWaiting, ask.isEmpty ? "The agent needs your input or permission" : ask))
        }
        if new.isDone, !old.isDone { out.append((.taskComplete, "The agent finished responding")) }
        if new.changesRequested == true, old.changesRequested == false {
            out.append((.changesRequested, NotificationEvent.changesRequested.description))
        }
        if new.checksFailing == true, old.checksFailing == false {
            out.append((.checksFailing, NotificationEvent.checksFailing.description))
        }
        return out
    }
}
