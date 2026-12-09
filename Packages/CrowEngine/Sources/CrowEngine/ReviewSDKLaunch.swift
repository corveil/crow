import CrowClaude
import CrowCore
import CrowIPC
import Foundation

/// A review session's SDK runner (crow#1635): what it loads, and what Crow
/// hands it from outside the review clone.
///
/// A review clone is the PR head, so everything in it is the PR author's: its
/// `CLAUDE.md`, `.claude/settings*.json` (hooks run commands), skills,
/// commands, agents and `.mcp.json`. A terminal review loads all of that but
/// `settings.json`, which Crow overwrites. A review runner loads none of it:
///
/// - **`settingSources: ["user"]`.** Only the operator's own settings
///   (`~/.claude/`, or the account's `CLAUDE_CONFIG_DIR`). Without `project`,
///   Claude Code reads no `CLAUDE.md` at all, so neither the clone's nor the
///   dev root's above it. Without `local`, the clone's `settings.local.json`
///   is never read.
/// - **Crow's pieces as flag settings** (the SDK's `settings`, the CLI's
///   `--settings`): Crow's hook block for the session, built by
///   `ClaudeHookConfigWriter`, so `crow hook-event` fires as for a terminal
///   review, and the bundled `settings.json` (`Scaffolder.bundledSettings()`:
///   the permission allowlist and the sandbox), which a terminal review gets
///   as the clone's `.claude/settings.json`. Nothing in it is secret: it ends
///   up on Claude Code's command line.
/// - **The gateway** comes through the runner's environment
///   (``AgentRuntimeEnvironment/applyReviewGateway(_:resolved:toolEnvScriptPath:)``),
///   never through these options, so the key is in neither the start frame
///   nor a command line.
/// - **The skill is inlined** in the first message
///   (``firstMessage(prURL:prTitle:repoSlug:prNumber:skillBody:reviewInstructions:)``):
///   the runner can't resolve `/crow-review-pr` from the clone's skills.
///
/// The clone still gets the skill copy, the bundled `settings.json` and Crow's
/// hooks when the session moves to a terminal (`crow set-runtime terminal`):
/// a terminal review needs them there.
public enum ReviewSDKLaunch {
    /// The only settings source a review runner loads.
    public static let settingSources = ["user"]

    /// The flag-settings object: the bundled settings (`permissions` and the
    /// rest of the file) with Crow's hooks for this session. Hooks are left
    /// out only when Crow has no `crow` binary to name in them, as a terminal
    /// launch writes none then.
    ///
    /// - Parameter bundledSettings: `Scaffolder.bundledSettings()`, injectable
    ///   for tests.
    public static func settings(
        sessionID: UUID, crowPath: String?, bundledSettings: String = Scaffolder.bundledSettings()
    ) -> JSONValue {
        var object = bundledSettingsObject(bundledSettings)
        if let crowPath, let hooks = jsonValue(ClaudeHookConfigWriter.hookBlock(sessionID: sessionID, crowPath: crowPath)) {
            object["hooks"] = hooks
        }
        return .object(object)
    }

    /// What a review adds to the runner's `start` options. The runner passes
    /// both to the SDK unchanged.
    public static func startOptions(
        sessionID: UUID, crowPath: String?, bundledSettings: String = Scaffolder.bundledSettings()
    ) -> [String: JSONValue] {
        [
            "setting_sources": .array(settingSources.map { .string($0) }),
            "settings": settings(sessionID: sessionID, crowPath: crowPath, bundledSettings: bundledSettings),
        ]
    }

    /// The first message: the review skill inlined, as for an agent with no
    /// slash-command engine, with the PR URL and the workspace's review
    /// instructions. Never `/crow-review-pr`, which only the clone's skills
    /// folder could resolve.
    public static func firstMessage(
        prURL: String, prTitle: String, repoSlug: String, prNumber: Int, skillBody: String? = nil,
        reviewInstructions: String? = nil
    ) -> String {
        ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: prTitle, repoSlug: repoSlug, prNumber: prNumber, agentKind: .claudeCode,
            skillBody: skillBody, reviewInstructions: reviewInstructions, inlineSkill: true)
    }

    /// The bundled settings file as an object; empty when it doesn't parse
    /// (it is Crow's own file, so that is a build problem, logged).
    static func bundledSettingsObject(_ text: String) -> [String: JSONValue] {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              let object = value.objectValue else {
            CrowLog.error("[ReviewSDKLaunch] The bundled settings.json doesn't parse; the review runs without its allowlist")
            return [:]
        }
        return object
    }

    static func jsonValue(_ object: [String: Any]) -> JSONValue? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
}
