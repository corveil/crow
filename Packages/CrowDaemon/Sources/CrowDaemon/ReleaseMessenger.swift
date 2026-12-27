import CrowCore
import CrowEngine
import Foundation

/// Tells a release's session what the operator did on its card, and how a tag
/// ended (crow#2018): one message each, under the same holds as a child notice.
/// The messages wait in the release's record, so a restart loses none.
///
/// Nothing runs while no message waits: it is told when a record was written,
/// and looks again on its own only while a session can't take its message.
@MainActor
final class ReleaseMessenger {
    typealias Readiness = @MainActor (UUID) -> ChildNoticeController.Readiness

    static let retry: TimeInterval = 15
    static let maxRetry: TimeInterval = 300

    private let releases: ReleaseRPC
    private let router: AgentInputRouter
    private let readiness: Readiness
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let log: @MainActor (String) -> Void
    /// Sent, also when the record couldn't be written after it.
    private var sent: Set<UUID> = []
    private var failures: [UUID: Int] = [:]
    private var held: [UUID: String] = [:]
    private var pass: Task<Void, Never>?
    private var again = false
    private var timer: Task<Void, Never>?

    init(
        releases: ReleaseRPC, router: AgentInputRouter, readiness: @escaping Readiness,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        log: @escaping @MainActor (String) -> Void = { CrowLog.info($0) }
    ) {
        self.releases = releases
        self.router = router
        self.readiness = readiness
        self.sleep = sleep
        self.log = log
    }

    /// A record was written, or Crow just started.
    func kick() {
        again = true
        guard pass == nil else { return }
        pass = Task {
            while again {
                again = false
                await deliverWaiting()
            }
            pass = nil
        }
    }

    /// For tests: until it has nothing it can do now.
    func idle() async { while let pass { await pass.value } }

    private func deliverWaiting() async {
        let releases = releases
        let waiting = await Task.detached { releases.pendingMessages() }.value
        var wait: TimeInterval?
        for (session, release, message) in waiting {
            if sent.contains(message.id) {
                releases.messageDone(release, message.id)
                continue
            }
            switch readiness(session) {
            case .drop(let why):
                log("[release] session \(session.uuidString) isn't told about \(release): \(why)")
                releases.messageDone(release, message.id)
            case .hold(let why):
                note(message.id, session, release, why)
                wait = min(wait ?? Self.retry, Self.retry)
            case .ready:
                if let delay = await send(message, to: session, about: release) { wait = min(wait ?? delay, delay) }
            }
        }
        timer?.cancel()
        timer = wait.map { seconds in
            Task { [weak self, sleep] in
                await sleep(seconds)
                if !Task.isCancelled { self?.kick() }
            }
        }
    }

    /// How long to wait before the next try; nil when it went.
    private func send(_ message: ReleaseMessage, to session: UUID, about release: String) async -> TimeInterval? {
        do {
            try await router.deliver(
                sessionID: session, text: message.text, mode: .queue, origin: .releaseCard, commandID: message.id)
        } catch AgentInputError.requestPending, AgentInputError.runnerDetached {
            return Self.retry // Came up since the check; it clears on its own.
        } catch {
            if case AgentInputError.runtimeRefused = error { releases.renewMessage(release, message.id) }
            let count = (failures[session] ?? 0) + 1
            failures[session] = count
            log("[release] session \(session.uuidString) wasn't told about \(release) (attempt \(count)): \(error.localizedDescription)")
            return min(Self.retry * Double(count), Self.maxRetry)
        }
        failures[session] = nil
        held[message.id] = nil
        // First in memory: a record that can't be written doesn't send it twice.
        sent.insert(message.id)
        releases.messageDone(release, message.id)
        log("[release] told session \(session.uuidString) about \(release)")
        return nil
    }

    private func note(_ message: UUID, _ session: UUID, _ release: String, _ why: String) {
        guard held[message] != why else { return }
        held[message] = why
        log("[release] the message about \(release) waits for session \(session.uuidString): \(why)")
    }
}

/// The messenger needs the releases, and the releases' store tells it of a
/// write: it is put in once both exist.
@MainActor
final class ReleaseMessengerBox {
    var messenger: ReleaseMessenger?

    nonisolated init() {}
}
