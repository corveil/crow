import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// `start-preview` and `start-options` (crow#1988): what New reads before it
/// starts anything. Both are read only.
///
/// `start-preview` takes a `url` and answers ``StartPreview/Answer/json``: an
/// issue or a pull request, its title, its workspace, whether it is yours, the
/// session that already has it, and `problem` when Start would do nothing.
/// `start-options` answers `agents` (``StartOptions/row(_:name:available:config:host:catalog:)``)
/// and `defaults`.
func makeStartPreviewHandlers(
    appState: AppState, devRoot: String, agentRuntime: (any AgentRuntimeControl)?,
    sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil }, io: StartPreview.IO? = nil
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "start-preview": { params in
            try await mapRPCError {
                guard let url = params["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !url.isEmpty else { throw RPCError.invalidParams("url required") }
                guard url.count <= MCPSpawnURL.maxInputLength,
                      !url.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw RPCError.invalidParams("url is too long, or holds control characters")
                }
                guard let config = ConfigStore.loadConfig(devRoot: devRoot) else {
                    throw RPCError.applicationError("No Crow config under \(devRoot)/.claude/config.json")
                }
                let (sessions, links) = await MainActor.run { (appState.sessions, appState.links) }
                let read = io ?? .live(startWork: .live(jiraAuthorization: {
                    config.jiraCredential.flatMap { JiraCredentialResolver.resolve($0) }
                }))
                return await StartPreview(devRoot: devRoot, config: config, io: read)
                    .run(url: url, sessions: sessions, links: links).json
            }
        },
        "start-options": { _ in
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            // Codex's rows need it. Cached after crowd's first check.
            let host = config.sdkRuntime.enabled ? await sdkHost() : nil
            return await MainActor.run {
                let listings = AgentRegistry.shared.agentListings()
                let rows = StartOptions.agents.compactMap { agent -> JSONValue? in
                    guard let listing = listings.first(where: { $0.kind == agent }) else { return nil }
                    return StartOptions.row(
                        agent, name: listing.displayName, available: listing.available, config: config, host: host,
                        catalog: agentRuntime?.latestCatalog(agent: agent))
                }
                return ["agents": .array(rows), "defaults": StartOptions.defaults(appState: appState, config: config)]
            }
        },
    ]
    return handlers
}
