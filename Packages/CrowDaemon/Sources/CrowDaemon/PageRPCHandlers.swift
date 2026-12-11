import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// The decision-page registry (CROW-1712): `crow page register|list|get|remove`.
///
/// The registry is `{devRoot}/.claude/pages.json` (``PageRegistry``). Skills
/// register their page on every publish; `page-list` and `page-get` read each
/// page's local `items.json` and last decisions read on every call, so
/// `waiting` moves as soon as a read-back lands, with no second register.
///
/// `page-register` is local-only in `RPCWebSocketHandler.localOnlyDenial`: it
/// records host paths that `page-list` then reads, like `skin-add`. The reads
/// and `page-remove` are un-gated: none takes a path, so they read only paths
/// a local register recorded. MCP's `list_pages` and `get_page` (CROW-1716)
/// read `page-list` and `page-get`.
func makePageHandlers(appState: AppState, devRoot: String) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "page-register": { params in
            try await mapRPCError {
                let registration = try PageRPC.registration(params)
                // A path that isn't a decision page's items.json is refused now,
                // rather than listed later with a problem nobody asked for.
                if let items = registration.items {
                    do {
                        _ = try DecisionPageStatus.loadItems(path: items)
                    } catch let error as PageRegistryError {
                        throw PageRPC.rpcError(error)
                    }
                }
                let registry = PageRegistry(devRoot: devRoot)
                let result: (page: RegisteredPage, created: Bool)
                do {
                    result = try registry.register(registration)
                } catch let error as PageRegistryError {
                    throw PageRPC.rpcError(error)
                }
                return [
                    "page": await pageJSON(result.page, appState: appState),
                    "created": .bool(result.created),
                    "registry": .string(registry.path),
                ]
            }
        },
        "page-list": { params in
            try await mapRPCError {
                let filters = try PageRPC.filters(params)
                let registry = PageRegistry(devRoot: devRoot)
                let listed: [JSONValue]
                do {
                    listed = try await listedPageJSON(
                        registry: registry, surface: filters.surface, session: filters.session,
                        appState: appState)
                } catch let error as PageRegistryError {
                    throw PageRPC.rpcError(error)
                }
                return ["pages": .array(listed), "registry": .string(registry.path)]
            }
        },
        "page-get": { params in
            try await mapRPCError {
                guard let raw = params["url"]?.stringValue else {
                    throw RPCError.invalidParams("url is required")
                }
                let url: String
                let pages: [RegisteredPage]
                do {
                    url = try PageRegistry.validatedURL(raw)
                    pages = try PageRegistry(devRoot: devRoot).pages()
                } catch let error as PageRegistryError {
                    throw PageRPC.rpcError(error)
                }
                guard let page = pages.first(where: { $0.url == url }) else {
                    throw RPCError.invalidParams("no page is registered at \(url)")
                }
                let detail = DecisionPageStatus.detail(page)
                return PageRPC.detailJSON(
                    page, detail: detail, sessionName: await sessionName(page, appState: appState))
            }
        },
        "page-remove": { params in
            try await mapRPCError {
                guard let url = params["url"]?.stringValue else {
                    throw RPCError.invalidParams("url is required")
                }
                let removed: RegisteredPage?
                do {
                    removed = try PageRegistry(devRoot: devRoot).remove(url: url)
                } catch let error as PageRegistryError {
                    throw PageRPC.rpcError(error)
                }
                guard let removed else {
                    throw RPCError.invalidParams("no page is registered at \(url); `crow page list` shows them")
                }
                return ["removed": .bool(true), "url": .string(removed.url)]
            }
        },
    ]
    return handlers
}

/// The registered pages, filtered and newest run first, each as `page-list`
/// returns it. `page-list` (and through it MCP's `list_pages`) and the
/// Artifacts strip (`list-artifacts`'s `pages`, CROW-1715) all read through
/// here, so they list the same pages with the same `waiting` count. Throws
/// when `pages.json` can't be read.
func listedPageJSON(
    registry: PageRegistry, surface: String?, session: String?, appState: AppState
) async throws -> [JSONValue] {
    var listed: [JSONValue] = []
    for page in PageRPC.listed(try registry.pages(), surface: surface, session: session) {
        listed.append(await pageJSON(page, appState: appState))
    }
    return listed
}

/// A page with its counts read now and its session's name, while the session exists.
private func pageJSON(_ page: RegisteredPage, appState: AppState) async -> JSONValue {
    let summary = DecisionPageStatus.summarize(page)
    return PageRPC.pageJSON(page, summary: summary, sessionName: await sessionName(page, appState: appState))
}

/// The name of the session that registered `page`, while it exists.
private func sessionName(_ page: RegisteredPage, appState: AppState) async -> String? {
    await MainActor.run {
        guard let id = page.session.flatMap(UUID.init(uuidString:)) else { return nil }
        return appState.sessions.first(where: { $0.id == id })?.name
    }
}
