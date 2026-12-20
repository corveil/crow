import Foundation

/// A message the operator queued for an SDK session's next turn (crow#1631).
public struct AgentQueuedMessage: Codable, Sendable, Equatable, Identifiable {
    /// The entry's id: what `crow queue remove --id` and the web name it by.
    /// Also the command id it was queued with, so queueing it again is a no-op.
    public var id: UUID
    public var text: String
    /// Uploaded file names in the session's artifact folder, sent with it.
    public var attachments: [String]
    public var queuedAt: Date
    /// The command id its send goes with: the entry's id, until the runtime
    /// refuses a send (the runner keeps its answer per id, so a retry needs a
    /// new one). The same id across tries that didn't get an answer, so a
    /// resend after a lost ack is applied once.
    public var commandID: UUID
    /// Who queued it, as crowd's input route names an origin: `session` when
    /// another Crow session did (`crow send --queue` with `from_session`,
    /// crow#1812). Nil for the operator. It goes with the entry, so the
    /// session's attention record counts it as that sender's when it is sent.
    public var origin: String?

    public init(
        id: UUID, text: String, attachments: [String] = [], queuedAt: Date, commandID: UUID? = nil,
        origin: String? = nil
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.queuedAt = queuedAt
        self.commandID = commandID ?? id
        self.origin = origin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        attachments = (try? c.decodeIfPresent([String].self, forKey: .attachments)) ?? nil ?? []
        queuedAt = (try? c.decodeIfPresent(Date.self, forKey: .queuedAt)) ?? nil ?? Date(timeIntervalSince1970: 0)
        commandID = (try? c.decodeIfPresent(UUID.self, forKey: .commandID)) ?? nil ?? id
        origin = (try? c.decodeIfPresent(String.self, forKey: .origin)) ?? nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, attachments, queuedAt, commandID, origin
    }
}

/// An SDK session's message queue (crow#1631): what crowd sends as the next
/// turns, in order. When a turn ends normally crowd sends the head; Stop,
/// Force stop and a failed turn pause it until the operator sends.
public struct AgentMessageQueueState: Codable, Sendable, Equatable {
    public var entries: [AgentQueuedMessage]
    /// Held: nothing starts on its own until the operator sends.
    public var paused: Bool
    /// Why it is paused: `stopped`, `failed`, or the runtime's refusal.
    public var pauseReason: String?

    public init(entries: [AgentQueuedMessage] = [], paused: Bool = false, pauseReason: String? = nil) {
        self.entries = entries
        self.paused = paused
        self.pauseReason = pauseReason
    }

    public static let empty = AgentMessageQueueState()

    public var isEmpty: Bool { entries.isEmpty && !paused }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // One malformed entry drops that entry, not the queue.
        let raw = (try? c.decodeIfPresent([FailableEntry].self, forKey: .entries)) ?? nil ?? []
        entries = raw.compactMap(\.value)
        paused = (try? c.decodeIfPresent(Bool.self, forKey: .paused)) ?? nil ?? false
        pauseReason = (try? c.decodeIfPresent(String.self, forKey: .pauseReason)) ?? nil
    }

    private enum CodingKeys: String, CodingKey {
        case entries, paused, pauseReason
    }

    private struct FailableEntry: Decodable {
        let value: AgentQueuedMessage?
        init(from decoder: Decoder) throws {
            value = try? AgentQueuedMessage(from: decoder)
        }
    }
}
