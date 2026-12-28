import Foundation

/// Why a release value was refused, in words for whoever passed it.
public struct ReleaseError: LocalizedError, Equatable, CustomStringConvertible, Sendable {
    public let description: String
    public var errorDescription: String? { description }

    public init(_ description: String) {
        self.description = description
    }
}

/// Names one release: `owner/name@version`, such as `acme/api@v0.6.0`
/// (crow#2015, ADR 0046).
///
/// The version is the git tag, spelled as it will be pushed. Both parts
/// become a file name, a git ref and a GitHub query, so only characters that
/// are safe in all three are taken.
public struct ReleaseID: Hashable, Sendable, CustomStringConvertible {
    /// `owner/name`, lowercased: GitHub ignores case in it.
    public let repo: String
    public let version: String

    public var description: String { "\(repo)@\(version)" }

    public init(repo: String, version: String) throws {
        self.repo = try Self.validatedRepo(repo)
        self.version = try Self.validatedVersion(version)
    }

    public init(_ text: String) throws {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(
            separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw ReleaseError("'\(text)' doesn't name a release: write owner/name@version, such as acme/api@v0.6.0")
        }
        try self.init(repo: String(parts[0]), version: String(parts[1]))
    }

    public static func validatedRepo(_ text: String) throws -> String {
        let repo = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, repo.count <= 200, parts.allSatisfy({ part in
            part.first != nil && part.first != "-" && part != "." && part != ".."
                && part.allSatisfy { isPlain($0) || "_.-".contains($0) }
        }) else {
            throw ReleaseError("'\(text)' isn't a GitHub repo: write owner/name, such as acme/api")
        }
        return repo
    }

    public static func validatedVersion(_ text: String) throws -> String {
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = version.first, isPlain(first), version.count <= 100,
              version.allSatisfy({ isPlain($0) || "._+-".contains($0) }),
              version.contains(where: \.isNumber),
              // What `git check-ref-format` refuses in the characters left.
              !version.contains(".."), !version.hasSuffix("."), !version.lowercased().hasSuffix(".lock")
        else {
            throw ReleaseError(
                "'\(text)' isn't a version: write the tag as it will be pushed, such as v0.6.0 "
                    + "(letters, digits, . _ + -, with at least one digit)")
        }
        return version
    }

    /// The glob pattern of this version's tags: what comes
    /// before its first digit, then a digit. `v0.6.0` looks for `v[0-9]*`, so
    /// a repo that tags `api-v1.0` and `web-v1.0` keeps the two apart.
    public var tagPattern: String { String(Self.series(of: version)) + "[0-9]*" }

    /// What the versions of one series have in common: all before the first digit.
    public static func series(of version: String) -> Substring { version.prefix { !$0.isNumber } }

    private static func isPlain(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber)
    }
}
