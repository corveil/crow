import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Webhooks for finished sessions (ADR 0054): `crow webhook …` and Settings →
/// Notifications → Webhooks.
///
/// `webhook-set` is local-only in `RPCWebSocketHandler.localOnlyDenial`: it
/// takes a secret, and says where crowd sends requests. The others only choose
/// among webhooks already stored. No reply has an address or a header's value.
func makeWebhookHandlers(service: WebhookService?, devRoot: String) -> [String: CommandRouter.Handler] {
    @Sendable func live() throws -> WebhookService {
        guard let service else { throw RPCError.applicationError("Webhooks are not available in this crowd") }
        return service
    }
    @Sendable func text(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = params[key]?.stringValue, !value.isEmpty else {
            throw RPCError.invalidParams("\(key) required")
        }
        return value
    }
    @Sendable func json(_ webhook: Webhook, _ delivery: WebhookService.Delivery) -> JSONValue {
        .object([
            "name": .string(webhook.name),
            "host": WebhookRules.url(webhook.url)?.host.map { .string($0) } ?? .null,
            "format": .string(webhook.format.rawValue),
            "headers": .array(webhook.headers.keys.sorted().map { .string($0) }),
            "created_at": .string(SharedISO8601.plain.string(from: webhook.createdAt)),
            "last_sent_at": delivery.sentAt.map { .string(SharedISO8601.plain.string(from: $0)) } ?? .null,
            "last_error": delivery.error.map { .string($0) } ?? .null,
        ])
    }
    @Sendable func session(_ value: JSONValue) throws -> UUID {
        guard let id = value.stringValue.flatMap(UUID.init(uuidString:)) else {
            throw RPCError.invalidParams("session_id must be a session's UUID")
        }
        return id
    }
    /// The one thing a route is for.
    @Sendable func target(_ params: [String: JSONValue]) throws -> WebhookService.RouteTarget {
        var targets: [WebhookService.RouteTarget] = []
        if let value = params["session_id"] { targets.append(.session(try session(value))) }
        if let repo = params["repo"]?.stringValue {
            let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }), !repo.contains(where: \.isWhitespace) else {
                throw RPCError.invalidParams("repo must be owner/repo")
            }
            targets.append(.repo(repo))
        }
        if let name = params["workspace"]?.stringValue {
            let workspaces = ConfigStore.loadConfig(devRoot: devRoot)?.workspaces ?? []
            // By id also when it is gone, so its route can still be dropped.
            guard let id = workspaces.first(where: { $0.name.lowercased() == name.lowercased() })?.id
                ?? UUID(uuidString: name) else {
                throw RPCError.invalidParams("no workspace named \(name)")
            }
            targets.append(.workspace(id))
        }
        if params["default"]?.boolValue == true { targets.append(.default) }
        guard targets.count == 1, let only = targets.first else {
            throw RPCError.invalidParams("give exactly one of default, workspace, repo or session_id")
        }
        return only
    }
    @Sendable func mapped(
        _ body: () async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        do { return try await body() } catch let failure as WebhookService.Failure {
            throw RPCError.invalidParams(failure.message)
        }
    }
    @Sendable func strings(_ map: [String: String]) -> JSONValue { .object(map.mapValues { .string($0) }) }

    return [
        // With `session_id`, `resolved` is where that session's reply goes.
        "webhook-list": { params in
            try await mapped {
                let service = try live()
                let routes = await service.routes
                let names = Dictionary(
                    (ConfigStore.loadConfig(devRoot: devRoot)?.workspaces ?? []).map { ($0.id.uuidString, $0.name) },
                    uniquingKeysWith: { first, _ in first })
                var out: [String: JSONValue] = [
                    "enabled": .bool(await service.enabled),
                    "webhooks": .array(await service.webhooks().map { json($0.webhook, $0.delivery) }),
                    "routes": .object([
                        "default": routes.default.map { .string($0) } ?? .null,
                        "workspaces": .object(Dictionary(
                            routes.workspaces.map { (names[$0.key] ?? $0.key, JSONValue.string($0.value)) },
                            uniquingKeysWith: { first, _ in first })),
                        "repos": strings(routes.repos),
                        "sessions": strings(routes.sessions),
                    ]),
                ]
                if let value = params["session_id"] {
                    let choice = try await service.choice(for: session(value))
                    out["resolved"] = .object([
                        "webhook": choice.webhook.map { .string($0) } ?? .null,
                        "from": choice.scope.map { .string($0.rawValue) } ?? .null,
                    ])
                }
                return out
            }
        },
        "webhook-set": { params in
            try await mapped {
                var format: WebhookFormat?
                if let raw = params["format"]?.stringValue, raw != "auto" {
                    guard let known = WebhookFormat(rawValue: raw) else {
                        throw RPCError.invalidParams("format must be one of: auto, json, slack, discord")
                    }
                    format = known
                }
                var headers: [String: String] = [:]
                for (name, value) in params["headers"]?.objectValue ?? [:] {
                    guard let value = value.stringValue else {
                        throw RPCError.invalidParams("headers must map names to strings")
                    }
                    headers[name] = value
                }
                let webhook = try await live().set(
                    name: text(params, "name"), url: text(params, "url"), format: format, headers: headers)
                return ["webhook": json(webhook, .init()), "saved": .bool(true)]
            }
        },
        "webhook-remove": { params in
            try await mapped {
                let name = try text(params, "name")
                try await live().remove(name: name)
                return ["removed": .bool(true), "name": .string(name)]
            }
        },
        "webhook-route": { params in
            try await mapped {
                let to = try text(params, "to")
                try await live().route(target(params), to: to)
                return ["saved": .bool(true), "to": .string(to)]
            }
        },
        "webhook-test": { params in
            try await mapped {
                let name = try text(params, "name")
                let delivery = try await live().test(name: name)
                return [
                    "sent": .bool(delivery.error == nil), "name": .string(name),
                    "error": delivery.error.map { .string($0) } ?? .null,
                ]
            }
        },
    ]
}
