import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// Push to phones and browsers with Crow closed (ADR 0053): Settings →
/// Notifications → Push, and `crow notifications devices|set-device|…`.
///
/// None is local-only: the device that turns push on is a remote one. No reply
/// has a device's endpoint or keys.
func makeWebPushHandlers(service: WebPushService?) -> [String: CommandRouter.Handler] {
    @Sendable func live() throws -> WebPushService {
        guard let service else { throw RPCError.applicationError("Push is not available in this crowd") }
        return service
    }
    @Sendable func id(_ params: [String: JSONValue]) throws -> UUID {
        guard let id = params["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
            throw RPCError.invalidParams("id must be a push device's id")
        }
        return id
    }
    @Sendable func events(_ value: JSONValue?) throws -> WebPushEvents? {
        guard let value else { return nil }
        guard let events = value.stringValue.flatMap(WebPushEvents.init(rawValue:)) else {
            throw RPCError.invalidParams(
                "events must be one of: \(WebPushEvents.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return events
    }
    @Sendable func text(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = params[key]?.stringValue, !value.isEmpty else {
            throw RPCError.invalidParams("\(key) required")
        }
        return value
    }
    @Sendable func json(_ device: WebPushDevice, _ delivery: WebPushService.Delivery) -> JSONValue {
        .object([
            "id": .string(device.id.uuidString),
            "name": .string(device.name),
            "events": .string(device.events.rawValue),
            "service": WebPushEndpoint.url(device.endpoint)?.host.map { .string($0) } ?? .null,
            "created_at": .string(SharedISO8601.plain.string(from: device.createdAt)),
            "last_sent_at": delivery.sentAt.map { .string(SharedISO8601.plain.string(from: $0)) } ?? .null,
            "last_error": delivery.error.map { .string($0) } ?? .null,
        ])
    }
    @Sendable func mapped(
        _ body: () async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        do { return try await body() } catch let failure as WebPushService.Failure {
            throw RPCError.invalidParams(failure.message)
        }
    }
    return [
        // `endpoint`, when a browser passes its own, answers `this_device`.
        "push-device-list": { params in
            let service = try live()
            let devices = await service.devices()
            let endpoint = params["endpoint"]?.stringValue
            let own = endpoint.flatMap { e in devices.first { $0.device.endpoint == e } }
            return [
                "public_key": .string(try await service.publicKey()),
                "devices": .array(devices.map { json($0.device, $0.delivery) }),
                "this_device": own.map { .string($0.device.id.uuidString) } ?? .null,
            ]
        },
        "push-device-add": { params in
            try await mapped {
                let device = try await live().add(
                    endpoint: text(params, "endpoint"), p256dh: text(params, "p256dh"),
                    auth: text(params, "auth"), name: params["name"]?.stringValue ?? "",
                    events: events(params["events"]),
                    replacing: params["replaces"]?.stringValue.flatMap(UUID.init(uuidString:)))
                return ["device": json(device, .init())]
            }
        },
        "push-device-set": { params in
            try await mapped {
                guard let events = try events(params["events"]) else {
                    throw RPCError.invalidParams("events required")
                }
                let device = try await live().set(id: id(params), events: events)
                return ["device": json(device, .init()), "saved": .bool(true)]
            }
        },
        "push-device-remove": { params in
            try await mapped {
                let id = try id(params)
                try await live().remove(id: id)
                return ["removed": .bool(true), "id": .string(id.uuidString)]
            }
        },
        "push-test": { params in
            try await mapped {
                let sent = try await live().test(id: params["id"] == nil ? nil : id(params))
                return [
                    "sent": .bool(sent.allSatisfy { $0.delivery.error == nil }),
                    "devices": .array(sent.map { json($0.device, $0.delivery) }),
                ]
            }
        },
    ]
}
