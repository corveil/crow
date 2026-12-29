import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// Dismissing an Inbox card that is no session: what it hides, and when the
/// card comes back.
@Suite("Inbox dismissals")
@MainActor
struct InboxDismissalsTests {
    let store = JSONStore(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("crow-inbox-dismiss-\(UUID().uuidString)"))

    private func at(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }

    private func job(_ id: UUID, _ runs: [(Double, JobRunRecord.Outcome)]) -> InboxDismissals.Job {
        let job = JobConfig(
            id: id, name: "brief", workspace: "", repo: "", prompts: ["p"], schedule: .interval(seconds: 60),
            target: .manager(sessionID: UUID()), runs: runs.map { JobRunRecord(at: at($0.0), outcome: $0.1) })
        return (job, job.failing)
    }

    private func shown(_ job: InboxDismissals.Job) -> Bool {
        InboxDismissals.forgetRecovered([job], store: store)
        return !InboxDismissals.failing([job], dismissed: store.data.inboxDismissals ?? [:]).isEmpty
    }

    @Test func aJobStaysAwayUntilItSucceedsAndFailsAgain() {
        let id = UUID()
        #expect(shown(job(id, [(2, .failed), (1, .failed)])))
        InboxDismissals.dismiss(.failingJob, id: id.uuidString, ids: [], store: store, now: at(3))
        #expect(!shown(job(id, [(2, .failed), (1, .failed)])))
        #expect(!shown(job(id, [(4, .failed), (2, .failed), (1, .failed)])), "the same failures, one more")
        #expect(shown(job(UUID(), [(2, .failed), (1, .failed)])), "another job isn't dismissed")
        #expect(store.data.inboxDismissals?.count == 1, "a job that isn't listed keeps its dismissal")
        #expect(!shown(job(id, [(5, .sent), (4, .failed)])))
        #expect(store.data.inboxDismissals?.isEmpty == true, "a success forgets it")
        #expect(shown(job(id, [(7, .failed), (6, .failed), (5, .sent)])))
    }

    @Test func aReleaseIsMarkedForThatReasonOnly() {
        func rows(_ why: String) -> JSONValue {
            .array([.object(["id": .string("acme/api@v1"), "unreadable": .string(why)]),
                    .object(["id": .string("acme/api@v2"), "headline": .string("Live")])])
        }
        InboxDismissals.dismiss(.release, id: "acme/api@v1", ids: ["damaged"], store: store)
        let dismissed = store.data.inboxDismissals ?? [:]
        let marked = InboxDismissals.releases(rows("damaged"), dismissed: dismissed).arrayValue
        #expect(marked?.map { $0.objectValue?["dismissed"] } == [.bool(true), nil])
        #expect(InboxDismissals.releases(rows("newer"), dismissed: dismissed) == rows("newer"))
    }

    @Test func anUnaskedAlertIsToldByItsSuites() {
        func alert(_ prs: Int...) -> MergeNumbers.Alert {
            .init(metric: .unasked, since: at(1), value: Double(prs.count),
                  suites: prs.map { .init(pr: $0, at: at(Double($0)), cause: "branch update") })
        }
        let dismissal = InboxDismissal(at: at(9), ids: alert(1, 2).ids)
        #expect(dismissal.covers(alert(2).ids), "one aged out")
        #expect(!dismissal.covers(alert(2, 3).ids), "another suite is news")
        #expect(!dismissal.covers([]))
    }
}
