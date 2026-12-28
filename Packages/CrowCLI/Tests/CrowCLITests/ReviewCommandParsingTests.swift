import ArgumentParser
import Testing

@testable import CrowCLILib

// Arg parsing for `crow review restrip` (CROW-1492). No socket is touched:
// `validate()` runs during `parse()`.

private let sampleUUID = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"

@Test func reviewRestripParsesSession() throws {
    #expect(try ReviewRestrip.parse(["--session", sampleUUID]).session == sampleUUID)
}

@Test func reviewRestripRequiresSession() {
    #expect(throws: (any Error).self) { _ = try ReviewRestrip.parse([]) }
}

/// An unset `$CROW_SESSION_ID` expands to `--session ""`. That must fail in
/// the CLI, so the skill sees a non-zero exit and stops the review.
@Test func reviewRestripRejectsEmptyOrMalformedSession() {
    #expect(throws: (any Error).self) { _ = try ReviewRestrip.parse(["--session", ""]) }
    #expect(throws: (any Error).self) { _ = try ReviewRestrip.parse(["--session", "nope"]) }
}

/// The verb takes no path: the daemon resolves the clone from the session.
@Test func reviewRestripTakesNoPath() {
    #expect(throws: (any Error).self) {
        _ = try ReviewRestrip.parse(["--session", sampleUUID, "--path", "/tmp/x"])
    }
    #expect(throws: (any Error).self) {
        _ = try ReviewRestrip.parse(["--session", sampleUUID, "/tmp/x"])
    }
}

@Test func reviewGroupRoutesRestrip() throws {
    let parsed = try CrowCommand.parseAsRoot(["review", "restrip", "--session", sampleUUID])
    #expect(parsed is ReviewRestrip)
}

// `crow review body-dir` / `crow review post` (CROW-1543).

private let prURL = "https://github.com/corveil/crow/pull/1582"

@Test func reviewGroupRoutesBodyDirAndPost() throws {
    #expect(try CrowCommand.parseAsRoot(["review", "body-dir", "--pr", prURL]) is ReviewBodyDir)
    #expect(try CrowCommand.parseAsRoot([
        "review", "post", "--pr", prURL, "--body-file", "/tmp/x/body.md", "--approve",
    ]) is ReviewPost)
}

@Test func reviewBodyDirTakesAPRURLAndAnOptionalSession() throws {
    let cmd = try ReviewBodyDir.parse(["--pr", prURL, "--session", sampleUUID])
    #expect(cmd.pr == prURL && cmd.session == sampleUUID)
    #expect(try ReviewBodyDir.parse(["--pr", prURL]).session == nil)
    // An unset $CROW_SESSION_ID expands to "" — still a usable directory name.
    #expect(try ReviewBodyDir.parse(["--pr", prURL, "--session", ""]).session == "")
    #expect(throws: (any Error).self) { _ = try ReviewBodyDir.parse(["--pr", prURL, "--session", "nope"]) }
    #expect(throws: (any Error).self) { _ = try ReviewBodyDir.parse([]) }
    #expect(throws: (any Error).self) { _ = try ReviewBodyDir.parse(["--pr", "1582"]) }
    #expect(throws: (any Error).self) {
        _ = try ReviewBodyDir.parse(["--pr", "https://github.com/corveil/crow/issues/1543"])
    }
}

// `crow review post --self-review` / `crow review self-start` (CROW-1766).

private let sha = "0123456789abcdef0123456789abcdef01234567"

@Test func reviewPostSelfReviewNeedsAFullHeadSHA() throws {
    let base = ["--pr", prURL, "--body-file", "/tmp/x/body.md", "--approve"]
    let cmd = try ReviewPost.parse(base + ["--self-review", "--head-sha", sha])
    #expect(cmd.selfReview && cmd.headSha == sha && cmd.verdict == .approve)
    #expect(try ReviewPost.parse(base + ["--self-review", "--head-sha", sha, "--check-only"]).checkOnly)
    // Still a verdict: the self-review mode doesn't drop the flag.
    #expect(throws: (any Error).self) {
        _ = try ReviewPost.parse(["--pr", prURL, "--body-file", "/tmp/x/body.md", "--self-review", "--head-sha", sha])
    }
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(base + ["--self-review"]) }
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(base + ["--self-review", "--head-sha", "0123456"]) }
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(base + ["--head-sha", sha]) }
    #expect(try ReviewPost.parse(base).selfReview == false)
}

@Test func reviewSelfStartTakesAPRAndAFullSHA() throws {
    #expect(try CrowCommand.parseAsRoot(["review", "self-start", "--pr", prURL, "--head-sha", sha]) is ReviewSelfStart)
    let cmd = try ReviewSelfStart.parse(["--pr", prURL, "--head-sha", sha])
    #expect(cmd.pr == prURL && cmd.headSha == sha)
    #expect(throws: (any Error).self) { _ = try ReviewSelfStart.parse(["--pr", prURL]) }
    #expect(throws: (any Error).self) { _ = try ReviewSelfStart.parse(["--pr", prURL, "--head-sha", "HEAD"]) }
    #expect(throws: (any Error).self) { _ = try ReviewSelfStart.parse(["--pr", "1582", "--head-sha", sha]) }
}

@Test func reviewPostTakesExactlyOneVerdict() throws {
    let base = ["--pr", prURL, "--body-file", "/tmp/x/body.md"]
    #expect(try ReviewPost.parse(base + ["--approve"]).verdict == .approve)
    #expect(try ReviewPost.parse(base + ["--request-changes"]).verdict == .requestChanges)
    #expect(try ReviewPost.parse(base + ["--approve", "--check-only"]).checkOnly)
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(base) }
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(base + ["--approve", "--request-changes"]) }
    // A Crow review is always a verdict.
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(base + ["--comment"]) }
    #expect(throws: (any Error).self) { _ = try ReviewPost.parse(["--pr", prURL, "--approve"]) }
    #expect(throws: (any Error).self) {
        _ = try ReviewPost.parse(["--pr", "acme/api#1", "--body-file", "/tmp/x/body.md", "--approve"])
    }
}

// MARK: - review line (crow#1816)

@Test func reviewLineParsesWhatCrowPassed() throws {
    let url = "https://github.com/acme/app/pull/9"
    let cmd = try ReviewLineCommand.parse(["--pr", url, "--round", "2", "--baseline", "120@1", "--growth-note", "--approve"])
    #expect(cmd.pr == url)
    #expect(cmd.round == "2")
    #expect(cmd.baseline == "120@1")
    #expect(cmd.verdict == .approve)
    #expect(cmd.growthNote)
    #expect(try ReviewLineCommand.parse(["--pr", url, "--approve"]).round == nil)
    #expect(try !ReviewLineCommand.parse(["--pr", url, "--approve"]).growthNote)
    #expect(try ReviewLineCommand.parse(["--pr", url, "--request-changes"]).verdict == .requestChanges)
    #expect(try CrowCommand.parseAsRoot(["review", "line", "--pr", url, "--approve"]) is ReviewLineCommand)
}

@Test func reviewLineRefusesWhatCrowWouldNotPass() {
    let url = "https://github.com/acme/app/pull/9"
    #expect(throws: (any Error).self) { _ = try ReviewLineCommand.parse(["--pr", url]) }
    // The note is no verdict, and the verdict it replaced is gone (crow#1937).
    #expect(throws: (any Error).self) { _ = try ReviewLineCommand.parse(["--pr", url, "--growth-note"]) }
    #expect(throws: (any Error).self) { _ = try ReviewLineCommand.parse(["--pr", url, "--growth-stop"]) }
    #expect(throws: (any Error).self) { _ = try ReviewLineCommand.parse(["--pr", "acme/app#9", "--approve"]) }
    for round in ["0", "-1", "2/3", "a", ""] {
        #expect(throws: (any Error).self, "\(round)") {
            _ = try ReviewLineCommand.parse(["--pr", url, "--round=\(round)", "--approve"])
        }
    }
    #expect(throws: (any Error).self) { _ = try ReviewLineCommand.parse(["--pr", url, "--baseline", "120", "--approve"]) }
}
