import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

// crow#1981: a PR counts as needing a fix only when a landed commit names it as
// a regression's cause. The old rule was one shared file within 48 hours.

private let now = Date(timeIntervalSince1970: 1_752_600_000)
private let repo = "acme/app"

private func url(_ number: Int) -> String { "https://github.com/\(repo)/pull/\(number)" }

private func sha(_ number: Int) -> String { String(format: "%040x", number) }

private func merged(_ numbers: some Sequence<Int>) -> [String: PRSessionAttribution] {
    Dictionary(uniqueKeysWithValues: numbers.map { number in
        (url(number), PRSessionAttribution(
            prURL: url(number), repoNameWithOwner: repo, prNumber: number, sessionIDs: [UUID()],
            state: "MERGED", mergedAt: now, firstSeenAt: now, updatedAt: now, mergeCommitSHA: sha(number)))
    })
}

private func fixes(
    _ commits: [CommitInfo], _ attributions: [String: PRSessionAttribution]
) -> [String: [RegressionFixRecord]] {
    PRAttributionRecorder.regressionFixDetections(
        commits: commits, attributions: attributions, repo: repo, now: now)
}

@Suite("PR rework detection")
struct PRAttributionReworkTests {
    @Test(arguments: [
        "Regression from #12.",
        "the hover area broke. Regression from\n#12, which split it",
        "Regression from ABC-9 (#12), which assumed otherwise",
        "This was a bug introduced by PR #12",
        "The list was broken by #12",
        "Caused by acme/app#12",
        "Fixes #12",
        "Fixes https://github.com/acme/app/pull/12"
    ])
    func namesTheCause(_ message: String) {
        #expect(PRAttributionRecorder.extractRegressionCausePRs(from: message, repo: repo) == [12])
    }

    @Test(arguments: [
        "Follow-up to #12",
        "Builds on #12 and reuses the helper introduced in #12",
        "#12 fixed the race, but two gaps remain",
        "Same flake #12 saw",
        "Closes #12",
        "No regression from #12",
        "This is not a regression from #12, it isn't caused by #12",
        "Regression from other/repo#12",
        "Regression from https://github.com/other/repo/pull/12",
        "Prefixes #12"
    ])
    func ordinaryReferencesNameNoCause(_ message: String) {
        #expect(PRAttributionRecorder.extractRegressionCausePRs(from: message, repo: repo).isEmpty)
    }

    @Test func aRealFixStampsThePRItRepairsOnce() {
        var attributions = merged([12, 15])
        let fix = CommitInfo(sha: sha(15), message: "Keep the chips reachable (#15)\n\nRegression from #12.")
        let found = fixes([fix, fix], attributions)
        #expect(found == [url(12): [RegressionFixRecord(fixCommitSHA: sha(15), detectedAt: now)]])

        // The next scan sees the same commit again.
        attributions[url(12)]?.regressionFixes = found[url(12)]
        #expect(fixes([fix], attributions).isEmpty)
    }

    // A stack where every PR edits the changelog and points at the last one.
    // The old rule stamped nearly every pair.
    @Test func aBusyWeekOfStackedPRsHasNoFixes() {
        let commits = (2...70).map { number in
            CommitInfo(sha: sha(number), message: """
                Add part \(number) (#\(number))

                Follow-up to #\(number - 1). Adds its line to CHANGELOG.md.
                """)
        }
        #expect(fixes(commits, merged(1...70)).isEmpty)
    }

    @Test func aRealRevertCountsAsARevertAndNotAsAFix() {
        let attributions = merged([12])
        let revert = CommitInfo(
            sha: sha(20), message: "Revert \"Add chips\" (#20)\n\nThis reverts commit \(sha(12)).\n\nCaused by #12.")
        let reverts = PRAttributionRecorder.revertDetections(
            commits: [revert], attributions: attributions, repo: repo,
            excludingPRURL: nil, sourcePRURL: nil, now: now)
        #expect(reverts[url(12)]?.map(\.revertCommitSHA) == [sha(20)])
        #expect(fixes([revert], attributions).isEmpty)
    }

    @Test func aPRDoesNotFixItselfOrOneThatHasNotMerged() {
        var attributions = merged([12, 13])
        attributions[url(13)]?.state = "OPEN"
        #expect(fixes([
            CommitInfo(sha: sha(12), message: "Fixes #12"),
            CommitInfo(sha: sha(21), message: "Fixes #13")
        ], attributions).isEmpty)
    }
}
