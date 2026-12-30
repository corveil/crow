import Foundation

/// Whether Antigravity is signed in, as `agy` itself says (crow#2044, ADR
/// 0050): crowd's host check runs the runtime bundle's `node agent-runner.mjs
/// --antigravity-account <agy>`, which runs `agy login --status` and reads its
/// exit code. Crow never asks `agy` for a token or a key, never reads its
/// files, and keeps nothing it prints about the account.
public struct AntigravityAccountStatus: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case signedIn = "signed_in"
        case signedOut = "signed_out"
    }

    /// Nil when the probe couldn't ask Antigravity; ``problem`` says why.
    public var state: State?
    public var problem: String?
    public var checkedAt: Date

    /// What the operator runs to sign in. Crow never runs it.
    public static let signInCommand = "agy login"

    public init(state: State?, problem: String? = nil, checkedAt: Date) {
        self.state = state
        self.problem = problem
        self.checkedAt = checkedAt
    }

    /// The status line this adds to the host check's warnings, nil when there
    /// is nothing to say. Signed out is a warning only: `agy` also runs on an
    /// API key of the user's own, which this check doesn't look for.
    public var warning: String? {
        switch state {
        case .signedOut?:
            "Antigravity isn't signed in: run `\(Self.signInCommand)` in a terminal. An API key of your own needs no sign-in."
        case nil: "Crow couldn't ask Antigravity whether it's signed in: \(problem ?? "it didn't answer.")"
        case .signedIn?: nil
        }
    }

    /// The probe's answer: its last line that is an `antigravity_account`
    /// object. A run that printed none (it timed out, or the bundle has no
    /// probe) is a problem, not a state.
    public init(probeOutput: String, checkedAt: Date) {
        for line in probeOutput.split(whereSeparator: \.isNewline).reversed() where line.first == "{" {
            guard let answer = try? JSONDecoder().decode(ProbeAnswer.self, from: Data(line.utf8)),
                  answer.type == "antigravity_account" else { continue }
            if answer.ok == true, let state = answer.state.flatMap(State.init(rawValue:)) {
                self.init(state: state, checkedAt: checkedAt)
            } else {
                self.init(state: nil, problem: answer.problem ?? "Antigravity didn't say.", checkedAt: checkedAt)
            }
            return
        }
        self.init(state: nil, problem: "the runtime bundle's sign-in check didn't answer.", checkedAt: checkedAt)
    }

    private struct ProbeAnswer: Decodable {
        var type: String?
        var ok: Bool?
        var state: String?
        var problem: String?
    }
}
