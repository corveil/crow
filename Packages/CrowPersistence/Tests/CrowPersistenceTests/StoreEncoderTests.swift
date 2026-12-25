import Foundation
import Testing
@testable import CrowPersistence
import CrowCore

/// `StoreEncoder` reuses encoded history between writes, so these check it
/// against a plain `JSONEncoder` over the whole store: the file must be the
/// bytes that gives, whatever changed since the last write.
@Suite("store.json encoding")
struct StoreEncoderTests {
    // MARK: Every field is written

    /// Fails when `StoreData` gains a field until `Fixture.full` sets it, and
    /// then again if the encoder doesn't write it.
    @Test func everyStoreFieldIsWritten() throws {
        let store = Fixture.full
        let fields = Mirror(reflecting: store).children.compactMap(\.label)
        #expect(Fixture.unset(in: store) == [], "set these in Fixture.full, so the tests here cover them")

        var encoder = StoreEncoder()
        let written = try encoder.encode(store)
        let object = try #require(try JSONSerialization.jsonObject(with: written) as? [String: Any])
        #expect(Set(object.keys) == Set(fields))
        #expect(written == (try plain(store)))
    }

    @Test func theHistoryIsSplicedInNotEncodedWithTheRest() throws {
        var encoder = StoreEncoder()
        #expect(try encoder.spliced(Fixture.full) == plain(Fixture.full))
        #expect(encoder.historyEncodes == 5)
    }

    // MARK: Same bytes as JSONEncoder

    /// One encoder across every step, so each collection goes from set to
    /// empty to nil and back with text kept from the step before.
    @Test func nilEmptyAndSetCollectionsMatchPlainEncoding() throws {
        let full = Fixture.full
        var steps: [StoreData] = [StoreData(), full, StoreData(), full]
        let clear: [(inout StoreData, Bool) -> Void] = [
            { $0.analyticsSnapshots = $1 ? [:] : nil },
            { $0.attentionSnapshots = $1 ? [:] : nil },
            { $0.managerUsageWeekly = $1 ? [:] : nil },
            { $0.prAttributions = $1 ? [:] : nil },
            { $0.prRoundHistory = $1 ? [:] : nil },
            { $0.hookStates = $1 ? [:] : nil },
            { $0.todos = $1 ? [] : nil },
            { $0.reviewRounds = $1 ? [:] : nil },
            { $0.sessionGroups = $1 ? SessionGroupState() : nil },
        ]
        for empty in [true, false] {
            var all = full
            for change in clear {
                var one = full
                change(&one, empty)
                steps += [one, full]
                change(&all, empty)
            }
            steps += [all, full]
        }
        var encoder = StoreEncoder()
        for (index, step) in steps.enumerated() {
            #expect(try encoder.spliced(step) == plain(step), "step \(index)")
        }
    }

    @Test func awkwardStringsMatchPlainEncoding() throws {
        func scalar(_ value: UInt32) -> String { String(Unicode.Scalar(value)!) }
        let awkward = [
            "", " ", "a/b//c", "quote \" back \\ slash", "tab\tline\nreturn\r", "\\n \\/ \\\"",
            "é ü ñ", "e" + scalar(0x301), "日本語", "👩‍👩‍👧‍👦 🇳🇱", "שלום",
            scalar(0), scalar(0x1B), scalar(0x7F), scalar(0x2028), scalar(0x2029), scalar(0xFEFF), scalar(0xFFFF),
            // The text the encoder looks for, and the brackets it cuts at.
            "\n  \"prAttributions\" : {\n\n  }", "\"prAttributions\" : {", "\n}", "{\n",
            // Keys JSONEncoder has its own order for.
            "a10", "a2", "A2", "a1", "Z", "z", "10", "9",
        ]
        var data = Fixture.full
        for text in awkward {
            var attribution = Fixture.attribution
            attribution.prURL = text
            attribution.changedFiles = awkward
            data.prAttributions?[text] = attribution
            data.prRoundHistory?[text] = PRRoundHistory(fixVerdicts: [text], workTurns: [text: 1])
            data.hookStates?[text] = PersistedHookState(
                pendingNotification: HookNotification(message: text, notificationType: text, timestamp: Fixture.date))
            data.todos?.append(TodoItem(text: text, note: text, createdAt: Fixture.date, updatedAt: Fixture.date))
        }
        var encoder = StoreEncoder()
        #expect(try encoder.spliced(data) == plain(data))
        data.hookStates = nil
        #expect(try encoder.spliced(data) == plain(data))
    }

    // MARK: A change is never missed

    /// Changes, then removes, every value in the history on its own, and
    /// expects the change on disk. `!=` decides what is encoded again, so a
    /// field its type's `==` left out would stay stale here.
    @Test func everyHistoryFieldChangeReachesTheDisk() throws {
        let dir = TempDir()
        let store = JSONStore(directory: dir.url)
        let base = Fixture.full
        let baseBytes = try plain(base)
        let object = try #require(try JSONSerialization.jsonObject(with: baseBytes) as? [String: Any])

        var checked: Set<String> = []
        for key in ["analyticsSnapshots", "attentionSnapshots", "managerUsageWeekly", "prAttributions", "prRoundHistory"] {
            let history = try #require(object[key])
            for path in Fixture.paths(in: history) {
                let name = ([key] + path.map(\.description)).joined(separator: ".")
                var changes = 0
                for replacement in Fixture.replacements(at: path, in: history) {
                    var changed = object
                    changed[key] = Fixture.replacing(path, in: history, with: replacement)
                    let json = try JSONSerialization.data(withJSONObject: changed)
                    // Some candidates don't fit the field's type, or decode to what was there.
                    guard let variant = try? Fixture.decoder.decode(StoreData.self, from: json),
                          case let expected = try plain(variant), expected != baseBytes else { continue }
                    store.mutate { $0 = base }
                    store.mutate { $0 = variant }
                    #expect(try dir.storeBytes() == expected, "\(name) stayed stale")
                    changes += 1
                }
                if changes > 0 {
                    checked.insert(name)
                } else if Fixture.paths(in: Fixture.value(at: path, in: history)).isEmpty {
                    // A container that can't go missing has its values checked instead.
                    Issue.record("no change to \(name) was tried")
                }
            }
        }
        // 97 when written: a floor, so the walk can't quietly cover nothing.
        #expect(checked.count >= 90, "\(checked.count) fields")
    }

    @Test func onlyAChangedCollectionIsEncodedAgain() throws {
        var data = Fixture.full
        var encoder = StoreEncoder()
        _ = try encoder.encode(data)
        let first = encoder.historyEncodes

        data.hookStates?["new"] = PersistedHookState(activityState: .working)
        data.sessions[0].name = "renamed"
        #expect(try encoder.encode(data) == plain(data))
        #expect(encoder.historyEncodes == first)

        // Equal, in storage of its own: what a reload of the same history gives.
        data = try Fixture.decoder.decode(StoreData.self, from: plain(data))
        #expect(try encoder.encode(data) == plain(data))
        #expect(encoder.historyEncodes == first)

        data.prAttributions?[Fixture.prURL]?.state = "CLOSED"
        #expect(try encoder.encode(data) == plain(data))
        #expect(encoder.historyEncodes == first + 1)
    }

    // MARK: Failures

    /// JSON has no NaN, so one anywhere fails the encode.
    @Test func aFailedEncodeLeavesTheLastGoodFileAndTheNextGoodOneIsWhole() throws {
        let dir = TempDir()
        let store = JSONStore(directory: dir.url)
        store.mutate { $0 = Fixture.full }
        let good = try dir.storeBytes()

        // In the history.
        store.mutate { $0.analyticsSnapshots?[Fixture.sessionKey]?.analytics.totalCost = .nan }
        #expect(try dir.storeBytes() == good)
        store.mutate { $0.sessions[0].name = "while broken" }
        #expect(try dir.storeBytes() == good)
        store.mutate { $0.analyticsSnapshots?[Fixture.sessionKey]?.analytics.totalCost = 5 }
        #expect(try dir.storeBytes() == plain(store.data))

        // In the rest, by a mutation that also changed the history.
        let second = try dir.storeBytes()
        store.mutate {
            $0.sessions[0].attention?.waitTotalSeconds = .nan
            $0.prAttributions?[Fixture.prURL]?.state = "CLOSED"
        }
        #expect(try dir.storeBytes() == second)
        store.mutate { $0.sessions[0].attention?.waitTotalSeconds = 1 }
        #expect(try dir.storeBytes() == plain(store.data))
        #expect(JSONStore(directory: dir.url).data.prAttributions?[Fixture.prURL]?.state == "CLOSED")
    }

    @Test(.enabled(if: getuid() != 0, "root writes to a read-only folder"))
    func aFailedWriteLeavesTheLastGoodFileAndTheNextWriteIsWhole() throws {
        let dir = TempDir()
        let store = JSONStore(directory: dir.url)
        store.mutate { $0 = Fixture.full }
        let good = try dir.storeBytes()

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.url.path)
        store.mutate { $0.prAttributions?[Fixture.prURL]?.state = "CLOSED" }
        let afterFailure = try dir.storeBytes()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.url.path)
        #expect(afterFailure == good)

        store.mutate { $0.sessions[0].name = "after" }
        #expect(try dir.storeBytes() == plain(store.data))
        #expect(JSONStore(directory: dir.url).data.prAttributions?[Fixture.prURL]?.state == "CLOSED")
    }

    // MARK: Another writer, and concurrency

    @Test func aMutateAfterAdoptingAForeignWriteKeepsTheForeignHistory() throws {
        let dir = TempDir()
        let store = JSONStore(directory: dir.url)
        store.mutate { $0 = Fixture.full }

        var foreign = Fixture.full
        foreign.prAttributions?[Fixture.prURL]?.state = "FOREIGN"
        foreign.prAttributions?["https://example.com/foreign"] = Fixture.attribution
        foreign.analyticsSnapshots = nil
        foreign.attentionSnapshots = [:]
        try plain(foreign).write(to: dir.storeURL, options: .atomic)

        #expect(store.reload())
        #expect(store.reload() == false)
        store.mutate { $0.hookStates?["new"] = PersistedHookState(activityState: .done) }
        foreign.hookStates?["new"] = PersistedHookState(activityState: .done)
        #expect(try dir.storeBytes() == plain(foreign))
    }

    /// With no reload in between, a mutate still writes this process's whole
    /// store over the foreign file, as it did before (#759 logs it).
    @Test func aMutateOverAForeignWriteWritesTheWholeStore() throws {
        let dir = TempDir()
        let store = JSONStore(directory: dir.url)
        store.mutate { $0 = Fixture.full }
        try plain(StoreData()).write(to: dir.storeURL, options: .atomic)
        store.mutate { $0.sessions[0].name = "ours" }
        #expect(store.data.sessions[0].name == "ours")
        #expect(try dir.storeBytes() == plain(store.data))
    }

    /// CROW-1301: a reload that runs into a mutate, the first one included,
    /// must not put the file's older data back over it.
    @Test func reloadsDuringMutatesDropNothing() throws {
        for _ in 0..<20 {
            let dir = TempDir()
            try plain(Fixture.full).write(to: dir.storeURL)
            let store = JSONStore(directory: dir.url)
            let before = store.data.worktrees.count
            DispatchQueue.concurrentPerform(iterations: 4) { worker in
                for index in 0..<10 {
                    if worker == 0 {
                        store.mutate {
                            $0.worktrees.append(SessionWorktree(
                                sessionID: UUID(), repoName: "r", repoPath: "/r", worktreePath: "/w", branch: "\(index)"))
                            $0.prAttributions?["\(index)"] = Fixture.attribution
                        }
                    } else {
                        store.reload()
                    }
                }
            }
            #expect(store.data.worktrees.count == before + 10)
            #expect(store.data.prAttributions?.count == 11)
            #expect(try dir.storeBytes() == plain(store.data))
        }
    }

    @Test func concurrentMutatesOfEveryCollectionEndUpOnDisk() throws {
        let dir = TempDir()
        let store = JSONStore(directory: dir.url)
        DispatchQueue.concurrentPerform(iterations: 120) { index in
            let key = "k\(index)"
            store.mutate { data in
                switch index % 6 {
                case 0: data.prAttributions = (data.prAttributions ?? [:]).merging([key: Fixture.attribution]) { $1 }
                case 1: data.analyticsSnapshots = (data.analyticsSnapshots ?? [:]).merging([key: Fixture.snapshot]) { $1 }
                case 2: data.managerUsageWeekly = (data.managerUsageWeekly ?? [:]).merging([key: Fixture.usage]) { $1 }
                case 3: data.attentionSnapshots = (data.attentionSnapshots ?? [:]).merging([key: Fixture.attentionSnapshot]) { $1 }
                case 4: data.prRoundHistory = (data.prRoundHistory ?? [:]).merging([key: Fixture.rounds]) { $1 }
                default: data.hookStates = (data.hookStates ?? [:]).merging([key: PersistedHookState()]) { $1 }
                }
            }
        }
        let data = store.data
        let counts: [Int?] = [
            data.prAttributions?.count, data.analyticsSnapshots?.count, data.managerUsageWeekly?.count,
            data.attentionSnapshots?.count, data.prRoundHistory?.count, data.hookStates?.count,
        ]
        #expect(counts.allSatisfy { $0 == 20 }, "\(counts)")
        #expect(try dir.storeBytes() == plain(data))
    }

    /// The options `JSONStore` has always written with, spelled out here rather
    /// than taken from `StoreEncoder`.
    private func plain(_ data: StoreData) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(data)
    }
}

private final class TempDir {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("crow-store-\(UUID().uuidString)")
    var storeURL: URL { url.appendingPathComponent("store.json") }

    init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func storeBytes() throws -> Data { try Data(contentsOf: storeURL) }
}

/// A store with every field of `StoreData`, and of everything in its history,
/// set.
private enum Fixture {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    static let sessionKey = sessionID.uuidString
    static let prURL = "https://github.com/acme/app/pull/9"

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static let analytics = SessionAnalytics(
        totalCost: 4.2, inputTokens: 1, outputTokens: 2, cacheReadTokens: 3, cacheCreationTokens: 4,
        activeTimeSeconds: 5.5, linesAdded: 6, linesRemoved: 7, commitCount: 8, promptCount: 9,
        toolCallCount: 10, apiRequestCount: 11, apiErrorCount: 12)
    static let snapshot = SessionAnalyticsSnapshot(
        sessionID: sessionID, endedAt: date, status: .completed, analytics: analytics, compactionCount: 1,
        wallClockDurationSeconds: 2.5, alignmentWeight: 1.5, orgGoal: "goal")
    static let usage = ManagerWeeklyUsage(
        weekStart: date, analytics: analytics, sessionID: sessionID, compactionCount: 3)
    static let attention = SessionAttention(
        kickoffAt: date, messagesStart: 1, messagesSteer: 2, messagesQueue: 3, answers: 4, approvals: 5, stops: 6,
        quickActions: 7, viaMCP: 8, sessionSends: 9, firstTouchAt: date, lastTouchAt: date, asksOpened: 10,
        asksResolved: 11, waitTotalSeconds: 12.5, waitLongestSeconds: 13.5, waits: [14.5], openAsks: ["ask": date])
    static let attentionSnapshot = SessionAttentionSnapshot(
        sessionID: sessionID, kind: .review, agentRuntime: .sdk, capturedAt: date, attention: attention)
    static let attribution = PRSessionAttribution(
        prURL: prURL, repoNameWithOwner: "acme/app", prNumber: 9, sessionIDs: [sessionID], state: "MERGED",
        mergedAt: date, firstSeenAt: date, updatedAt: date, commitSHAs: ["abc"], mergeCommitSHA: "def",
        closedAt: date, changedFiles: ["Sources/a.swift"],
        reverts: [PRRevertRecord(revertedCommitSHA: "abc", revertCommitSHA: "fed", sourcePRURL: prURL, detectedAt: date)],
        postMergeFixes: [PostMergeFixRecord(fixPRURL: prURL, overlappingFileCount: 2, detectedAt: date)])
    static let rounds = PRRoundHistory(
        reviewRounds: 2, fixVerdicts: ["self-review@abc"], reviewTurns: ["r": 3], workTurns: ["w": 4])

    static let full = StoreData(
        sessions: [Session(id: sessionID, name: "one", attention: attention, createdAt: date, updatedAt: date)],
        worktrees: [SessionWorktree(
            sessionID: sessionID, repoName: "app", repoPath: "/app", worktreePath: "/app-9", branch: "feature/x")],
        links: [SessionLink(sessionID: sessionID, label: "PR #9", url: prURL, linkType: .pr)],
        terminals: [SessionTerminal(sessionID: sessionID, name: "Agent", cwd: "/app-9", isManaged: true)],
        hookStates: [sessionKey: PersistedHookState(activityState: .waiting, lastTopLevelStopAt: date)],
        analyticsSnapshots: [sessionKey: snapshot],
        prAttributions: [prURL: attribution],
        managerUsageWeekly: ["2027-01-11|\(sessionKey)": usage],
        attentionSnapshots: [sessionKey: attentionSnapshot],
        todos: [TodoItem(text: "idea", createdAt: date, updatedAt: date)],
        reviewRounds: [prURL: ReviewRoundLedger(started: 2, updatedAt: date)],
        prRoundHistory: [prURL: rounds],
        sessionGroups: SessionGroupState(groups: [SessionGroup(name: "group", origin: .manual, createdAt: date)]))

    /// The fields of `store` that are nil or empty, and every such value
    /// anywhere inside the history.
    static func unset(in store: StoreData) -> [String] {
        let history: Set = [
            "analyticsSnapshots", "attentionSnapshots", "managerUsageWeekly", "prAttributions", "prRoundHistory",
        ]
        return Mirror(reflecting: store).children.flatMap { child -> [String] in
            let name = child.label ?? "?"
            return isUnset(child.value) ? [name] : history.contains(name) ? unset(name, child.value) : []
        }
    }

    private static func isUnset(_ value: Any) -> Bool {
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional: return mirror.children.first.map { isUnset($0.value) } ?? true
        case .collection, .dictionary, .set: return mirror.children.isEmpty
        default: return false
        }
    }

    private static func unset(_ name: String, _ value: Any) -> [String] {
        Mirror(reflecting: value).children.flatMap { child -> [String] in
            let path = child.label.map { "\(name).\($0)" } ?? name
            return isUnset(child.value) ? [path] : unset(path, child.value)
        }
    }

    // MARK: Walking the encoded history

    enum Step: CustomStringConvertible {
        case key(String)
        case index(Int)
        var description: String {
            switch self {
            case .key(let key): key
            case .index(let index): "\(index)"
            }
        }
    }

    /// The path of every value below `json`, containers included.
    static func paths(in json: Any) -> [[Step]] {
        let children: [(Step, Any)]
        if let object = json as? [String: Any] {
            children = object.sorted { $0.key < $1.key }.map { (.key($0.key), $0.value) }
        } else if let array = json as? [Any] {
            children = array.enumerated().map { (.index($0.offset), $0.element) }
        } else {
            children = []
        }
        return children.flatMap { step, value in [[step]] + paths(in: value).map { [step] + $0 } }
    }

    static func value(at path: [Step], in json: Any) -> Any {
        path.reduce(json) { value, step in
            switch step {
            case .key(let key): (value as! [String: Any])[key]!
            case .index(let index): (value as! [Any])[index]
            }
        }
    }

    /// What to try in place of the value at `path`: other values of the kinds
    /// the history holds, and nil to remove it.
    static func replacements(at path: [Step], in json: Any) -> [Any?] {
        let value = Self.value(at: path, in: json)
        if let number = value as? NSNumber { return [number.doubleValue + 1, nil] }
        if value is String {
            return ["99999999-2222-3333-4444-555555555555", "2030-01-01T00:00:00Z", "archived", "work", "terminal", nil]
        }
        return [nil]
    }

    static func replacing(_ path: [Step], in json: Any, with value: Any?) -> Any {
        guard let step = path.first else { return json }
        let rest = Array(path.dropFirst())
        switch step {
        case .key(let key):
            var object = json as! [String: Any]
            object[key] = rest.isEmpty ? value : replacing(rest, in: object[key]!, with: value)
            return object
        case .index(let index):
            var array = json as! [Any]
            if !rest.isEmpty {
                array[index] = replacing(rest, in: array[index], with: value)
            } else if let value {
                array[index] = value
            } else {
                array.remove(at: index)
            }
            return array
        }
    }
}
