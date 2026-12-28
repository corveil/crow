import CrowCore
import CrowIPC
import Foundation

/// How one repo releases (crow#2015, ADR 0046): what a tag starts, which job
/// is the deploy, how to tell what is live, which jobs are known to be red,
/// what is published when nothing deploys, and the lane.
///
/// It is data, never a program. ``ReleaseCheck`` lists every kind of check
/// `crowd` runs, and ``init(json:)`` refuses anything else with a reason: an
/// unknown kind, a shell command, a key it doesn't know. The same reader takes
/// a draft from the CLI and a recipe from disk, so a file edited by hand gets
/// no further than a draft would.
public struct ReleaseRecipe: Equatable, Sendable {
    /// A workflow the tag starts, and what it does, in words.
    public struct Starts: Equatable, Sendable {
        public var workflow: String
        public var does: String
    }

    /// A job that is red on a good release, and why.
    public struct KnownRed: Equatable, Sendable {
        public var workflow: String
        public var job: String
        public var why: String
    }

    /// Empty: a tag starts nothing.
    public var tagStarts: [Starts]
    /// The job that deploys; nil when a release deploys nothing.
    public var deploy: ReleaseCheck?
    /// How to tell which version is live. Empty when `crowd` can't: the
    /// session's agent then looks.
    public var live: [ReleaseCheck]
    public var knownRed: [KnownRed]
    /// What a release with no deploy publishes.
    public var publish: ReleaseCheck?
    /// The production system it shares with other repos: one deploy at a time.
    public var lane: String?
}

extension ReleaseRecipe {
    /// Whether both tell what is live in the same way, so what one showed
    /// still counts under the other. The known red jobs have no part in it.
    func tellsLive(as other: ReleaseRecipe) -> Bool {
        tagStarts.map(\.workflow) == other.tagStarts.map(\.workflow) && deploy == other.deploy && live == other.live
            && publish == other.publish
    }

    /// The addresses its checks read, each once.
    var versionURLs: [String] {
        var found: [String] = []
        for case .versionURL(let url, _, _) in live where !found.contains(url) { found.append(url) }
        return found
    }
}

/// Every kind of check `crowd` runs from a recipe. None of them is a command.
public enum ReleaseCheck: Equatable, Sendable {
    /// A job of a workflow run, by the name GitHub shows.
    case githubJob(workflow: String, job: String)
    /// An `https` address that answers with what is running. `field` is the
    /// dotted path to it in a JSON answer; nil: it is somewhere in the text.
    case versionURL(url: String, field: String?, reports: Reports)
    /// Files on the version's GitHub release. `{version}` stands for the
    /// version without its leading `v`, `{tag}` for the tag.
    case releaseFiles([String])

    /// What a version URL answers with.
    public enum Reports: String, Sendable, CaseIterable {
        case version, commit
    }

    public enum Kind: String, Sendable, CaseIterable {
        case githubJob = "github_job"
        case versionURL = "version_url"
        case releaseFiles = "release_files"
    }

    public var kind: Kind {
        switch self {
        case .githubJob: .githubJob
        case .versionURL: .versionURL
        case .releaseFiles: .releaseFiles
        }
    }
}

// MARK: - Reading

extension ReleaseRecipe {
    /// Reads a recipe, or throws a ``ReleaseError`` that names the field and
    /// what is wrong with it.
    public init(json: JSONValue) throws {
        var fields = try ReleaseRecipeFields(json, at: "the recipe")
        tagStarts = try fields.required("tag_starts").list(at: "tag_starts").map { value, path in
            var item = try ReleaseRecipeFields(value, at: path)
            let starts = Starts(workflow: try item.workflow(), does: try item.text("does"))
            try item.finish()
            return starts
        }
        deploy = try fields.optional("deploy").map { try ReleaseCheck(json: $0, at: "deploy", kinds: [.githubJob]) }
        live = try (fields.optional("live") ?? .array([])).list(at: "live").map { value, path in
            try ReleaseCheck(json: value, at: path, kinds: ReleaseCheck.Kind.allCases)
        }
        knownRed = try (fields.optional("known_red") ?? .array([])).list(at: "known_red").map { value, path in
            var item = try ReleaseRecipeFields(value, at: path)
            let red = KnownRed(workflow: try item.workflow(), job: try item.text("job"), why: try item.text("why"))
            try item.finish()
            return red
        }
        publish = try fields.optional("publish").map {
            try ReleaseCheck(json: $0, at: "publish", kinds: [.releaseFiles])
        }
        lane = try fields.optionalText("lane")
        try fields.finish()
        try checkTogether()
    }

    /// The rules that take more than one field.
    private func checkTogether() throws {
        let started = Set(tagStarts.map(\.workflow))
        guard started.count == tagStarts.count else {
            throw ReleaseError("tag_starts names a workflow twice")
        }
        func requireStarted(_ workflow: String, _ path: String) throws {
            guard started.contains(workflow) else {
                throw ReleaseError("\(path) is in \(workflow), which tag_starts doesn't name: list every workflow a tag starts")
            }
        }
        if case .githubJob(let workflow, _)? = deploy { try requireStarted(workflow, "deploy") }
        for (index, red) in knownRed.enumerated() {
            try requireStarted(red.workflow, "known_red[\(index)]")
            if deploy == .githubJob(workflow: red.workflow, job: red.job) {
                throw ReleaseError("known_red[\(index)] is the deploy job: a red deploy is never a good release")
            }
        }
        for (index, check) in live.enumerated() {
            if case .githubJob(let workflow, _) = check { try requireStarted(workflow, "live[\(index)]") }
        }
        if deploy != nil, publish != nil {
            throw ReleaseError(
                "a recipe has a deploy or a publish, not both: publish is for a repo with no deploy. "
                    + "Put the release's files in live to check them too")
        }
        if deploy == nil, publish == nil, !tagStarts.isEmpty {
            throw ReleaseError(
                "the tag starts \(started.sorted().joined(separator: ", ")), so say which job deploys (deploy) "
                    + "or what is published (publish)")
        }
        if deploy != nil, lane == nil {
            throw ReleaseError(
                "a repo that deploys needs a lane: the production system it deploys to, by the same name "
                    + "in every repo that shares it, such as acme-prod")
        }
        if let lane {
            let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
            guard lane.count <= 60, lane.first != "-", lane.allSatisfy({ allowed.contains($0) }) else {
                throw ReleaseError("lane '\(lane)' must be lowercase letters, digits and hyphens, such as acme-prod")
            }
        }
    }
}

extension ReleaseCheck {
    init(json: JSONValue, at path: String, kinds: [Kind]) throws {
        let takes = kinds.map(\.rawValue).joined(separator: ", ")
        if json.stringValue != nil {
            throw ReleaseError(
                "\(path) is text, and Crow never runs a command from a recipe. Write a check as an object with a "
                    + "kind (\(takes)). What needs a command is for the session's agent to run")
        }
        var fields = try ReleaseRecipeFields(json, at: path)
        let raw = try fields.text("kind")
        guard let kind = Kind(rawValue: raw) else {
            throw ReleaseError(
                "\(path): '\(raw)' isn't a kind of check Crow runs. It takes \(takes), and never runs a command "
                    + "from a recipe. What needs a command is for the session's agent to run")
        }
        guard kinds.contains(kind) else {
            throw ReleaseError("\(path) must be a \(takes) check, not \(raw)")
        }
        switch kind {
        case .githubJob:
            self = .githubJob(workflow: try fields.workflow(), job: try fields.text("job"))
        case .versionURL:
            let url = try Self.validatedURL(try fields.text("url"), at: "\(path).url")
            let field = try fields.optionalText("field")
            let rawReports = try fields.optionalText("reports") ?? Reports.version.rawValue
            guard let reports = Reports(rawValue: rawReports) else {
                throw ReleaseError("\(path).reports must be version or commit, not '\(rawReports)'")
            }
            self = .versionURL(url: url, field: field, reports: reports)
        case .releaseFiles:
            let files = try fields.required("files").list(at: "\(path).files").map { value, path in
                try Self.validatedFile(value, at: path)
            }
            guard !files.isEmpty else { throw ReleaseError("\(path).files is empty: name the files a release has") }
            guard Set(files).count == files.count else { throw ReleaseError("\(path).files names a file twice") }
            self = .releaseFiles(files)
        }
        try fields.finish()
    }

    private static func validatedURL(_ text: String, at path: String) throws -> String {
        guard text.allSatisfy({ $0.isASCII && !$0.isWhitespace && !"{}<>\"'\\^`|".contains($0) }),
              let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty else {
            throw ReleaseError("\(path) isn't a web address: \(text)")
        }
        guard parts.scheme?.lowercased() == "https" else {
            throw ReleaseError("\(path) must be https: \(text)")
        }
        guard parts.user == nil, parts.password == nil else {
            throw ReleaseError("\(path) has a user name or password in it. A recipe holds no secrets")
        }
        return text
    }

    private static func validatedFile(_ value: JSONValue, at path: String) throws -> String {
        let name = try ReleaseRecipeFields.clean(value, at: path)
        let bare = name.replacingOccurrences(of: "{version}", with: "").replacingOccurrences(of: "{tag}", with: "")
        guard !bare.contains(where: { "/\\{}".contains($0) }) else {
            throw ReleaseError(
                "\(path): '\(name)' must be a file name. {version} and {tag} are the only placeholders")
        }
        return name
    }
}

/// One JSON object of a recipe, read field by field. ``finish()`` refuses what
/// nobody read, so a key Crow doesn't know is never silently ignored.
private struct ReleaseRecipeFields {
    static let maxText = 500
    static let maxList = 50

    private let path: String
    private var rest: [String: JSONValue]

    init(_ value: JSONValue, at path: String) throws {
        guard let object = value.objectValue else { throw ReleaseError("\(path) must be a JSON object") }
        self.path = path
        rest = object
    }

    private func name(_ key: String) -> String { path == "the recipe" ? key : "\(path).\(key)" }

    /// The field, or nil when it is missing or null.
    mutating func optional(_ key: String) throws -> JSONValue? {
        guard let value = rest.removeValue(forKey: key), value != .null else { return nil }
        return value
    }

    mutating func required(_ key: String) throws -> JSONValue {
        guard let value = try optional(key) else { throw ReleaseError("\(name(key)) is missing") }
        return value
    }

    mutating func text(_ key: String) throws -> String {
        try Self.clean(try required(key), at: name(key))
    }

    mutating func optionalText(_ key: String) throws -> String? {
        try optional(key).map { try Self.clean($0, at: name(key)) }
    }

    /// A workflow file in `.github/workflows`, by its name.
    mutating func workflow() throws -> String {
        let raw = try text("workflow")
        let folder = ".github/workflows/"
        let file = raw.hasPrefix(folder) ? String(raw.dropFirst(folder.count)) : raw
        guard file.hasSuffix(".yml") || file.hasSuffix(".yaml"),
              file.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else {
            throw ReleaseError("\(name("workflow")) must be a file in .github/workflows, such as release.yml, not '\(raw)'")
        }
        return file
    }

    func finish() throws {
        guard let key = rest.keys.sorted().first else { return }
        throw ReleaseError("\(name(key)) isn't part of a recipe. Crow refuses what it doesn't know instead of ignoring it")
    }

    static func clean(_ value: JSONValue, at path: String) throws -> String {
        guard let raw = value.stringValue else { throw ReleaseError("\(path) must be text") }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReleaseError("\(path) is empty") }
        guard text.count <= maxText else { throw ReleaseError("\(path) is longer than \(maxText) characters") }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ReleaseError("\(path) must be one line of plain text")
        }
        return text
    }
}

private extension JSONValue {
    func list(at path: String) throws -> [(JSONValue, String)] {
        guard let items = arrayValue else { throw ReleaseError("\(path) must be a list") }
        guard items.count <= ReleaseRecipeFields.maxList else {
            throw ReleaseError("\(path) has more than \(ReleaseRecipeFields.maxList) entries")
        }
        return items.enumerated().map { ($1, "\(path)[\($0)]") }
    }
}

// MARK: - Writing

extension ReleaseRecipe {
    /// Every field, so a reader sees what the recipe leaves empty.
    public var json: JSONValue {
        .object([
            "tag_starts": .array(tagStarts.map { .object(["workflow": .string($0.workflow), "does": .string($0.does)]) }),
            "deploy": deploy?.json ?? .null,
            "live": .array(live.map(\.json)),
            "known_red": .array(knownRed.map {
                .object(["workflow": .string($0.workflow), "job": .string($0.job), "why": .string($0.why)])
            }),
            "publish": publish?.json ?? .null,
            "lane": lane.map(JSONValue.string) ?? .null,
        ])
    }
}

extension ReleaseCheck {
    var json: JSONValue {
        var object: [String: JSONValue] = ["kind": .string(kind.rawValue)]
        switch self {
        case .githubJob(let workflow, let job):
            object["workflow"] = .string(workflow)
            object["job"] = .string(job)
        case .versionURL(let url, let field, let reports):
            object["url"] = .string(url)
            object["field"] = field.map(JSONValue.string) ?? .null
            object["reports"] = .string(reports.rawValue)
        case .releaseFiles(let files):
            object["files"] = .array(files.map(JSONValue.string))
        }
        return .object(object)
    }
}

extension ReleaseRecipe: Codable {
    public init(from decoder: Decoder) throws {
        try self.init(json: try JSONValue(from: decoder))
    }

    public func encode(to encoder: Encoder) throws {
        try json.encode(to: encoder)
    }
}

// MARK: - The recipe's versions

/// Every version of one repo's recipe, oldest first. A change adds a version
/// and never edits one, so a record's `recipe_version` always says what its
/// release was planned with, and an approval of one version never covers the
/// next: a changed recipe is a draft again.
public struct ReleaseRecipeHistory: Codable, Equatable, Sendable {
    public struct Version: Codable, Equatable, Sendable {
        public var version: Int
        public var recipe: ReleaseRecipe
        public var savedAt: Date
        /// The session that wrote it; nil outside one.
        public var session: String?
        /// Set when the operator approves it on a release's card (#2018).
        public var approved: Approval?

        public var isDraft: Bool { approved == nil }

        enum CodingKeys: String, CodingKey {
            case version, recipe, savedAt = "saved_at", session, approved
        }
    }

    public struct Approval: Codable, Equatable, Sendable {
        public var by: String
        public var at: Date

        public init(by: String, at: Date) {
            self.by = by
            self.at = at
        }
    }

    /// Raise it for any key or kind of check a recipe gains, an optional one
    /// too: ``ReleaseRecipe`` refuses what it doesn't know, so an older `crowd`
    /// would move the file aside as damaged. It leaves a newer schema alone.
    public static let currentSchema = 1

    public var schema: Int
    public var repo: String
    public var versions: [Version]

    public init(repo: String) {
        schema = Self.currentSchema
        self.repo = repo
        versions = []
    }

    public var current: Version? { versions.last }

    public func version(_ number: Int) -> Version? { versions.first { $0.version == number } }

    /// Adds `recipe` as a draft. The same recipe again changes nothing, so an
    /// approved one stays approved. False when nothing changed.
    mutating func save(_ recipe: ReleaseRecipe, at now: Date, session: String?) -> Bool {
        guard recipe != current?.recipe else { return false }
        versions.append(Version(version: (current?.version ?? 0) + 1, recipe: recipe, savedAt: now, session: session))
        return true
    }
}
