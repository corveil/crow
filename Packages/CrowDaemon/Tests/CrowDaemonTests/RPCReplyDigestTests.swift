import CrowIPC
import Foundation
import Testing

@testable import CrowDaemon

/// "Unchanged" answers for board reads (`RPCReplyDigest`).
@Suite("RPC reply digest")
struct RPCReplyDigestTests {
    private func request(_ method: String, _ params: [String: JSONValue]? = nil) -> JSONRPCRequest {
        JSONRPCRequest(id: 7, method: method, params: params)
    }

    private func frame(
        _ result: [String: JSONValue], method: String = "list-tickets", held: String
    ) throws -> (raw: String, json: [String: JSONValue]) {
        let raw = try #require(
            RPCReplyDigest.frame(for: .success(id: 7, result: result), method: method, held: held))
        return (raw, try JSONDecoder().decode([String: JSONValue].self, from: Data(raw.utf8)))
    }

    // MARK: - Opting in

    @Test func aRequestWithoutADigestIsLeftAlone() {
        let (routed, held) = RPCReplyDigest.take(from: request("list-tickets", ["a": .int(1)]))
        #expect(held == nil)
        #expect(routed.params == ["a": .int(1)])
    }

    @Test func theDigestIsTakenOutBeforeTheHandlerSeesIt() {
        let (routed, held) = RPCReplyDigest.take(from: request("list-tickets", ["if_digest": .string("")]))
        #expect(held == "")
        #expect(routed.params == [:])
        #expect(routed.id == 7)
        #expect(routed.method == "list-tickets")
    }

    @Test func aMethodOffTheListIsNotDigested() {
        let sent = request("get-config", ["if_digest": .string("x")])
        let (routed, held) = RPCReplyDigest.take(from: sent)
        #expect(held == nil)
        #expect(routed.params == sent.params)
    }

    /// The browser's list and this one are typed twice; a method on only one
    /// side silently goes back to whole replies.
    @Test func theWebClientListsTheSameMethods() throws {
        let web = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CrowDaemon/Resources/web/rpc.js")
        let source = try String(contentsOf: web, encoding: .utf8)
        let after = try #require(source.components(separatedBy: "const RPC_DIGEST_METHODS = new Set([").dropFirst().first)
        let list = try #require(after.components(separatedBy: "]").first)
        let names = list.split(separator: "'").map(String.init)
            .filter { $0.range(of: "^[a-z-]+$", options: .regularExpression) != nil }
        #expect(Set(names) == RPCReplyDigest.methods)
    }

    // MARK: - Answers

    @Test func aFirstReadGetsTheWholeReplyAndItsDigest() throws {
        let result: [String: JSONValue] = ["issues": .array([.string("é \"quoted\" \n")]), "loading": .bool(false)]
        let reply = try frame(result, held: "")
        #expect(reply.json["result"] == .object(result))
        #expect(reply.json["id"] == .int(7))
        #expect(reply.json["jsonrpc"] == .string("2.0"))
        #expect(reply.json["unchanged"] == nil)
        #expect(reply.json["digest"]?.stringValue?.count == 32)
    }

    @Test func theSameContentIsAnsweredUnchangedAndSmall() throws {
        let result: [String: JSONValue] = ["issues": .array((0..<500).map { .object(["n": .int($0), "t": .string("x")]) })]
        let digest = try #require(try frame(result, held: "").json["digest"]?.stringValue)
        let again = try frame(result, held: digest)
        #expect(again.json["unchanged"] == .bool(true))
        #expect(again.json["result"] == .object([:]))
        #expect(again.json["id"] == .int(7))
        #expect(again.raw.utf8.count < 130)
    }

    @Test func aChangeAnywhereSendsTheWholeReply() throws {
        let digest = try #require(try frame(["loading": .bool(false)], held: "").json["digest"]?.stringValue)
        let changed = try frame(["loading": .bool(true)], held: digest)
        #expect(changed.json["unchanged"] == nil)
        #expect(changed.json["result"] == .object(["loading": .bool(true)]))
        #expect(changed.json["digest"]?.stringValue != digest)
    }

    @Test func anErrorIsNotDigested() {
        #expect(RPCReplyDigest.frame(
            for: .error(id: 7, code: -32000, message: "no"), method: "list-tickets", held: "abc") == nil)
    }

    // MARK: - list-sessions

    private func sessions(idle: Int, expired: Bool = false, lastRequest: JSONValue = .string("2026-12-25T00:00:00Z"))
        -> [String: JSONValue] {
        ["sessions": .array([
            .object(["id": .string("a"), "context": .object([
                "idle_seconds": .int(idle), "last_request_at": lastRequest, "cache_expired": .bool(expired),
            ])]),
            .object(["id": .string("b"), "context": .null]),
        ]), "flags": .object([:])]
    }

    @Test func idleSecondsAloneIsNotAChange() throws {
        let digest = try #require(
            try frame(sessions(idle: 5), method: "list-sessions", held: "").json["digest"]?.stringValue)
        #expect(try frame(sessions(idle: 6), method: "list-sessions", held: digest).json["unchanged"] == .bool(true))
        #expect(try frame(sessions(idle: 6, expired: true), method: "list-sessions", held: digest)
            .json["unchanged"] == nil)
    }

    @Test func onlyIdleSecondsIsLeftOut() throws {
        let rows = try #require(
            try frame(sessions(idle: 5), method: "list-sessions", held: "").json["result"]?
                .objectValue?["sessions"]?.arrayValue)
        #expect(rows[0].objectValue?["context"] == .object([
            "last_request_at": .string("2026-12-25T00:00:00Z"), "cache_expired": .bool(false),
        ]))
        #expect(rows[1] == .object(["id": .string("b"), "context": .null]))
    }

    /// Without `last_request_at` the client has nothing else to work it out from.
    @Test func idleSecondsStaysWhenThereIsNoTimestamp() {
        let result = sessions(idle: 5, lastRequest: .null)
        #expect(RPCReplyDigest.steady(result, method: "list-sessions") == result)
    }
}
