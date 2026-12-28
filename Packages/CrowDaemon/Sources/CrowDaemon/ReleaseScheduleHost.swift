import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// The Managers that ``ReleaseSchedule`` starts for a release's later checks
/// (crow#2021), and how each is doing.
struct ReleaseScheduleHost: Sendable {
    let devRoot: String
    let appState: AppState
    let sessionService: SessionService?
    /// Whether a session waits for an AWS sign-in (``AWSSignInService``).
    let waitsForAWS: @MainActor @Sendable (UUID) -> Bool
    /// The path of a repo's clone in a workspace folder.
    let clone: @Sendable (_ repo: String) async -> String?

    var io: ReleaseSchedule.IO {
        .init(
            workspace: { try await workspace($0) },
            start: { try await start($0) },
            state: { await state($0) })
    }

    /// The workspace of the release's session, else of its repo's clone, else
    /// the default of new Managers.
    private func workspace(_ record: ReleaseRecord) async throws -> UUID {
        guard let config = ConfigStore.loadConfig(devRoot: devRoot) else { throw ReleaseError("Crow's settings can't be read") }
        let session = await MainActor.run {
            record.session.flatMap { UUID(uuidString: $0) }.flatMap { id in appState.sessions.first { $0.id == id }?.workspaceID }
        }
        var context = session.flatMap { id in config.workspaces.contains { $0.id == id } ? id.uuidString : nil }
        if context == nil { context = await clone(record.repo).map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } }
        do {
            return try ManagerWorkspaceTag.resolve(requested: nil, context: context, config: config).workspaceID
        } catch RPCError.invalidParams(let why) {
            throw ReleaseError(why)
        }
    }

    @MainActor
    private func start(_ start: ReleaseSchedule.Start) async throws {
        guard let sessionService else { throw ReleaseError("This Crow can't start a Manager: it has no tmux") }
        do {
            _ = try ManagerCreation.validatedPrompt(start.prompt)
        } catch let error as ManagerCreation.InvalidRequest {
            throw ReleaseError(error.description)
        }
        // As `create-manager` asks (crow#1875).
        let host = await sessionService.sdkHostForNewManager(agentKind: appState.agentKind(for: .manager))
        let id = sessionService.createManagerSession(
            name: DispatchFallback.uniqueName(start.name, existing: Set(appState.sessions.map(\.name))), cwd: devRoot,
            initialPrompt: start.prompt, workspaceID: start.workspace, sessionID: start.session,
            parentSessionID: SessionLineage.parent(of: start.parent, sessions: appState.sessions), sdkHost: host)
        guard let why = await sessionService.managerSeedProblem(sessionID: id) else { return }
        // Nobody asked for this Manager, and it does nothing. It also mustn't
        // take the prompt later, beside the next one.
        await sessionService.deleteSession(id: id)
        throw ReleaseError(why)
    }

    @MainActor
    private func state(_ id: UUID) -> ReleaseSchedule.SessionState {
        guard let session = appState.sessions.first(where: { $0.id == id }), ![.archived, .completed].contains(session.status) else { return .gone }
        if waitsForAWS(id) { return .aws }
        let fields = AgentStateReport.fields(for: session, appState: appState, paneCommands: nil)
        return switch fields["agent_state"]?.stringValue.flatMap(AgentReadinessState.init) {
        case .starting: .unknown
        // One at its usage limit goes on when that resets.
        case .working, .waitingPermission, .usageLimited: .busy
        case .idle, .exited, nil: .idle
        }
    }
}

/// Removes the daily jobs of the older release skill that have nothing left to
/// do, now and every ten minutes.
func startOldReleaseJobsPoll(devRoot: String, releases: ReleaseRPC) {
    Task.detached {
        while !Task.isCancelled {
            removeOldReleaseJobs(devRoot: devRoot, releases: releases)
            try? await Task.sleep(for: .seconds(600))
        }
    }
}

func removeOldReleaseJobs(devRoot: String, releases: ReleaseRPC) {
    guard let jobs = ConfigStore.loadConfig(devRoot: devRoot)?.jobs else { return }
    let done = ReleaseOldJobs.done(in: jobs, devRoot: devRoot, releases: releases)
    guard !done.isEmpty else { return }
    do {
        try mutateConfig(devRoot: devRoot) { config in
            // One that was changed since stays.
            config.jobs.removeAll { job in done.contains { $0.job.id == job.id && $0.job.prompts == job.prompts && $0.job.name == job.name } }
        }
        for (job, why) in done { CrowLog.info("[release] removed the job '\(job.name)' of the older release skill: \(why)") }
    } catch {
        CrowLog.info("[release] the jobs of the older release skill can't be removed: \(error.localizedDescription)")
    }
}
