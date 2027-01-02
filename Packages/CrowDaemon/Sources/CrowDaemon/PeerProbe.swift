import CrowCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Asks one address whether a Crow answers there (ADR 0055).
///
/// The address may belong to anything, so the question is a plain `GET` with
/// no cookie, no credential and nothing about this machine in it. A redirect
/// isn't followed: the answer has to come from the machine that was asked.
enum PeerProbe {
    enum Answer: Sendable, Equatable {
        case crow(CrowPeerDescriptor)
        /// Something answered, and it isn't a Crow that has the trial on.
        case notCrow
        /// Nothing answered over HTTPS. Why, in a few words.
        case noAnswer(String)
    }

    static let limit: TimeInterval = 5

    /// Nil unless `webURL` is a plain `https` origin.
    /// `selfCheck`: see ``SelfCheck``, for crowd asking its own address.
    static func request(webURL: String, selfCheck: String? = nil) -> URLRequest? {
        guard let origin = try? PublicURL.normalize(webURL),
              let url = URL(string: origin + CrowPeerDescriptor.path) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: limit)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("crow", forHTTPHeaderField: "User-Agent")
        if let selfCheck { request.setValue(selfCheck, forHTTPHeaderField: SelfCheck.header.rawName) }
        return request
    }

    static func read(status: Int, body: Data) -> Answer {
        // The proxy in front of a crowd that is restarting, not another server.
        if (500...599).contains(status) { return .noAnswer("HTTP \(status)") }
        guard status == 200, let found = CrowPeerDescriptor.parse(body) else { return .notCrow }
        return .crow(found)
    }

    static func ask(
        _ webURL: String, selfCheck: String? = nil, configuration: URLSessionConfiguration = .ephemeral
    ) async -> Answer {
        guard let request = request(webURL: webURL, selfCheck: selfCheck) else { return .noAnswer("not an https address") }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = limit
        // The whole exchange, so one that drips can't hold a pass up.
        configuration.timeoutIntervalForResource = limit
        return await withCheckedContinuation { continuation in
            let session = URLSession(configuration: configuration, delegate: Reader(continuation), delegateQueue: nil)
            session.dataTask(with: request).resume()
            // Lets the task finish, then lets go of the delegate.
            session.finishTasksAndInvalidate()
        }
    }

    /// `URLSession` calls it on its own serial queue, one call at a time.
    private final class Reader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let continuation: CheckedContinuation<Answer, Never>
        private var body = Data()
        private var tooLong = false

        init(_ continuation: CheckedContinuation<Answer, Never>) { self.continuation = continuation }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard body.count + data.count <= CrowPeerDescriptor.maxBytes else {
                tooLong = true
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if tooLong {
                continuation.resume(returning: .notCrow)
            } else if let error {
                continuation.resume(returning: .noAnswer(MachineHeartbeatService.describe(error)))
            } else {
                let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                continuation.resume(returning: PeerProbe.read(status: status, body: body))
            }
        }
    }
}
