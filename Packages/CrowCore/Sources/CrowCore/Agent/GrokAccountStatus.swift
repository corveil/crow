import Foundation

/// Whether Grok Build is signed in, as Grok itself reports it (crow#2042,
/// ADR 0050): crowd's host check runs the runtime bundle's `node
/// agent-runner.mjs --grok-account <grok>`, which starts a `grok agent stdio`,
/// reads the ways to sign in that it lists, and ends it. Only their names are
/// read. Crow never asks Grok for a token or a key, and never reads its
/// `auth.json`.
public struct GrokAccountStatus: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case signedIn = "signed_in"
        /// No stored sign-in, but a key in the environment or Grok's config.
        case environment
        case signedOut = "signed_out"
    }

    /// Nil when the probe couldn't ask Grok; ``problem`` says why.
    public var state: State?
    public var problem: String?
    public var checkedAt: Date

    /// What the operator runs to sign in. Crow never runs it.
    public static let signInCommand = "grok login"

    public init(state: State?, problem: String? = nil, checkedAt: Date) {
        self.state = state
        self.problem = problem
        self.checkedAt = checkedAt
    }

    /// The status line this adds to the host check's warnings, nil when there
    /// is nothing to say. Signed out is a warning only: a workspace's gateway,
    /// or a model of the user's own with its own key, needs no sign-in.
    public var warning: String? {
        switch state {
        case .signedOut?:
            "Grok Build isn't signed in: run `\(Self.signInCommand)` in a terminal. "
                + "A workspace with a gateway, or a model in your Grok config with its own key, needs no sign-in."
        case nil: "Crow couldn't ask Grok Build whether it's signed in: \(problem ?? "it didn't answer.")"
        case .signedIn?, .environment?: nil
        }
    }

    /// The probe's answer: its last line that is a `grok_account` object. A
    /// run that printed none (it timed out, or the bundle has no probe) is a
    /// problem, not a state.
    public init(probeOutput: String, checkedAt: Date) {
        for line in probeOutput.split(whereSeparator: \.isNewline).reversed() where line.first == "{" {
            guard let answer = try? JSONDecoder().decode(ProbeAnswer.self, from: Data(line.utf8)),
                  answer.type == "grok_account" else { continue }
            if answer.ok == true, let state = answer.state.flatMap(State.init(rawValue:)) {
                self.init(state: state, checkedAt: checkedAt)
            } else {
                self.init(state: nil, problem: answer.problem ?? "Grok Build didn't say.", checkedAt: checkedAt)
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
