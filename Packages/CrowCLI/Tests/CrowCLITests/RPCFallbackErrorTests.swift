import ArgumentParser
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

/// `rpc` over the loopback HTTP fallback (crow#1863). An error the daemon
/// answers with must reach the operator with its message, not as
/// `ArgumentParser.ValidationError error 1` blamed on the socket.
@Suite("rpc HTTP fallback errors")
struct RPCFallbackErrorTests {
    private static func refused() throws -> JSONRPCResponse {
        throw SocketError.connectionFailed(ECONNREFUSED)
    }

    @Test func daemonErrorOverHTTPKeepsItsMessage() {
        let message = "Could not start a review for https://github.com/o/r/pull/1: Failed to clone o/r"
        let error = #expect(throws: ValidationError.self) {
            try rpc(
                socketSend: Self.refused,
                httpSend: { .error(id: 1, code: -32000, message: message) },
                shouldFallback: { true })
        }
        let text = error.map(errorText) ?? ""
        #expect(text == "Error -32000: \(message)")
        #expect(!text.contains("ValidationError"))
        #expect(!text.contains("Unix socket also failed"))
    }

    @Test func daemonErrorOverSocketKeepsItsMessage() {
        let error = #expect(throws: ValidationError.self) {
            try rpc(
                socketSend: { .error(id: 1, code: -32000, message: "boom") },
                httpSend: { Issue.record("no fallback after the socket answered"); return .success(id: 1, result: [:]) },
                shouldFallback: { true })
        }
        #expect(error.map(errorText) == "Error -32000: boom")
    }

    @Test func bothTransportsFailingNamesBoth() {
        let error = #expect(throws: ValidationError.self) {
            try rpc(
                socketSend: Self.refused,
                httpSend: { throw HTTPJSONRPCError.connectionFailed("refused") },
                shouldFallback: { true })
        }
        let text = error.map(errorText) ?? ""
        #expect(text.contains("HTTP /rpc connection failed: refused"))
        #expect(text.contains("Unix socket also failed: Socket connection failed"))
    }

    @Test func successOverHTTPReturnsResult() throws {
        let result = try rpc(
            socketSend: Self.refused,
            httpSend: { .success(id: 1, result: ["session_id": .string("abc")]) },
            shouldFallback: { true })
        #expect(result["session_id"] == .string("abc"))
    }

    /// `errorText` reads a `ValidationError`'s own message; its
    /// `localizedDescription` is Foundation's generic text.
    @Test func errorTextUsesValidationMessage() {
        #expect(errorText(ValidationError("Error 1: nope")) == "Error 1: nope")
    }
}
