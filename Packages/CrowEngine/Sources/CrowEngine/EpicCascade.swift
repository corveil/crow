import Foundation

/// An epic's cascade, as a start asks for it: the flags `/crow-cascade-epic`
/// takes after the epic's URL (its **Input** section). They go into the cascade
/// session's first prompt, so anything else is refused, not passed on.
public struct EpicCascade: Equatable, Sendable {
    public struct Invalid: Error, Equatable, Sendable {
        public var message: String
    }

    /// The flags, checked, in the order given.
    public let flags: [String]

    static let known = "--gate human|auto, --reviewer <login>, --wave <n>, --dry-run, --explore and --no-comment"

    public init(flags text: String = "") throws {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)[...]
        var seen: Set<String> = []
        var flags: [String] = []
        while let flag = words.popFirst() {
            func value(_ expected: String, _ valid: (String) -> Bool) throws -> String {
                guard let value = words.popFirst(), valid(value) else {
                    throw Invalid(message: "\(flag) needs \(expected)")
                }
                return value
            }
            switch flag {
            case "--gate": flags += [flag, try value("human or auto") { ["human", "auto"].contains($0) }]
            case "--reviewer": flags += [flag, try value("a GitHub login", StartWork.isSafeLogin)]
            case "--wave": flags += [flag, try value("a wave number") { Int($0).map { (1...999).contains($0) } ?? false }]
            case "--dry-run", "--explore", "--no-comment": flags.append(flag)
            default: throw Invalid(message: "\(flag.prefix(60)) isn't a cascade flag. It takes \(Self.known)")
            }
            guard seen.insert(flag).inserted else { throw Invalid(message: "\(flag) is given twice") }
        }
        self.flags = flags
    }

    /// The skill command this start stands for.
    public func command(url: String) -> String {
        (["/crow-cascade-epic", url] + flags).joined(separator: " ")
    }
}
