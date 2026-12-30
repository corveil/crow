import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// Lets `--event` parse straight into the model enum: ArgumentParser derives
/// `init?(argument:)` and `allValueStrings` from the `String` raw value, so the
/// ten valid names appear in `--help` and in the rejection message, and shell
/// completion works — without the CLI keeping its own copy of the event list.
/// (`scripts/check-notification-events.sh` already guards three mirrors of it.)
extension NotificationEvent: @retroactive ExpressibleByArgument {}
extension WebPushEvents: @retroactive ExpressibleByArgument {}

/// Parent command for notification settings: `crow notifications <subcommand>`.
///
/// Reads and writes `AppConfig.notifications` — the same subtree the web
/// Settings → Notifications tab edits — over the daemon's RPC socket, so the
/// change lands under the shared config lock and an open web tab picks it up
/// within a couple of seconds (CROW-813).
public struct Notifications: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "notifications",
        abstract: "Read and write notification settings",
        discussion: """
        Notifications cascade: a notification fires only if globalMute is off, \
        the matching global category toggle is on, AND the per-event toggle is \
        on. Global flags apply to every event; the --event-* flags apply to the \
        single event named by --event.
        """,
        subcommands: [
            NotificationsGet.self, NotificationsSet.self,
            NotificationsAddSound.self, NotificationsRemoveSound.self,
            NotificationsDevices.self, NotificationsSetDevice.self,
            NotificationsRemoveDevice.self, NotificationsTestPush.self,
        ]
    )

    public init() {}
}

public struct NotificationsGet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show notification settings",
        discussion: """
        Lists the global toggles, every event's effective settings, the \
        built-in sound names, and any custom sounds in the library. Events \
        absent from config.json are reported with the defaults they will \
        actually fire with. --event narrows the event list to one entry; the \
        global toggles are always included, since they can be the reason an \
        event never fires.
        """
    )

    @Option(name: .long, help: "Restrict the event list to one event")
    var event: NotificationEvent?

    public init() {}

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let event { params["event"] = .string(event.rawValue) }
        let result = try rpc("notifications-get", params: params)
        printJSON(result)
    }
}

public struct NotificationsSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Change notification settings",
        discussion: """
        Only the provided flags change; everything else keeps its value. Each \
        toggle takes a --flag / --no-flag pair. The --event-* flags require \
        --event and apply to that event alone. --event-sound-name accepts a \
        built-in or custom sound listed by `crow notifications get` \
        (case-insensitive).

        Spoken notifications: --voice-enabled turns on speech globally (off by \
        default); --event-voice-enabled / --event-voice-template control one \
        event. Templates may use {session}, {repo}, {pr}, {event}, {title} and \
        {body}. Pass "" to --voice-name or --event-voice-template to reset to \
        the default.
        """
    )

    // Global toggles. `Bool?` + .prefixedNo gives three states — true, false,
    // and "flag absent, leave the stored value alone". `.exclusive` rejects
    // `--x --no-x`, which the default `.chooseLast` would silently accept.
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Master mute — suppresses every sound and system notification")
    var globalMute: Bool?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Global sound-playback toggle")
    var soundEnabled: Bool?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Global system-notification toggle")
    var systemNotificationsEnabled: Bool?

    // Spoken notifications (voice spike).
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Global spoken-notification toggle (off by default)")
    var voiceEnabled: Bool?
    @Option(name: .customLong("voice-name"),
            help: "Voice to speak with, by name (e.g. Samantha); \"\" for the system default")
    var voiceName: String?
    @Option(name: .customLong("voice-rate"), help: "Speech rate, 0.5–2 (1 = normal)")
    var voiceRate: Double?
    @Option(name: .customLong("voice-volume"), help: "Speech volume, 0–1")
    var voiceVolume: Double?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Play the event's chime before speaking (otherwise the voice replaces it)")
    var chimeBeforeVoice: Bool?

    // Per-event settings, all scoped by --event.
    @Option(name: .long, help: "Event to change (required by every --event-* flag)")
    var event: NotificationEvent?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Whether this event notifies at all")
    var eventEnabled: Bool?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Whether this event plays a sound")
    var eventSoundEnabled: Bool?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Whether this event posts a system notification")
    var eventSystemNotificationEnabled: Bool?
    @Option(name: .customLong("event-sound-name"), help: "Sound for this event (a built-in or custom sound name)")
    var eventSoundName: String?
    @Flag(inversion: .prefixedNo, exclusivity: .exclusive,
          help: "Whether this event is spoken")
    var eventVoiceEnabled: Bool?
    @Option(name: .customLong("event-voice-template"),
            help: "What this event says, e.g. \"{session} needs you\"; \"\" resets to the default")
    var eventVoiceTemplate: String?

    public init() {}

    private var hasEventField: Bool {
        eventEnabled != nil || eventSoundEnabled != nil
            || eventSystemNotificationEnabled != nil || eventSoundName != nil
            || eventVoiceEnabled != nil || eventVoiceTemplate != nil
    }

    private var hasGlobalField: Bool {
        globalMute != nil || soundEnabled != nil || systemNotificationsEnabled != nil
            || voiceEnabled != nil || voiceName != nil || voiceRate != nil
            || voiceVolume != nil || chimeBeforeVoice != nil
    }

    public func validate() throws {
        // Scope checks first: with only `--event`, both `has*Field` are false, so
        // the generic "nothing to set" would fire and bury the real mistake.
        if event == nil, hasEventField {
            throw ValidationError("--event is required when using any --event-* flag.")
        }
        if event != nil, !hasEventField {
            throw ValidationError("--event given with nothing to change — provide at least one --event-* flag.")
        }
        guard hasGlobalField || hasEventField else {
            throw ValidationError("Nothing to set — provide at least one setting flag.")
        }
        if let eventSoundName { try validateNotificationSound(eventSoundName) }
        if let voiceRate, !(voiceRate.isFinite && NotificationSettings.voiceRateRange.contains(voiceRate)) {
            throw ValidationError("--voice-rate must be between 0.5 and 2.")
        }
        if let voiceVolume, !(voiceVolume.isFinite && NotificationSettings.voiceVolumeRange.contains(voiceVolume)) {
            throw ValidationError("--voice-volume must be between 0 and 1.")
        }
        do {
            if let voiceName { _ = try NotificationSettings.normalizedVoiceName(voiceName) }
            if let eventVoiceTemplate { _ = try NotificationSettings.normalizedVoiceTemplate(eventVoiceTemplate) }
        } catch let e as VoiceSettingError {
            throw ValidationError(e.message)
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let globalMute { params["global_mute"] = .bool(globalMute) }
        if let soundEnabled { params["sound_enabled"] = .bool(soundEnabled) }
        if let systemNotificationsEnabled {
            params["system_notifications_enabled"] = .bool(systemNotificationsEnabled)
        }
        if let event { params["event"] = .string(event.rawValue) }
        if let eventEnabled { params["event_enabled"] = .bool(eventEnabled) }
        if let eventSoundEnabled { params["event_sound_enabled"] = .bool(eventSoundEnabled) }
        if let eventSystemNotificationEnabled {
            params["event_system_notification_enabled"] = .bool(eventSystemNotificationEnabled)
        }
        // Sent raw — the handler canonicalizes casing through the same
        // `NotificationSettings.canonicalSoundName` this command validated with,
        // so the RPC stays self-sufficient for non-CLI callers.
        if let eventSoundName { params["event_sound_name"] = .string(eventSoundName) }
        if let voiceEnabled { params["voice_enabled"] = .bool(voiceEnabled) }
        if let voiceName { params["voice_name"] = .string(voiceName) }
        if let voiceRate { params["voice_rate"] = .double(voiceRate) }
        if let voiceVolume { params["voice_volume"] = .double(voiceVolume) }
        if let chimeBeforeVoice { params["chime_before_voice"] = .bool(chimeBeforeVoice) }
        if let eventVoiceEnabled { params["event_voice_enabled"] = .bool(eventVoiceEnabled) }
        if let eventVoiceTemplate { params["event_voice_template"] = .string(eventVoiceTemplate) }
        let result = try rpc("notifications-set", params: params)
        printJSON(result)
    }
}

public struct NotificationsAddSound: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "add-sound",
        abstract: "Add a custom notification sound",
        discussion: """
        Copies a .wav, .mp3, or .aiff file into Crow's sound library \
        (~/Library/Application Support/crow/sounds/). The stem becomes the \
        name shown in Settings and accepted by --event-sound-name. Dropping a \
        file into that directory also works — get lists whatever is there.
        """
    )

    @Argument(help: "Path to a .wav, .mp3, or .aiff file")
    var path: String

    @Option(name: .long, help: "Display name (defaults to the file's name)")
    var name: String?

    public init() {}

    public func validate() throws {
        _ = try resolvedSoundFilePath(path)
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CustomSoundLibrary.sanitizeStem(trimmed) != nil else {
                throw ValidationError("--name is empty or contains no usable characters.")
            }
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["path": .string(try resolvedSoundFilePath(path))]
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { params["name"] = .string(trimmed) }
        }
        let result = try rpc("notifications-add-sound", params: params)
        printJSON(result)
    }
}

public struct NotificationsRemoveSound: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "remove-sound",
        abstract: "Remove a custom notification sound",
        discussion: """
        Deletes the file from the sound library. Events that still name it keep \
        the reference in config.json; playback falls back to a default until \
        you pick another sound.
        """
    )

    @Argument(help: "Custom sound name (as listed by notifications get)")
    var name: String

    public init() {}

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("name must not be blank.")
        }
    }

    public func run() throws {
        let result = try rpc("notifications-remove-sound", params: [
            "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)),
        ])
        printJSON(result)
    }
}

public struct NotificationsDevices: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "devices",
        abstract: "List the phones and browsers that get push notifications",
        discussion: """
        Push reaches a device with Crow closed. It is turned on from the device \
        itself: Settings → Notifications → Push. On an iPhone or iPad, add Crow \
        to the Home Screen first and open it from there.
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("push-device-list"))
    }
}

public struct NotificationsSetDevice: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set-device",
        abstract: "Choose which notifications a device gets by push",
        discussion: """
        needs_you sends only what waits on you. all adds finished turns, merges, \
        branch updates and new workspaces. The settings of \
        `crow notifications set` apply on top.
        """
    )

    @Argument(help: "Device id, from `crow notifications devices`")
    var id: String
    @Option(name: .long, help: "needs_you or all")
    var events: WebPushEvents

    public init() {}

    public func validate() throws { try validatePushDeviceID(id) }

    public func run() throws {
        printJSON(try rpc("push-device-set", params: [
            "id": .string(id), "events": .string(events.rawValue),
        ]))
    }
}

public struct NotificationsRemoveDevice: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "remove-device",
        abstract: "Stop push notifications to a device"
    )

    @Argument(help: "Device id, from `crow notifications devices`")
    var id: String

    public init() {}

    public func validate() throws { try validatePushDeviceID(id) }

    public func run() throws {
        printJSON(try rpc("push-device-remove", params: ["id": .string(id)]))
    }
}

public struct NotificationsTestPush: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "test-push",
        abstract: "Send a test push to one device, or to all",
        discussion: "Sent whatever the notification settings say, also while muted."
    )

    @Option(name: .long, help: "Device id (default: every device)")
    var device: String?

    public init() {}

    public func validate() throws { if let device { try validatePushDeviceID(device) } }

    public func run() throws {
        printJSON(try rpc("push-test", params: device.map { ["id": .string($0)] } ?? [:]))
    }
}

private func validatePushDeviceID(_ id: String) throws {
    guard UUID(uuidString: id) != nil else {
        throw ValidationError("'\(id)' is not a device id. List them with `crow notifications devices`.")
    }
}
