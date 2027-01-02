import CrowCore
import Foundation

/// A build in a folder of its own: `crowd`, `crow` and their resource bundles.
public struct StagedBuild: Codable, Sendable, Equatable {
    public var directory: String
    public var version: String
    public var sha: String
    public var shaFull: String?
    public var buildDate: String

    public init(directory: String, info: BuildInfo) {
        self.directory = directory
        version = info.version
        sha = info.gitSha
        shaFull = info.gitShaFull
        buildDate = info.buildDate
    }

    public var crowdPath: String { directory + "/crowd" }
}

/// The `crowd` that the desktop app, the login item or a shell starts. An
/// update never writes to it. A rebuild by hand changes its time or size, and
/// then that build runs, not the one an update put in its place.
public struct BaseBinary: Codable, Sendable, Equatable {
    public var path: String
    public var modified: String
    public var size: Int64

    public static func read(_ path: String) -> BaseBinary? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return BaseBinary(path: path, modified: "\(time.tv_sec).\(time.tv_nsec)", size: Int64(info.st_size))
    }
}

/// Which build runs on this machine in place of the base one, and the one a
/// person can go back to. Written only when a trial passed.
public struct ActiveBuild: Codable, Sendable, Equatable {
    public struct Previous: Codable, Sendable, Equatable {
        public var build: StagedBuild
        /// The snapshot taken when this build was left.
        public var snapshotID: String

        public init(build: StagedBuild, snapshotID: String) {
            self.build = build
            self.snapshotID = snapshotID
        }
    }

    public var base: BaseBinary
    public var build: StagedBuild
    public var previous: Previous?
    public var state: StateLocation

    public init(base: BaseBinary, build: StagedBuild, previous: Previous?, state: StateLocation) {
        self.base = base
        self.build = build
        self.previous = previous
        self.state = state
    }
}

/// Where the state an update has to protect lives.
public struct StateLocation: Codable, Sendable, Equatable {
    /// `store.json`'s folder.
    public var appSupport: String
    /// `{devRoot}/.claude/config.json`.
    public var config: String

    public init(appSupport: String, config: String) {
        self.appSupport = appSupport
        self.config = config
    }
}

/// One update or rollback. `crowd` writes it up to ``Phase/stopping``, and the
/// supervisor alone after that (ADR 0056).
public struct UpdateRecord: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case update, rollback }

    public enum Phase: String, Codable, Sendable {
        /// `crowd` builds the new version; nothing else changed.
        case building
        /// `crowd` is shutting down to hand over to the supervisor.
        case stopping
        /// The supervisor copies the state.
        case snapshotting
        /// A rollback: the supervisor makes the state readable for the older build.
        case preparing
        /// The build runs, and does no work yet.
        case trial
        /// The trial failed; the supervisor puts the state back.
        case restoring
        /// Passed and working. A crash or a hang now rolls back by itself.
        case watching
        case done
        /// Nothing was changed.
        case failed
        /// The build being left runs again, with its state.
        case rolledBack = "rolled_back"

        public var isFinal: Bool { [.done, .failed, .rolledBack].contains(self) }
    }

    public var id: String
    public var kind: Kind
    /// Crow rolled back by itself, after the trial had passed.
    public var automatic: Bool
    public var phase: Phase
    public var from: StagedBuild
    public var to: StagedBuild?
    public var base: BaseBinary
    public var state: StateLocation
    /// A rollback: the snapshot of the update it undoes.
    public var undoes: String?
    public var startedAt: Date
    public var updatedAt: Date
    /// Why it failed, or why Crow rolled back.
    public var reason: String?
    /// What a rollback couldn't carry over.
    public var notes: [String]

    public init(
        id: String = UUID().uuidString.lowercased(), kind: Kind, automatic: Bool = false, phase: Phase,
        from: StagedBuild, to: StagedBuild?, base: BaseBinary, state: StateLocation, undoes: String? = nil,
        reason: String? = nil, now: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.automatic = automatic
        self.phase = phase
        self.from = from
        self.to = to
        self.base = base
        self.state = state
        self.undoes = undoes
        startedAt = now
        updatedAt = now
        self.reason = reason
        notes = []
    }
}

/// A failure with one sentence for the operator.
public struct UpdateError: Error, LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
