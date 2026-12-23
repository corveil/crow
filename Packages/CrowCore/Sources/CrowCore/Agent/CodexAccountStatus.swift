import Foundation

/// Codex's sign-in and plan usage, as Codex itself reports them (crow#1875,
/// ADR 0042 decision 8): crowd's host check runs the runtime bundle's
/// `node agent-runner.mjs --codex-account <codex>`, which asks a `codex
/// app-server` of its own `account/read` and, for a ChatGPT sign-in,
/// `account/rateLimits/read`. Crow never reads Codex's credential files and
/// never signs Codex in: signed out, status says to run `codex login`.
public struct CodexAccountStatus: Sendable, Equatable {
    /// What `account/read` said.
    public enum State: String, Sendable, Equatable {
        case signedIn = "signed_in"
        /// No account, and the provider needs an OpenAI sign-in.
        case signedOut = "signed_out"
        /// No account, and the configured provider needs none (an API key
        /// of its own).
        case notRequired = "not_required"
    }

    /// Nil when the probe couldn't ask Codex; ``problem`` says why.
    public var state: State?
    /// The sign-in's kind, as Codex names it: `chatgpt`, `apiKey`, …
    public var method: String?
    /// The ChatGPT plan (`plus`, `pro`, …), when Codex names one.
    public var planType: String?
    /// The plan's windows the probe read (`five_hour`, `seven_day`), nil when
    /// it read none: signed out, an API key, or the read failed.
    public var rateLimits: [AgentRuntimeRateLimit]?
    public var problem: String?
    public var checkedAt: Date

    public init(
        state: State?, method: String? = nil, planType: String? = nil, rateLimits: [AgentRuntimeRateLimit]? = nil,
        problem: String? = nil, checkedAt: Date
    ) {
        self.state = state
        self.method = method
        self.planType = planType
        self.rateLimits = rateLimits
        self.problem = problem
        self.checkedAt = checkedAt
    }

    /// Whether the account has plan windows at all: a ChatGPT sign-in. Signed
    /// out, or on an API key, there is no plan whose usage to show, so
    /// windows seen before (another sign-in's) no longer apply.
    public var hasPlanWindows: Bool { state == .signedIn && method == "chatgpt" }

    /// What status says while Codex is signed out.
    public static let signedOutWarning =
        "Codex isn't signed in: run `codex login` in a terminal. Crow doesn't sign Codex in or read its credentials."

    /// The status line this adds to the host check's warnings, nil when
    /// there is nothing to say.
    public var warning: String? {
        if state == .signedOut { return Self.signedOutWarning }
        if state == nil { return "Crow couldn't ask Codex whether it's signed in: \(problem ?? "it didn't answer.")" }
        return nil
    }

    /// The probe's answer: its last line that is a `codex_account` object
    /// (Node may print a warning before it). A run that printed none (it
    /// timed out, or the bundle has no probe) is a problem, not a state.
    public init(probeOutput: String, checkedAt: Date) {
        let lines = probeOutput.split(whereSeparator: \.isNewline).reversed()
        for line in lines where line.first == "{" {
            guard let answer = try? JSONDecoder().decode(ProbeAnswer.self, from: Data(line.utf8)),
                  answer.type == "codex_account" else { continue }
            if answer.ok == true, let raw = answer.state, let state = State(rawValue: raw) {
                self.init(
                    state: state, method: answer.method, planType: answer.planType,
                    rateLimits: answer.usage?.rateLimits.flatMap { $0.isEmpty ? nil : $0 }, checkedAt: checkedAt)
            } else {
                self.init(state: nil, problem: answer.problem ?? "Codex didn't say.", checkedAt: checkedAt)
            }
            return
        }
        self.init(state: nil, problem: "the runtime bundle's sign-in check didn't answer.", checkedAt: checkedAt)
    }

    private struct ProbeAnswer: Decodable {
        var type: String?
        var ok: Bool?
        var state: String?
        var method: String?
        var planType: String?
        var usage: Usage?
        var problem: String?

        struct Usage: Decodable {
            var rateLimits: [AgentRuntimeRateLimit]?
            enum CodingKeys: String, CodingKey { case rateLimits = "rate_limits" }
        }

        enum CodingKeys: String, CodingKey {
            case type, ok, state, method, usage, problem
            case planType = "plan_type"
        }
    }
}

/// The latest of Codex's plan windows crowd has seen (crow#1875): the host
/// check's read, merged with every Codex SDK session's rate-limit updates.
/// Codex's `account/rateLimits/updated` is sparse (a window it leaves out
/// keeps its last value), so each window keeps its own newest reading. One
/// account per host, so one ledger: every Codex session on this host shares
/// its `CODEX_HOME` sign-in.
public final class CodexUsageLedger: @unchecked Sendable {
    public struct Reading: Sendable, Equatable {
        public var limit: AgentRuntimeRateLimit
        public var observedAt: Date
    }

    private let lock = NSLock()
    private var readings: [String: Reading] = [:]

    public init() {}

    /// Record `limits`, seen at `at`. A window already read later keeps its
    /// reading (a late event never rolls one back). A session's update dates
    /// each window by its `observed_at`, when Codex reported it: a runner
    /// re-sends every window it has seen, and a re-sent one isn't newer.
    public func record(_ limits: [AgentRuntimeRateLimit], at: Date) {
        lock.lock()
        defer { lock.unlock() }
        for limit in limits {
            if let current = readings[limit.window], current.observedAt > at { continue }
            readings[limit.window] = Reading(limit: limit, observedAt: at)
        }
    }

    /// Forget every window: the account has none now (signed out, or on an
    /// API key).
    public func clear() {
        lock.withLock { readings.removeAll() }
    }

    /// Every window, Codex's `five_hour` and `seven_day` first, then the
    /// rest by name. Given `now`, a window that has reset by then is left
    /// out: its reading is from before the reset, and Codex counts the window
    /// afresh, so the number and a "limit reached" are both stale (crow#1875).
    /// It comes back with the next reading.
    public func snapshot(at now: Date? = nil) -> [Reading] {
        lock.lock()
        defer { lock.unlock() }
        let order = ["five_hour": 0, "seven_day": 1]
        let current = readings.values.filter { reading in
            guard let now, let resets = reading.limit.resetsAtDate else { return true }
            return resets > now
        }
        return current.sorted {
            let (a, b) = (order[$0.limit.window] ?? 2, order[$1.limit.window] ?? 2)
            return a != b ? a < b : $0.limit.window < $1.limit.window
        }
    }
}
