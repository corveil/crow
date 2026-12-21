import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// The primary Manager's lock while deterministic dispatch is on (crow#1805,
/// epic #1802).
///
/// With `deterministicDispatch.enabled`, new work goes through `start-work`
/// and never through the primary Manager (`AppState.managerSessionID`). The
/// lock keeps everything automated from typing into it: `crow send`, MCP
/// `send_prompt`, Manager jobs aimed at it, Scratch links and talk,
/// auto-compact, and agent handoff / `launch-agent` / `restart-manager`. Each
/// refusal names the flag and how to turn it off.
///
/// The agent itself is left alone: nothing here stops, compacts or deletes its
/// conversation. Turning the flag off lifts the lock at once, and the web
/// client opens the Manager's terminal again with the conversation intact.
///
/// The flag is read fresh from config.json on each call, like every other
/// automation flag, so a CLI or Settings change takes effect on the next
/// action. Read it off the MainActor: it is a file read (#892).
public enum PrimaryManagerLock {
    /// The config key, as the refusals name it.
    public static let flag = "deterministicDispatch.enabled"
    /// How to turn the flag off, as the refusals and the web client's locked
    /// view say it.
    public static let howToTurnOff =
        "crow automation set --deterministic-dispatch false, or Settings → Experimental"

    /// Whether the lock is on: the deterministic dispatch flag.
    public static func isOn(_ config: AppConfig?) -> Bool {
        config?.deterministicDispatch.enabled == true
    }

    /// Whether the lock is on, read from `devRoot`'s config.json.
    public static func isOn(devRoot: String) -> Bool {
        isOn(ConfigStore.loadConfig(devRoot: devRoot))
    }

    /// Whether `sessionID` is the primary Manager. The config isn't read.
    public static func isPrimary(_ sessionID: UUID?) -> Bool {
        sessionID == AppState.managerSessionID
    }

    /// Whether the lock refuses an action on `sessionID`: it is the primary,
    /// and the flag is on. The config is read only for the primary.
    public static func applies(to sessionID: UUID?, devRoot: String) -> Bool {
        isPrimary(sessionID) && isOn(devRoot: devRoot)
    }

    /// The refusal for `action` (e.g. "crow send"), naming the flag.
    public static func message(_ action: String) -> String {
        "\(action) is refused: the primary Manager is locked while deterministic dispatch is on (\(flag)). "
            + "New work goes through start-work instead. To use the primary Manager again, turn the flag off: "
            + "\(howToTurnOff)."
    }

    /// Throw ``message(_:)`` as an application error when the lock refuses
    /// `action` on `sessionID`.
    public static func refuse(_ action: String, sessionID: UUID?, devRoot: String) throws {
        if applies(to: sessionID, devRoot: devRoot) {
            throw RPCError.applicationError(message(action))
        }
    }

    /// Throw ``message(_:)`` when `sessionID` is the primary and `locked`.
    public static func refuse(_ action: String, sessionID: UUID?, locked: Bool) throws {
        if locked, isPrimary(sessionID) {
            throw RPCError.applicationError(message(action))
        }
    }
}
