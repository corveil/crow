import CrowCore
import CrowEngine
import Foundation

/// Tells a release's session what the operator did on its card, and how a tag
/// ended (crow#2018): one message each, under the same holds as a child notice.
/// The messages wait in the release's record, so a restart loses none.
///
/// When the session is archived or gone and other releases wait for this one, the
/// primary Manager is told: the release's card shows there (crow#2019).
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
    private let now: @MainActor () -> Date
    private let log: @MainActor (String) -> Void
    /// Sent, also when the record couldn't be written after it.
    private var sent: Set<UUID> = []
    /// Each release whose message failed, and when it may be tried again.
    /// Whatever writes a record starts a pass, a refusal included, so the timer
    /// alone holds nothing back.
    private var failures: [String: (count: Int, retryAt: Date)] = [:]
    private var held: [UUID: String] = [:]
    private var pass: Task<Void, Never>?
    private var again = false
    private var timer: Task<Void, Never>?

    init(
        releases: ReleaseRPC, router: AgentInputRouter, readiness: @escaping Readiness,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        now: @escaping @MainActor () -> Date = { Date() },
        log: @escaping @MainActor (String) -> Void = { CrowLog.info($0) }
    ) {
        self.releases = releases
        self.router = router
        self.readiness = readiness
        self.sleep = sleep
        self.now = now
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
        for pending in waiting {
            let (release, message) = (pending.release, pending.message)
            if sent.contains(message.id) {
                releases.messageDone(release, message.id)
                continue
            }
            if let retry = failures[release]?.retryAt, now() < retry {
                let left = max(0.1, retry.timeIntervalSince(now()))
                wait = min(wait ?? left, left)
                continue
            }
            var session = pending.session ?? AppState.managerSessionID
            var ready = pending.session.map(readiness) ?? .drop("it has none")
            if case .drop = ready, pending.holdsLane {
                session = AppState.managerSessionID
                ready = readiness(session)
            }
            switch ready {
            case .drop(let why):
                log("[release] session \(session.uuidString) isn't told about \(release): \(why)")
                failures[release] = nil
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
            let count = (failures[release]?.count ?? 0) + 1
            let delay = min(Self.retry * Double(count), Self.maxRetry)
            failures[release] = (count, now().addingTimeInterval(delay))
            if case AgentInputError.runtimeRefused = error { releases.renewMessage(release, message.id) }
            log("[release] session \(session.uuidString) wasn't told about \(release) (attempt \(count)): \(error.localizedDescription)")
            return delay
        }
        failures[release] = nil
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
