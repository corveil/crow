import Crypto
import CrowIPC
import Foundation

/// "Unchanged" answers for the reads every open tab repeats.
///
/// Each `changed` nudge makes a browser refetch the boards below, and the
/// release its session works on. Most replies are the same bytes as last time.
/// A client that already holds a reply sends its digest as `if_digest`. When
/// the fresh reply has the same digest, crowd answers
/// `{"unchanged":true,"digest":…,"result":{}}` instead of sending it again.
///
/// - The client opts in by sending `if_digest` (empty when it holds nothing).
///   Without it the reply is what it always was, so older clients, the CLI and
///   MCP see no difference. An older crowd ignores the param.
/// - crowd remembers nothing: the handler runs every time, and the digest is
///   taken from its fresh answer. A match can therefore only mean the client
///   holds this exact content, whatever connection it got it on.
/// - Only the methods in ``methods``: reads with no side effect a client could
///   miss. One may take params. The digest is of the reply alone, and the client
///   sends the one it holds for the same params.
/// - A reply with a value that moves on every call never matches. `release-get`
///   has none: only a tag's ten-second countdown moves each second, and then it
///   is sent (`ReleaseCardTests.aReadASecondLaterIsTheSame`).
enum RPCReplyDigest {
    static let param = "if_digest"

    /// `rpc.js` keeps the same list (`RPC_DIGEST_METHODS`). A method on only
    /// one side is answered in full.
    static let methods: Set<String> = [
        "list-sessions",
        "list-sessions-live",
        "list-tickets",
        "list-reviews",
        "version-update-get",
        "release-get",
    ]

    /// The digest the client sent, and the request without it. Nil when the
    /// client didn't opt in or the method isn't listed.
    static func take(from request: JSONRPCRequest) -> (request: JSONRPCRequest, held: String?) {
        guard methods.contains(request.method), let held = request.params?[param]?.stringValue else {
            return (request, nil)
        }
        var params = request.params ?? [:]
        params[param] = nil
        return (JSONRPCRequest(id: request.id, method: request.method, params: params), held)
    }

    /// The frame for a client that sent `held`: the reply with its digest, or
    /// the short "unchanged" answer. Nil for an error, which is sent as usual.
    static func frame(for response: JSONRPCResponse, method: String, held: String) -> String? {
        guard response.error == nil, let result = response.result else { return nil }
        let encoder = JSONEncoder()
        // Sorted, or the same content would encode, and hash, differently.
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(steady(result, method: method)) else { return nil }
        let digest = SHA256.hash(data: body).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        if digest == held {
            return #"{"digest":"\#(digest)","id":\#(response.id),"jsonrpc":"2.0","result":{},"unchanged":true}"#
        }
        return #"{"digest":"\#(digest)","id":\#(response.id),"jsonrpc":"2.0","result":"#
            + String(decoding: body, as: UTF8.self) + "}"
    }

    /// `list-sessions` without each row's `context.idle_seconds`. crowd works
    /// that out against its clock on every call, so with it no two replies
    /// match. The web client works it out from `last_request_at`, which is set
    /// whenever `idle_seconds` is. `cache_expired` stays: it flips once.
    static func steady(_ result: [String: JSONValue], method: String) -> [String: JSONValue] {
        guard method == "list-sessions", let rows = result["sessions"]?.arrayValue else { return result }
        var out = result
        out["sessions"] = .array(rows.map { row in
            guard var session = row.objectValue, var context = session["context"]?.objectValue,
                  context["last_request_at"]?.stringValue != nil else { return row }
            context["idle_seconds"] = nil
            session["context"] = .object(context)
            return .object(session)
        })
        return out
    }
}
