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

    /// crow#1935: a lost answer is told apart from a refusal, so only the
    /// first is ever repeated.
    @Test func aLostAnswerIsToldFromARefusal() throws {
        func outcome(
            _ socket: () throws -> JSONRPCResponse, _ http: () throws -> JSONRPCResponse = { throw HTTPJSONRPCError.timeout },
            fallback: Bool = true
        ) -> (any Error)? {
            do { _ = try rpcTellingNoAnswer(socketSend: socket, httpSend: http, shouldFallback: { fallback }); return nil } catch { return error }
        }
        let refusal: () throws -> JSONRPCResponse = { .error(id: 1, code: -32000, message: "The SDK runtime is off") }
        let closedEarly: () throws -> JSONRPCResponse = { try JSONDecoder().decode(JSONRPCResponse.self, from: Data()) }

        #expect(outcome({ throw SocketError.timeout }) is RPCNoAnswerError)
        #expect(outcome({ throw SocketError.readFailed(ECONNRESET) }) is RPCNoAnswerError)
        #expect(outcome(closedEarly) is RPCNoAnswerError)
        #expect(outcome(Self.refused, fallback: false) is RPCNoAnswerError)
        // The observed failure: the socket refused, the HTTP request timed out.
        let both = outcome(Self.refused, { throw HTTPJSONRPCError.connectionFailed("The request timed out.") })
        #expect((both as? RPCNoAnswerError)?.message.contains("The request timed out.") == true)

        #expect(outcome(refusal) is ValidationError)
        #expect(outcome(Self.refused, refusal) is ValidationError)
        #expect(outcome(Self.refused, { throw HTTPJSONRPCError.httpStatus(403) }) is ValidationError)
        #expect(outcome({ .success(id: 1, result: [:]) }) == nil)
    }

    /// `errorText` reads a `ValidationError`'s own message; its
    /// `localizedDescription` is Foundation's generic text.
    @Test func errorTextUsesValidationMessage() {
        #expect(errorText(ValidationError("Error 1: nope")) == "Error 1: nope")
    }
}
