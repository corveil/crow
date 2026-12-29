import Foundation

/// Whether Crow's OpenCode is signed in, as OpenCode itself reports it
/// (crow#2037, ADR 0050): crowd's host check runs the runtime bundle's `node
/// agent-runner.mjs --opencode-account <opencode>`, which asks an `opencode
/// serve` of its own, on Crow's database, for the providers it is connected
/// to. Crow's OpenCode keeps its sign-ins apart from the user's, so this never
/// reads or copies theirs; it says how to sign in to Crow's.
public struct OpencodeAccountStatus: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        /// A sign-in is stored in Crow's OpenCode database.
        case signedIn = "signed_in"
        /// None is stored, but a provider's key is in the environment.
        case environment
        case signedOut = "signed_out"
    }

    /// A model provider OpenCode is connected to. Never a key.
    public struct Provider: Sendable, Equatable {
        public var name: String
        /// `stored` or `environment`.
        public var source: String
        /// The environment variable that holds its key.
        public var variable: String?

        public init(name: String, source: String, variable: String? = nil) {
            self.name = name
            self.source = source
            self.variable = variable
        }
    }

    /// Nil when the probe couldn't ask OpenCode; ``problem`` says why.
    public var state: State?
    public var providers: [Provider]
    /// The command that signs in to Crow's OpenCode, for a terminal.
    public var signInCommand: String?
    public var problem: String?
    public var checkedAt: Date

    public init(
        state: State?, providers: [Provider] = [], signInCommand: String? = nil, problem: String? = nil, checkedAt: Date
    ) {
        self.state = state
        self.providers = providers
        self.signInCommand = signInCommand
        self.problem = problem
        self.checkedAt = checkedAt
    }

    /// What status says while Crow's OpenCode is signed out. A warning only:
    /// some sessions need no sign-in, and the probe can't see which.
    public static func signedOutWarning(command: String?) -> String {
        "Crow's OpenCode isn't signed in. It keeps its own sign-ins, apart from yours"
            + (command.map { ": run `\($0)` in a terminal." } ?? ".")
            + " A workspace with a gateway, or a provider whose key is in your OpenCode config, needs none."
    }

    /// The status line this adds to the host check's warnings, nil when there
    /// is nothing to say.
    public var warning: String? {
        if state == .signedOut { return Self.signedOutWarning(command: signInCommand) }
        if state == nil {
            return "Crow couldn't ask its OpenCode whether it's signed in: \(problem ?? "it didn't answer.")"
        }
        return nil
    }

    /// The probe's answer: its last line that is an `opencode_account` object
    /// (Node may print a warning before it). A run that printed none (it timed
    /// out, or the bundle has no probe) is a problem, not a state.
    public init(probeOutput: String, checkedAt: Date) {
        for line in probeOutput.split(whereSeparator: \.isNewline).reversed() where line.first == "{" {
            guard let answer = try? JSONDecoder().decode(ProbeAnswer.self, from: Data(line.utf8)),
                  answer.type == "opencode_account" else { continue }
            if answer.ok == true, let state = answer.state.flatMap(State.init(rawValue:)) {
                self.init(
                    state: state,
                    providers: (answer.providers ?? []).map { Provider(name: $0.name, source: $0.source, variable: $0.variable) },
                    signInCommand: answer.signInCommand, checkedAt: checkedAt)
            } else {
                self.init(
                    state: nil, signInCommand: answer.signInCommand, problem: answer.problem ?? "OpenCode didn't say.",
                    checkedAt: checkedAt)
            }
            return
        }
        self.init(state: nil, problem: "the runtime bundle's sign-in check didn't answer.", checkedAt: checkedAt)
    }

    private struct ProbeAnswer: Decodable {
        var type: String?
        var ok: Bool?
        var state: String?
        var providers: [Row]?
        var signInCommand: String?
        var problem: String?

        struct Row: Decodable {
            var name: String
            var source: String
            var variable: String?
        }

        enum CodingKeys: String, CodingKey {
            case type, ok, state, providers, problem
            case signInCommand = "sign_in_command"
        }
    }
}
