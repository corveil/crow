import Foundation

/// How a bundled skill names its own files (CROW-1814).
///
/// Crow's skills load two ways: Crow scaffolds them into
/// `{devRoot}/.claude/skills/<name>/`, and Claude Code loads them straight from
/// the repo as the `corveil-stack` plugin, from a cache directory Crow never
/// sees. So a `SKILL.md` names its helpers through `${CLAUDE_SKILL_DIR}`, the
/// skill's own directory, which Claude Code substitutes when it loads a skill
/// (`${CLAUDE_SKILL_DIR}/triage.sh`). A sibling skill's file is reached through
/// the parent (`${CLAUDE_SKILL_DIR}/../crow-workspace/setup.sh`): every bundled
/// skill sits in the same `skills/` directory in both installs.
///
/// ``expand(_:skill:)`` is what Crow writes instead. It turns both forms back
/// into the dev-root-relative path the skills always used
/// (`.claude/skills/crow-triage/triage.sh`), because Crow's permission
/// allowlist (`settings.json`) pre-approves those exact strings, and the other
/// harnesses Crow drives (Cursor, Codex, OpenCode) never substitute the
/// variable at all.
public enum SkillDirectory {

    /// The variable Claude Code substitutes with the skill's directory.
    public static let variable = "${CLAUDE_SKILL_DIR}"

    /// Where Crow installs every bundled skill, relative to `{devRoot}`.
    public static let scaffoldRoot = ".claude/skills"

    /// `body` with every `${CLAUDE_SKILL_DIR}` turned into the scaffolded path
    /// of `skill`: `${CLAUDE_SKILL_DIR}/../other/` becomes
    /// `.claude/skills/other/`, and any other `${CLAUDE_SKILL_DIR}` becomes
    /// `.claude/skills/<skill>`. Idempotent: a body with no variable left
    /// passes through unchanged.
    public static func expand(_ body: String, skill: String) -> String {
        body
            .replacingOccurrences(of: variable + "/../", with: scaffoldRoot + "/")
            .replacingOccurrences(of: variable, with: scaffoldRoot + "/" + skill)
    }
}
