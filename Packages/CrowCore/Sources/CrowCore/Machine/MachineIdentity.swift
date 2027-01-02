import Foundation

/// This install's machine identity, as stored in `machine.json` in Application
/// Support (crow#1821).
///
/// `machine_id` is a UUID crowd minted on this machine. `hw` is the SHA-256 of
/// the platform UUID (`IOPlatformUUID` on macOS, `/etc/machine-id` on Linux):
/// the raw platform UUID is never written or sent, only this hash, and only to
/// this file. `label` is what the operator named the machine with `crow machine
/// label`; nil means the short host name.
public struct MachineIdentityRecord: Codable, Sendable, Equatable {
    public var machineID: String
    /// The hardware hash the id was minted on. Empty when the platform UUID
    /// couldn't be read; the next start that can read it fills it in.
    public var hw: String
    public var label: String?
    /// What this machine accepts from Corveil's dispatch queue (crow#1824),
    /// set by `crow machine dispatch enable`. Nil: never opted in. Kept here,
    /// not in `config.json`, for the label's reason: it is about this
    /// machine, so a copy (which mints a new id) keeps none of it.
    public var dispatch: MachineDispatchSettings?
    /// Whether this machine stays up, as the operator set it with `crow
    /// machine set --always-on` (crow#1832). Nil: decided by the battery rule
    /// (no battery, always on). The picker prefers an always-on machine.
    public var alwaysOn: Bool?
    /// This crowd's weight for each machine it may send work to, by machine
    /// id in lowercase (crow#1832): `crow machines weight`. A machine with
    /// none is Normal. Nil when none was ever set.
    public var weights: [String: MachineWeight]?
    /// The Tailscale switch and crowd's own routes (ADR 0056). Nil while it is
    /// off and no route is left to remove.
    public var tailscale: TailscaleServeSettings?

    public init(
        machineID: String, hw: String, label: String? = nil, dispatch: MachineDispatchSettings? = nil,
        alwaysOn: Bool? = nil, weights: [String: MachineWeight]? = nil,
        tailscale: TailscaleServeSettings? = nil
    ) {
        self.machineID = machineID
        self.hw = hw
        self.label = label
        self.dispatch = dispatch
        self.alwaysOn = alwaysOn
        self.weights = weights
        self.tailscale = tailscale
    }

    enum CodingKeys: String, CodingKey {
        case machineID = "machine_id"
        case hw
        case label
        case dispatch
        case alwaysOn = "always_on"
        case weights
        case tailscale
    }

    /// The id, hash and label as before; a `dispatch`, `always_on`,
    /// `weights` or `tailscale` value that doesn't decode reads as none (and a weight that
    /// isn't one of the four is dropped), so none can make the file
    /// unreadable (which would mint a new machine id).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        machineID = try c.decode(String.self, forKey: .machineID)
        hw = try c.decode(String.self, forKey: .hw)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        dispatch = (try? c.decodeIfPresent(MachineDispatchSettings.self, forKey: .dispatch)) ?? nil
        alwaysOn = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysOn)) ?? nil
        let rawWeights = (try? c.decodeIfPresent([String: String].self, forKey: .weights)) ?? nil
        let parsed = rawWeights?.compactMapValues(MachineWeight.init(rawValue:))
        weights = (parsed?.isEmpty ?? true) ? nil : parsed
        tailscale = (try? c.decodeIfPresent(TailscaleServeSettings.self, forKey: .tailscale)) ?? nil
    }

    /// This crowd's weight for the machine `machineID`: Normal when none was set.
    public func weight(for machineID: String) -> MachineWeight {
        weights?[machineID.lowercased()] ?? .normal
    }
}

/// Why crowd minted a new machine id instead of reusing `machine.json`.
public enum MachineIdentityMintReason: String, Sendable, Equatable {
    /// No `machine.json` yet: the first start on this install.
    case missing
    /// `machine.json` exists but doesn't decode, or its id isn't a UUID.
    case unreadable
    /// `machine.json` was minted on other hardware: it was copied here, by a
    /// Migration Assistant run or a copied Application Support folder.
    case hardwareMismatch = "hardware_mismatch"
}

/// The pure rules behind `machine.json` (crow#1821): when an id is reused, when
/// one is minted, and how a label is checked. ``MachineIdentityStore`` (in
/// CrowPersistence) does the file I/O around them.
public enum MachineIdentity {
    /// The longest label kept, in UTF-8 bytes: Corveil keeps 200.
    public static let maxLabelBytes = 200

    /// The hash stored as `hw`: lowercase hex SHA-256 of the platform UUID,
    /// trimmed and lowercased first so the same hardware always hashes alike.
    /// Nil for a blank platform UUID.
    public static func hardwareHash(platformUUID: String) -> String? {
        let normalized = platformUUID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return SHA256Digest.hex(Array(normalized.utf8))
    }

    /// What to do with what's on disk.
    public struct Resolution: Sendable, Equatable {
        /// The identity to use from now on.
        public let record: MachineIdentityRecord
        /// Why a new id was minted; nil when the stored one was kept.
        public let minted: MachineIdentityMintReason?
        /// Whether ``record`` differs from what's on disk and must be written.
        public let needsWrite: Bool
    }

    /// Decide the identity from the stored record and this machine's hardware
    /// hash.
    ///
    /// - `stored`: the decoded `machine.json`, or nil when it's absent.
    /// - `storedUnreadable`: the file exists but didn't decode.
    /// - `hardwareHash`: this machine's ``hardwareHash(platformUUID:)``, or nil
    ///   when the platform UUID can't be read.
    ///
    /// A stored id is kept unless it was minted on other hardware. With no
    /// hardware hash to compare, the stored id is kept: refusing it would mint a
    /// new id on every start. A stored record with no `hw` adopts this
    /// machine's hash.
    public static func resolve(
        stored: MachineIdentityRecord?,
        storedUnreadable: Bool = false,
        hardwareHash: String?,
        mint: () -> UUID
    ) -> Resolution {
        func minted(_ reason: MachineIdentityMintReason) -> Resolution {
            Resolution(
                record: MachineIdentityRecord(machineID: mint().uuidString, hw: hardwareHash ?? ""),
                minted: reason, needsWrite: true)
        }
        guard let stored else { return minted(storedUnreadable ? .unreadable : .missing) }
        guard UUID(uuidString: stored.machineID) != nil else { return minted(.unreadable) }
        guard let hardwareHash else {
            return Resolution(record: stored, minted: nil, needsWrite: false)
        }
        if stored.hw.isEmpty {
            var adopted = stored
            adopted.hw = hardwareHash
            return Resolution(record: adopted, minted: nil, needsWrite: true)
        }
        // A copy keeps nothing from the machine it came from: the label named
        // that machine, not this one.
        guard stored.hw == hardwareHash else { return minted(.hardwareMismatch) }
        return Resolution(record: stored, minted: nil, needsWrite: false)
    }

    /// Why a label was refused.
    public enum LabelError: Error, Equatable, CustomStringConvertible {
        case tooLong
        case controlCharacters

        public var description: String {
            switch self {
            case .tooLong: return "the label is at most \(MachineIdentity.maxLabelBytes) bytes"
            case .controlCharacters: return "the label can't contain control characters or newlines"
            }
        }
    }

    /// A label as stored: trimmed, or nil (the host name) when blank. Throws
    /// for one Corveil would cut or strip.
    public static func normalizedLabel(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw LabelError.controlCharacters
        }
        guard trimmed.utf8.count <= maxLabelBytes else { throw LabelError.tooLong }
        return trimmed
    }

    /// The label a machine goes by: its own, else `defaultLabel`.
    public static func effectiveLabel(_ record: MachineIdentityRecord, defaultLabel: String) -> String {
        record.label ?? defaultLabel
    }

    /// `host.example.com` → `host`, and `Mac-mini.local` → `Mac-mini`.
    /// `unknown-host` for a blank name.
    public static func shortHostName(_ hostName: String) -> String {
        let trimmed = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = trimmed.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: true).first
            .map(String.init) ?? ""
        return short.isEmpty ? "unknown-host" : short
    }
}
