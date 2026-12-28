import CrowIPC
import ArgumentParser
import Foundation

/// Send a JSON-RPC request to the running Crow app.
///
/// Prefers the Unix socket at `crow.sock`. When that connect fails (sandbox
/// policy, stale file) and HTTP fallback is allowed, retries over loopback
/// `POST /rpc` (CROW-1220) so Cursor and other sandboxed harnesses can still
/// reach a listening `crowd` without the operator disabling the sandbox.
///
/// - Parameters:
///   - method: The RPC method name (e.g., "new-session").
///   - params: Key-value parameters for the RPC call.
///   - timeoutSeconds: Read timeout for the response (default 30).
/// - Returns: The result dictionary from the server response.
/// - Throws: `ValidationError` if the server returns an error or both
///   transports fail.
public func rpc(_ method: String, params: [String: JSONValue] = [:], timeoutSeconds: Int = 30) throws -> [String: JSONValue] {
    try rpc(
        socketSend: { try SocketClient().send(method: method, params: params, timeoutSeconds: timeoutSeconds) },
        httpSend: { try HTTPJSONRPCClient().send(method: method, params: params, timeoutSeconds: timeoutSeconds) },
        shouldFallback: { HTTPJSONRPCClient.shouldFallback() })
}

/// ``rpc(_:params:timeoutSeconds:)`` over injected transports, for tests.
///
/// An error the daemon returns over the HTTP fallback is the answer, not a
/// transport failure: it is thrown as is, never wrapped with the socket's
/// connect error (crow#1863). Only a failure to get any HTTP answer is
/// reported with both transports' errors.
func rpc(
    socketSend: () throws -> JSONRPCResponse,
    httpSend: () throws -> JSONRPCResponse,
    shouldFallback: () -> Bool
) throws -> [String: JSONValue] {
    let response: JSONRPCResponse
    do {
        response = try socketSend()
    } catch let socketError as SocketError where socketError.isConnectFailure {
        guard shouldFallback() else { throw socketError }
        do {
            response = try httpSend()
        } catch {
            throw ValidationError(
                "\(errorText(error)) (Unix socket also failed: \(socketError.localizedDescription))"
            )
        }
    }
    return try unwrapRPC(response)
}

/// No answer came back over any transport: the request may or may not have
/// reached crowd (crow#1935).
struct RPCNoAnswerError: Error, Equatable {
    let message: String
}

/// `EX_TEMPFAIL`: what a command that tells a lost answer from a refusal exits
/// with. `setup.sh` reads it from `crow new-session` and `crow find-session`; keep the two in step.
let noAnswerExitCode: Int32 = 75

/// Send `method`; when crowd doesn't answer, say so on stderr and exit
/// ``noAnswerExitCode``.
func rpcExitingOnNoAnswer(_ method: String, params: [String: JSONValue]) throws -> [String: JSONValue] {
    do {
        return try rpcTellingNoAnswer(
            socketSend: { try SocketClient().send(method: method, params: params) },
            httpSend: { try HTTPJSONRPCClient().send(method: method, params: params) },
            shouldFallback: { HTTPJSONRPCClient.shouldFallback() })
    } catch let lost as RPCNoAnswerError {
        FileHandle.standardError.write(Data("Error: \(lost.message)\n".utf8))
        throw ExitCode(noAnswerExitCode)
    }
}

/// ``rpc(_:params:timeoutSeconds:)`` for a caller that can repeat the request
/// safely: a connection failure, a timeout or a connection that closed before
/// the reply throws ``RPCNoAnswerError``. An error crowd answered with is
/// thrown as `rpc` throws it.
func rpcTellingNoAnswer(
    socketSend: () throws -> JSONRPCResponse,
    httpSend: () throws -> JSONRPCResponse,
    shouldFallback: () -> Bool
) throws -> [String: JSONValue] {
    var noAnswer = false
    do {
        return try rpc(
            socketSend: {
                do { return try socketSend() } catch {
                    switch error {
                    case SocketError.responseTooLarge: break
                    // A `DecodingError` is a connection crowd closed with the
                    // reply unsent or cut short, as when it goes down.
                    case is SocketError, is DecodingError: noAnswer = true
                    default: break
                    }
                    throw error
                }
            },
            httpSend: {
                noAnswer = false
                do { return try httpSend() } catch {
                    noAnswer = (error as? HTTPJSONRPCError)?.isConnectFailure == true
                    throw error
                }
            },
            shouldFallback: shouldFallback)
    } catch where noAnswer {
        throw RPCNoAnswerError(message: errorText(error))
    }
}

/// An error's own message. `ValidationError` isn't a `LocalizedError`, so its
/// `localizedDescription` is Foundation's generic "The operation couldn't be
/// completed" text, which drops the message (crow#1863).
func errorText(_ error: Error) -> String {
    if let validation = error as? ValidationError { return validation.message }
    return error.localizedDescription
}

/// Fire-and-forget a JSON-RPC request to the running Crow app.
///
/// Writes the request and returns without reading a response, so the agent
/// doesn't wait on the daemon's reply: the app still processes the event once
/// its serialized MainActor frees, but a busy daemon can't stall the hook up to
/// its timeout (#903). See `SocketClient.post` for the one residual wait — a
/// payload past the socket send buffer can still block in `write()` until the
/// daemon drains it.
///
/// Falls back to `POST /rpc` when the Unix socket is unreachable and HTTP
/// fallback is allowed (CROW-1220), matching ``rpc``.
///
/// - Throws: `SocketError.connectionFailed` when the app isn't running (callers
///   treat this as an expected no-op); other socket errors propagate.
public func rpcNotify(_ method: String, params: [String: JSONValue] = [:]) throws {
    do {
        try SocketClient().post(method: method, params: params)
    } catch let error as SocketError where error.isConnectFailure {
        guard HTTPJSONRPCClient.shouldFallback() else { throw error }
        do {
            try HTTPJSONRPCClient().post(method: method, params: params)
        } catch let http as HTTPJSONRPCError where http.isConnectFailure {
            throw error
        }
    }
}

private func unwrapRPC(_ response: JSONRPCResponse) throws -> [String: JSONValue] {
    if let error = response.error {
        throw ValidationError("Error \(error.code): \(error.message)")
    }
    return response.result ?? [:]
}

/// Pretty-print a JSON dictionary to stdout with sorted keys.
public func printJSON(_ dict: [String: JSONValue]) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(dict), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

/// Write a non-fatal advisory to stderr. Kept off stdout so the "every command
/// prints JSON to stdout" contract holds and pipelines stay parseable.
public func warn(_ message: String) {
    FileHandle.standardError.write(Data("crow: warning: \(message)\n".utf8))
}
