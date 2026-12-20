import Foundation
import Testing
import CrowCore

#if canImport(FoundationNetworking)
import FoundationNetworking  // URLRequest / URLError live here on Linux
#endif

/// Records requests and replays scripted outcomes so the uploader is testable
/// without a live server.
final class MockUploadTransport: TranscriptUploadTransport, @unchecked Sendable {
    private let outcomes: [Result<Int, Error>]
    private let lock = NSLock()
    private(set) var requests: [URLRequest] = []
    private var callIndex = 0

    init(outcomes: [Result<Int, Error>]) { self.outcomes = outcomes }

    var callCount: Int { lock.withLock { callIndex } }

    func perform(_ request: URLRequest) async throws -> Int {
        let outcome: Result<Int, Error> = lock.withLock {
            requests.append(request)
            let o = outcomes[min(callIndex, outcomes.count - 1)]
            callIndex += 1
            return o
        }
        switch outcome {
        case .success(let status): return status
        case .failure(let error): throw error
        }
    }
}

@Suite struct TranscriptUploaderTests {
    private let transcript = NormalizedTranscript(
        data: Data("{\"a\":1}\n".utf8), eventCount: 1, toolCallCount: 0, truncated: false)

    private func meta() -> LogSyncSessionMetadata {
        LogSyncSessionMetadata(
            name: "Fix thing", status: "completed", agentKind: "claude-code",
            ticketURL: "https://github.com/o/r/issues/5", ticketNumber: 5,
            prURL: "https://github.com/o/r/pull/7", prNumber: 7,
            repo: "o/r", orgGoal: "ship")
    }

    @Test func makeRequestBuildsContractURLAndHeaders() throws {
        let req = TranscriptUploader.makeRequest(
            baseURL: "https://api.corveil.io/", apiKey: "sk-citadel-abc",
            sessionUID: "SID-1", harness: .claude, kind: .sessionTranscript, format: .jsonl,
            transcript: transcript, metadata: meta(), agentSessionID: "claude-uuid")!

        let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        #expect(comps.scheme == "https")
        #expect(comps.host == "api.corveil.io")
        // Trailing slash on baseURL is trimmed (no doubled slash).
        #expect(comps.path == "/api/crow-sessions/SID-1/artifacts")

        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value) })
        #expect(items["harness"] == "claude")
        #expect(items["kind"] == "session_transcript")
        #expect(items["format"] == "jsonl")
        #expect(items["truncated"] == "false")
        #expect(items["event_count"] == "1")
        #expect(items["agent_session_id"] == "claude-uuid")
        #expect(items["ticket_url"] == "https://github.com/o/r/issues/5")
        #expect(items["ticket_number"] == "5")
        // The PRODUCED PR sidecar (CROW-1115) — issue-linked sessions carry their
        // PR too, so the ticket is an issue while pr_url/pr_number name the PR.
        #expect(items["pr_url"] == "https://github.com/o/r/pull/7")
        #expect(items["pr_number"] == "7")
        #expect(items["repo"] == "o/r")
        #expect(items["org_goal"] == "ship")

        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-citadel-abc")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/x-ndjson")
        #expect(req.httpBody == transcript.data)
        // Plain NDJSON carries no encoding header.
        #expect(req.value(forHTTPHeaderField: "Content-Encoding") == nil)
    }

    /// A gzipped transcript goes out as-is with `Content-Encoding: gzip`, and the
    /// body inflates back to the NDJSON it was built from (CROW-1394).
    @Test func gzippedTranscriptIsSentWithContentEncoding() throws {
        let ndjson = Data("{\"a\":1}\n{\"b\":2}\n".utf8)
        let raw = try #require(TranscriptNormalizer.finalize(ndjson, truncated: false))
        let gz = try #require(TranscriptNormalizer.gzipForUpload(raw, maxBytes: 1 << 20, redacting: []))
        let req = try #require(TranscriptUploader.makeRequest(
            baseURL: "https://api.x", apiKey: "k", sessionUID: "S", harness: .claude,
            kind: .sessionTranscript, format: .jsonl, transcript: gz,
            metadata: meta(), agentSessionID: nil))
        #expect(req.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/x-ndjson")
        #expect(req.httpBody == gz.data)
        #expect(Gzip.decompress(try #require(req.httpBody)) == ndjson)
        let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value) })
        #expect(items["truncated"] == "false")
        #expect(items["event_count"] == "2")
    }

    @Test func makeRequestOmitsEmptySidecarHints() throws {
        let req = TranscriptUploader.makeRequest(
            baseURL: "https://api.x", apiKey: "k", sessionUID: "S", harness: .unknown,
            kind: .sessionTranscript, format: .jsonl, transcript: transcript,
            metadata: LogSyncSessionMetadata(), agentSessionID: nil)!
        let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        let names = Set((comps.queryItems ?? []).map(\.name))
        #expect(!names.contains("name"))
        #expect(!names.contains("ticket_url"))
        #expect(!names.contains("pr_url"))
        #expect(!names.contains("pr_number"))
        #expect(!names.contains("agent_session_id"))
        #expect(names.contains("harness")) // required ones stay
    }

    /// crow#1821: `machine_id` rides only when the collector passes one (the
    /// `machines.identity` flag is on); it is absent otherwise.
    @Test func machineIDIsSentOnlyWhenGiven() throws {
        func names(_ machineID: String?) throws -> [String: String?] {
            let req = try #require(TranscriptUploader.makeRequest(
                baseURL: "https://api.x", apiKey: "k", sessionUID: "S", harness: .claude,
                kind: .sessionTranscript, format: .jsonl, transcript: transcript,
                metadata: meta(), agentSessionID: nil, machineID: machineID))
            let url = try #require(req.url)
            let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            return Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value) })
        }
        #expect(try names(nil)["machine_id"] == nil)
        #expect(try names("")["machine_id"] == nil)
        let id = "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F"
        #expect(try names(id)["machine_id"] == id)
    }

    @Test func uploadPassesMachineIDThrough() async throws {
        let transport = MockUploadTransport(outcomes: [.success(201)])
        let id = "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F"
        let result = await TranscriptUploader(transport: transport).upload(
            baseURL: "https://api.x", apiKey: "k", sessionUID: "S", harness: .claude,
            kind: .sessionTranscript, format: .jsonl, transcript: transcript,
            metadata: meta(), agentSessionID: nil, machineID: id)
        #expect(result == .created)
        let url = try #require(transport.requests.first?.url)
        #expect(url.query?.contains("machine_id=\(id)") == true)
    }

    @Test func makeRequestNilWhenMisconfigured() {
        #expect(TranscriptUploader.makeRequest(
            baseURL: "", apiKey: "k", sessionUID: "S", harness: .claude, kind: .sessionTranscript,
            format: .jsonl, transcript: transcript, metadata: meta(), agentSessionID: nil) == nil)
        #expect(TranscriptUploader.makeRequest(
            baseURL: "https://api.x", apiKey: "  ", sessionUID: "S", harness: .claude,
            kind: .sessionTranscript, format: .jsonl, transcript: transcript,
            metadata: meta(), agentSessionID: nil) == nil)
    }

    @Test func grokHarnessCollapsesToUnknownOnTheWire() throws {
        // The server's CHECK doesn't accept `grok`, so the internal `.grok` harness
        // must send `unknown` on the wire (CROW-1098). The sidecar `agent_kind`
        // still carries the true kind for attribution.
        let req = TranscriptUploader.makeRequest(
            baseURL: "https://api.x", apiKey: "k", sessionUID: "S", harness: .grok,
            kind: .sessionTranscript, format: .jsonl, transcript: transcript,
            metadata: LogSyncSessionMetadata(agentKind: "grok"), agentSessionID: nil)!
        let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value) })
        #expect(items["harness"] == "unknown")
        #expect(items["agent_kind"] == "grok")
    }

    @Test func classifyMapsStatuses() {
        #expect(TranscriptUploader.classify(status: 201) == .created)
        #expect(TranscriptUploader.classify(status: 200) == .created)
        #expect(TranscriptUploader.classify(status: 409) == .alreadyExists)
        #expect(TranscriptUploader.classify(status: 413) == .tooLarge)
        #expect(TranscriptUploader.classify(status: 500) == .transient)
        // Rate limit / request timeout are retryable, not permanent skips.
        #expect(TranscriptUploader.classify(status: 429) == .transient)
        #expect(TranscriptUploader.classify(status: 408) == .transient)
        #expect(TranscriptUploader.classify(status: 404) == .rejected(status: 404))
        #expect(TranscriptUploader.classify(status: 401) == .rejected(status: 401))
    }

    @Test func rateLimitedUploadRetriesThenBacksOff() async {
        // 429 must reach the backoff path, not be recorded permanently.
        let t = MockUploadTransport(outcomes: [.success(429), .success(429)])
        let r = await doUpload(t)
        #expect(r == .transient)
        #expect(!r.isPermanentFailure)
        #expect(t.callCount == 2)
    }

    private func doUpload(_ transport: MockUploadTransport) async -> TranscriptUploadResult {
        await TranscriptUploader(transport: transport).upload(
            baseURL: "https://api.x", apiKey: "k", sessionUID: "S", harness: .claude,
            kind: .sessionTranscript, format: .jsonl, transcript: transcript,
            metadata: meta(), agentSessionID: nil)
    }

    @Test func createdOnFirstTry() async {
        let t = MockUploadTransport(outcomes: [.success(201)])
        #expect(await doUpload(t) == .created)
        #expect(t.callCount == 1)
    }

    @Test func conflictTreatedAsSuccess() async {
        let t = MockUploadTransport(outcomes: [.success(409)])
        let r = await doUpload(t)
        #expect(r == .alreadyExists)
        #expect(r.isSuccess)
    }

    @Test func retriesOnceOnTransientThenSucceeds() async {
        let t = MockUploadTransport(outcomes: [.success(503), .success(201)])
        #expect(await doUpload(t) == .created)
        #expect(t.callCount == 2)
    }

    @Test func twoTransientsGiveUp() async {
        let t = MockUploadTransport(outcomes: [.success(503), .success(500)])
        let r = await doUpload(t)
        #expect(r == .transient)
        #expect(t.callCount == 2)
    }

    @Test func retriesOnceOnThrownTransportError() async {
        let t = MockUploadTransport(outcomes: [.failure(URLError(.timedOut)), .success(201)])
        #expect(await doUpload(t) == .created)
        #expect(t.callCount == 2)
    }

    @Test func tooLargeAndRejectedArePermanentAndNotRetried() async {
        let big = MockUploadTransport(outcomes: [.success(413)])
        let r1 = await doUpload(big)
        #expect(r1 == .tooLarge)
        #expect(r1.isPermanentFailure)
        #expect(big.callCount == 1) // no retry on a permanent failure

        let bad = MockUploadTransport(outcomes: [.success(404)])
        let r2 = await doUpload(bad)
        #expect(r2 == .rejected(status: 404))
        #expect(bad.callCount == 1)
    }
}
