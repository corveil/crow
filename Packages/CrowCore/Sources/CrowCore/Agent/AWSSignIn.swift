import Foundation

/// The pure rules behind noticing an AWS sign-in (crow#2014): which profile
/// names and account numbers Crow takes, what an answer from the AWS CLI
/// means, which sign-in links Crow will show, and what a waiting session is
/// told.
///
/// Crow never reads, stores or sends an AWS credential. It runs `aws sts
/// get-caller-identity` and `aws sso login` unmodified and keeps only the
/// account number and whether it worked. What the CLI printed is read here to
/// say which plain message fits, then dropped: it can hold an ARN or a
/// one-time code.
public enum AWSSignIn {
    // MARK: - Names

    /// A profile name Crow will pass to `aws --profile`, trimmed, or nil.
    /// Never one that starts with `-`, which the CLI could read as an option,
    /// nor one with a quote or a backtick, which would end the quote a notice
    /// puts it in.
    public static func profileName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.@+:/ -]{0,127}\z"#, options: .regularExpression) != nil
        else { return nil }
        return name
    }

    /// An AWS account number: 12 digits, however they were grouped.
    public static func accountNumber(_ raw: String) -> String? {
        let digits = raw.filter { !$0.isWhitespace && $0 != "-" }
        guard digits.range(of: #"^[0-9]{12}\z"#, options: .regularExpression) != nil else { return nil }
        return digits
    }

    public static let maxSteps = 50
    public static let maxStepLength = 200

    /// The steps a session names, each on one line, without empty ones or
    /// repeats. Nil when none is left or there are too many.
    public static func steps(_ raw: [String]) -> [String]? {
        var out: [String] = []
        for step in raw {
            let flat = step.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
            let text = flat.count > maxStepLength ? String(flat.prefix(maxStepLength - 1)) + "…" : flat
            if !text.isEmpty, !out.contains(text) { out.append(text) }
        }
        return out.isEmpty || out.count > maxSteps ? nil : out
    }

    public static let badProfileMessage =
        "profile must be an AWS profile name: letters, digits, spaces and _ . @ + : / - (at most 128 characters)"
    public static let badAccountMessage = "account must be the 12-digit AWS account number the profile should reach"
    public static let badStepsMessage = "name 1 to \(maxSteps) steps that wait on the sign-in"

    // MARK: - Asking

    /// What `aws sts get-caller-identity` said, without anything it printed
    /// but the account number.
    public enum Answer: Sendable, Equatable {
        case signedIn(account: String)
        case signedOut
        /// The AWS CLI has no profile by that name.
        case noProfile
        /// No `aws` on this machine.
        case noCLI
        /// It didn't answer in time, or couldn't reach AWS.
        case noAnswer
        /// It failed for another reason.
        case failed
    }

    /// `aws sts get-caller-identity` for one profile. `--query Account` keeps
    /// the ARN and the user id out of the output altogether.
    public static func askArguments(profile: String) -> [String] {
        ["sts", "get-caller-identity", "--profile", profile, "--query", "Account", "--output", "text"]
    }

    /// `output` is stdout and stderr together.
    public static func answer(exitCode: Int32?, timedOut: Bool, output: String) -> Answer {
        if timedOut { return .noAnswer }
        guard let exitCode else { return .failed }
        if exitCode == 0 {
            // A warning can sit beside the answer: take the line that is an account.
            let account = output.split(whereSeparator: \.isNewline).lazy.compactMap { line -> String? in
                let text = line.trimmingCharacters(in: .whitespaces)
                return text.count == 12 ? accountNumber(text) : nil
            }.first
            return account.map { .signedIn(account: $0) } ?? .failed
        }
        if isMissingProfile(output) { return .noProfile }
        if isUnreachable(output) { return .noAnswer }
        if matches(output, [
            "expired", "sso session", "sso login", "sso token", "unable to locate credentials", "invalidclienttokenid",
            "unrecognizedclientexception", "could not be refreshed", "refresh failed", "aws login",
        ]) { return .signedOut }
        return .failed
    }

    static func isMissingProfile(_ output: String) -> Bool {
        matches(output, ["config profile"]) && matches(output, ["could not be found"])
    }

    static func isUnreachable(_ output: String) -> Bool {
        matches(output, ["could not connect to the endpoint", "connect timeout", "read timeout",
                         "connection was closed", "failed to connect to proxy"])
    }

    private static func matches(_ output: String, _ needles: [String]) -> Bool {
        let text = output.lowercased()
        return needles.contains { text.contains($0) }
    }

    /// The base environment for `aws`: no credentials or profile from the
    /// login shell, so the answer is about the named profile, and nothing
    /// that would wait for a key press.
    public static func environment(_ base: [String: String]) -> [String: String] {
        var env = base
        for key in ["AWS_PROFILE", "AWS_DEFAULT_PROFILE", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY",
                    "AWS_SESSION_TOKEN", "AWS_SECURITY_TOKEN"] {
            env[key] = nil
        }
        env["AWS_PAGER"] = ""
        env["AWS_CLI_AUTO_PROMPT"] = "off"
        return env
    }

    // MARK: - Where a profile stands

    /// Where a profile stands against the account the operator gave it.
    public enum Standing: Sendable, Equatable {
        /// The operator hasn't added the profile, so Crow asks nothing.
        case notAdded
        /// Not asked yet.
        case unknown
        case signedIn
        /// Signed in, to another account than the expected one.
        case otherAccount(found: String)
        case signedOut
        case noProfile
        case noCLI
        case noAnswer
        case failed

        public init(answer: Answer?, expected: String) {
            switch answer {
            case nil: self = .unknown
            case .signedIn(let account): self = account == expected ? .signedIn : .otherAccount(found: account)
            case .signedOut: self = .signedOut
            case .noProfile: self = .noProfile
            case .noCLI: self = .noCLI
            case .noAnswer: self = .noAnswer
            case .failed: self = .failed
            }
        }

        /// The state on the wire.
        public var state: String {
            switch self {
            case .notAdded: "not_added"
            case .unknown: "unknown"
            case .signedIn: "signed_in"
            case .otherAccount: "other_account"
            case .signedOut: "signed_out"
            case .noProfile: "no_profile"
            case .noCLI: "no_cli"
            case .noAnswer: "no_answer"
            case .failed: "failed"
            }
        }

        public var foundAccount: String? {
            if case .otherAccount(let found) = self { return found }
            return nil
        }

        /// What it means, for the operator and the agent alike.
        public func message(profile: String, expected: String?) -> String {
            switch self {
            case .notAdded:
                "AWS profile \(profile) isn't added to Crow yet, so Crow hasn't checked it. The operator adds it once, "
                    + "with its account number, in Settings → Integrations → AWS."
            case .unknown: "Crow hasn't checked AWS profile \(profile) yet."
            case .signedIn: "AWS profile \(profile) is signed in to the expected account."
            case .otherAccount(let found):
                "AWS profile \(profile) is signed in to account \(found)"
                    + (expected.map { ", not the expected \($0)." } ?? ", not the expected one.")
                    + " Sign in to the right account, or correct the number in Settings → Integrations → AWS."
            case .signedOut: "AWS profile \(profile) is signed out."
            case .noProfile:
                "The AWS CLI has no profile named \(profile) on this machine. Set it up with "
                    + "`aws configure sso --profile \(quotedArgument(profile))`."
            case .noCLI: noCLIMessage
            case .noAnswer: "AWS didn't answer for profile \(profile). Crow asks again within a minute."
            case .failed: "Crow couldn't tell whether AWS profile \(profile) is signed in. Run "
                + "`aws sts get-caller-identity --profile \(quotedArgument(profile))` in a terminal to see why."
            }
        }
    }

    public static let noCLIMessage = "The AWS CLI (`aws`) wasn't found on this machine. Install it, then try again."

    static func quotedArgument(_ name: String) -> String { name.contains(" ") ? "\"\(name)\"" : name }

    // MARK: - Signing in

    public enum Mode: String, Sendable, CaseIterable {
        /// The AWS CLI opens this machine's browser and hears back from it.
        case browser
        /// A link and a code that work on any device; nothing opens here.
        case device
    }

    public static func loginArguments(profile: String, mode: Mode) -> [String] {
        ["sso", "login", "--profile", profile] + (mode == .device ? ["--use-device-code", "--no-browser"] : [])
    }

    /// The hosts a sign-in link may point at: AWS's own.
    static func isSignInHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return ["amazonaws.com", "amazonaws.com.cn", "amazonaws.eu", "awsapps.com", "awsapps.cn", "aws"]
            .contains { host.hasSuffix("." + $0) }
    }

    /// The trimmed link when Crow will show it: https, one of AWS's hosts, no
    /// user name or password in it, no whitespace.
    public static func signInURL(_ value: String) -> String? {
        let link = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.hasPrefix("https://"), link.count <= 16_384, !link.contains(where: \.isWhitespace),
              let parts = URLComponents(string: link), (parts.user ?? "").isEmpty, (parts.password ?? "").isEmpty,
              let host = parts.host, isSignInHost(host) else { return nil }
        return link
    }

    /// The link and the code out of what `aws sso login` prints, line by line.
    public struct LoginOutput: Sendable, Equatable {
        public private(set) var link: String?
        public private(set) var code: String?
        /// The link with the code already filled in, when the CLI prints one.
        private var filled: String?

        public init() {}

        public mutating func read(_ line: String) {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = AWSSignIn.signInURL(text) {
                if link == nil { link = url } else if url.contains("user_code=") { filled = url }
            } else if link != nil, code == nil,
                      text.range(of: #"^[A-Za-z0-9]{3,8}(-[A-Za-z0-9]{3,8}){1,3}\z"#, options: .regularExpression) != nil {
                code = text
            }
        }

        /// The link to open: the one with the code filled in when there is one.
        public var best: String? { filled ?? link }
        /// Nothing more to wait for.
        public var isComplete: Bool { filled != nil && code != nil }
    }

    public static let flowLifetime: Duration = .seconds(600)

    /// Why a sign-in ended without signing in.
    public enum LoginProblem: Sendable, Equatable {
        case noCLI, noProfile, noSSO, oldCLI, noAnswer, cancelled, timedOut, noLink, failed

        /// `output` is what the CLI printed, read for the reason and dropped.
        public init(output: String) {
            if AWSSignIn.isMissingProfile(output) {
                self = .noProfile
            } else if AWSSignIn.matches(output, ["aws configure sso", "sso configuration values",
                                                 "sso-session does not exist"]) {
                self = .noSSO
            } else if AWSSignIn.matches(output, ["unknown options", "invalid choice"]) {
                self = .oldCLI
            } else if AWSSignIn.isUnreachable(output) {
                self = .noAnswer
            } else if AWSSignIn.matches(output, ["pending authorization", "authorization to retrieve an sso token has expired"]) {
                self = .timedOut
            } else {
                self = .failed
            }
        }

        public func message(profile: String) -> String {
            switch self {
            case .noCLI: AWSSignIn.noCLIMessage
            case .noProfile: Standing.noProfile.message(profile: profile, expected: nil)
            case .noSSO:
                "AWS profile \(profile) has no SSO sign-in set up. Set it up in a terminal with "
                    + "`aws configure sso --profile \(AWSSignIn.quotedArgument(profile))`."
            case .oldCLI: "This AWS CLI is too old for this sign-in. Update it to 2.22 or newer, then try again."
            case .noAnswer: "The AWS CLI couldn't reach AWS. Check the connection, then sign in again."
            case .cancelled: "The sign-in was cancelled. Start it again when you're ready."
            case .timedOut: "The sign-in wasn't finished in time. Start it again."
            case .noLink: "The AWS CLI stopped before it showed a sign-in link. Start the sign-in again."
            case .failed: "The AWS CLI couldn't finish the sign-in. Start it again."
            }
        }
    }

    // MARK: - Telling the session

    /// The one message a waiting session gets: what it can run now. One line,
    /// and a trailing newline, which submits it in a terminal.
    public static func notice(profile: String, steps: [String]) -> String {
        "[crow] AWS profile `\(profile)` is signed in to the expected account. "
            + "You can now run what waited on it: \(steps.joined(separator: "; ")).\n"
    }
}

/// An AWS profile the operator added, and the account it should reach.
public struct AWSProfile: Codable, Sendable, Equatable {
    public var name: String
    public var account: String

    public init(name: String, account: String) {
        self.name = name
        self.account = account
    }
}

/// A session waiting for a sign-in to one AWS profile.
public struct AWSSignInWait: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var profile: String
    public var steps: [String]
    public var since: Date
    /// The id its message goes under, so a runner that took it once applies
    /// it once, across a restart too. New whenever the steps change.
    public var messageID: UUID

    public init(sessionID: UUID, profile: String, steps: [String], since: Date, messageID: UUID = UUID()) {
        self.sessionID = sessionID
        self.profile = profile
        self.steps = steps
        self.since = since
        self.messageID = messageID
    }
}
