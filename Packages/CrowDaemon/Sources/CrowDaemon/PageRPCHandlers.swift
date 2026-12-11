import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// The decision-page registry (CROW-1712): `crow page register|list|remove`.
///
/// The registry is `{devRoot}/.claude/pages.json` (``PageRegistry``). Skills
/// register their page on every publish; `page-list` reads each page's local
/// `items.json` and last decisions read on every call, so its `waiting` count
/// moves as soon as a read-back lands, with no second register.
///
/// `page-register` is local-only in `RPCWebSocketHandler.localOnlyDenial`: it
/// records host paths that `page-list` then reads, like `skin-add`. The read
/// and `page-remove` are un-gated: neither takes a path.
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
                let pages: [RegisteredPage]
                do {
                    pages = try registry.pages()
                } catch let error as PageRegistryError {
                    throw PageRPC.rpcError(error)
                }
                var listed: [JSONValue] = []
                for page in PageRPC.listed(pages, surface: filters.surface, session: filters.session) {
                    listed.append(await pageJSON(page, appState: appState))
                }
                return ["pages": .array(listed), "registry": .string(registry.path)]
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

/// A page with its counts read now and its session's name, while the session exists.
private func pageJSON(_ page: RegisteredPage, appState: AppState) async -> JSONValue {
    let summary = DecisionPageStatus.summarize(page)
    let sessionName: String? = await MainActor.run {
        guard let id = page.session.flatMap(UUID.init(uuidString:)) else { return nil }
        return appState.sessions.first(where: { $0.id == id })?.name
    }
    return PageRPC.pageJSON(page, summary: summary, sessionName: sessionName)
}
