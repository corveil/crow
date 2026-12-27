import CrowCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Reading a recipe's version URL (crow#2016), once the operator allowed it
/// for the repo: one plain `GET`, with no cookie, no credential and nothing
/// about the release in it.
enum ReleaseVersionURL {
    /// More than this isn't a version.
    static let maxBytes = 64 * 1024

    /// A redirect is followed only to the same `https` server: the operator
    /// allowed this address, not wherever it points.
    static func mayFollow(from: URL?, to: URL?) -> Bool {
        guard let from, let to, let host = from.host?.lowercased(), !host.isEmpty else { return false }
        return to.scheme?.lowercased() == "https" && to.host?.lowercased() == host
            && (to.port ?? 443) == (from.port ?? 443) && to.user == nil && to.password == nil
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("crow", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The text at `address`, or why there is none.
    static func read(
        _ address: String, configuration: URLSessionConfiguration = .ephemeral, limit: TimeInterval = 15
    ) async -> Result<String, ReleaseError> {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https" else {
            return .failure(ReleaseError("it isn't an https address"))
        }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = limit
        configuration.timeoutIntervalForResource = limit
        return await withCheckedContinuation { continuation in
            let reader = Reader(continuation)
            let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
            session.dataTask(with: request(url)).resume()
            // Lets the task finish, then lets go of the delegate.
            session.finishTasksAndInvalidate()
        }
    }

    /// `URLSession` calls it on its own serial queue, one call at a time.
    private final class Reader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let continuation: CheckedContinuation<Result<String, ReleaseError>, Never>
        private var body = Data()
        private var refusal: String?

        init(_ continuation: CheckedContinuation<Result<String, ReleaseError>, Never>) {
            self.continuation = continuation
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            if ReleaseVersionURL.mayFollow(from: task.originalRequest?.url, to: request.url), let url = request.url {
                completionHandler(ReleaseVersionURL.request(url))
            } else {
                refusal = "it redirects to \(request.url?.host ?? "another address"), which Crow doesn't follow"
                completionHandler(nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard body.count + data.count <= ReleaseVersionURL.maxBytes else {
                refusal = refusal ?? "its answer is longer than \(ReleaseVersionURL.maxBytes / 1024) KB"
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            let result: Result<String, ReleaseError>
            if let refusal {
                result = .failure(ReleaseError(refusal))
            } else if let error {
                result = .failure(ReleaseError(error.localizedDescription))
            } else if !(200..<300).contains(status) {
                result = .failure(ReleaseError("it answered with HTTP \(status)"))
            } else {
                result = .success(String(decoding: body, as: UTF8.self))
            }
            continuation.resume(returning: result)
        }
    }

    // MARK: - What the answer says

    enum Says: Equatable, Sendable {
        case this
        /// Another version or commit; nil when the answer names none.
        case other(String?)
    }

    /// Whether `text`, a version URL's answer, says that `record`'s version
    /// (or commit) is what runs.
    static func says(_ text: String, field: String?, reports: ReleaseCheck.Reports, record: ReleaseRecord) -> Says {
        let found: String?
        if let field {
            found = value(at: field, in: text)
        } else {
            found = nil
            let matches = switch reports {
            case .version: containsVersion(text, record.version)
            case .commit: text.split(whereSeparator: { !$0.isHexDigit }).contains { isCommit(String($0), record.commit) }
            }
            if matches { return .this }
        }
        if let found {
            let matches = switch reports {
            case .version: bare(found) == bare(record.version)
            case .commit: isCommit(found, record.commit)
            }
            if matches { return .this }
        }
        return .other(shown(found ?? (field == nil ? text : nil)))
    }

    /// The text or number at a dotted path of a JSON answer. A number in the
    /// path is a place in a list.
    static func value(at path: String, in text: String) -> String? {
        var here = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        for key in path.split(separator: ".").map(String.init) {
            if let object = here as? [String: Any] {
                here = object[key]
            } else if let list = here as? [Any], let index = Int(key), list.indices.contains(index) {
                here = list[index]
            } else {
                return nil
            }
        }
        if let text = here as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (here as? NSNumber)?.stringValue
    }

    private static func bare(_ version: String) -> String {
        version.first == "v" && version.dropFirst().first?.isNumber == true ? String(version.dropFirst()) : version
    }

    /// `v0.6.0` or `0.6.0` as a whole: not inside `10.6.0`, `0.6.01` or
    /// `0.6.0-rc.1`.
    static func containsVersion(_ text: String, _ version: String) -> Bool {
        let wanted = bare(version)
        var from = text.startIndex
        while let found = text.range(of: wanted, range: from..<text.endIndex) {
            var before = text[..<found.lowerBound]
            if before.last == "v", wanted.first?.isNumber == true { before = before.dropLast() }
            let after = text[found.upperBound...]
            let startsClean = before.last.map { !isPart($0) && $0 != "." && $0 != "-" } ?? true
            let endsClean = switch after.first {
            case nil: true
            case ".": after.dropFirst().first.map { !isPart($0) } ?? true
            case "-", "+": false
            case let next?: !isPart(next)
            }
            if startsClean, endsClean { return true }
            from = text.index(after: found.lowerBound)
        }
        return false
    }

    private static func isPart(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    private static func isCommit(_ text: String, _ commit: String) -> Bool {
        text.count >= 7 && commit.lowercased().hasPrefix(text.lowercased())
    }

    /// One short line of it, or nil: a whole page isn't a version.
    private static func shown(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 100,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return text
    }
}
