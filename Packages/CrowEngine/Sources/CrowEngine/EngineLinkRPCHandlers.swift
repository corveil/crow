import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// Session link CRUD.
///
/// Extracted from `makeEngineRouter`'s dictionary literal (CROW-1174). These
/// methods have no daemon registration — `crowd` answers them only via
/// `fallback: makeEngineRouter(ctx)`.
@MainActor
func makeEngineLinkHandlers(
    appState: AppState,
    store: JSONStore,
    loadConfig: @escaping @Sendable () async -> (String, AppConfig)? = { nil }
) -> [String: CommandRouter.Handler] {
    let capturedAppState = appState
    let capturedStore = store
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134 / CROW-1174).
    let handlers: [String: CommandRouter.Handler] = [
        "add-link": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr),
                  let label = params["label"]?.stringValue, !label.isEmpty,
                  let url = params["url"]?.stringValue, !url.isEmpty else {
                throw RPCError.invalidParams("session_id, label, url required (non-empty)")
            }
            let linkType = LinkType(rawValue: params["type"]?.stringValue ?? "custom") ?? .custom
            let role = try parseLinkRole(params["role"])
            // A secondary link is always `custom` (crow#1757), so no reader
            // of `.pr` / `.ticket` links can ever pick one up, even one that
            // reads `store.json` directly.
            if role == .secondary && linkType != .custom {
                throw RPCError.invalidParams("a secondary link is always type custom (got '\(linkType.rawValue)')")
            }
            if role == .secondary {
                return await MainActor.run {
                    addSecondaryLink(
                        sessionID: sessionID, label: label, url: url,
                        appState: capturedAppState, store: capturedStore)
                }
            }
            let link = SessionLink(sessionID: sessionID, label: label, url: url, linkType: linkType)
            // crow#1833: with the `threads.children` trial on, a second PR's
            // skip says why and what to do, and is recorded for the PR-link
            // pass to offer. Off, the skip stays as it was.
            let childrenOn = linkType == .pr ? await threadsChildrenOn(loadConfig) : false
            return await MainActor.run {
                // CROW-1220: `--type pr` is idempotent so the coder can re-run
                // after `gh pr create` without stacking extras. Automation
                // reads `links.first(where: { $0.linkType == .pr })` (#946);
                // a second PR row is ignored, not a second PR.
                let existing = capturedAppState.links(for: sessionID)
                if let match = existing.first(where: { $0.url == url })
                    ?? (linkType == .pr ? existing.first(where: { $0.linkType == .pr }) : nil) {
                    // Re-running `add-link --type ticket` on an existing row
                    // still heals a missing `ticketURL` (CROW-1244).
                    if linkType == .ticket || match.linkType == .ticket {
                        adoptTicketLink(sessionID: sessionID, appState: capturedAppState, store: capturedStore)
                    }
                    var result: [String: JSONValue] = [
                        "link_id": .string(match.id.uuidString),
                        "skipped": .bool(true),
                    ]
                    if childrenOn, let own = existing.first(where: { $0.linkType == .pr }), !samePR(own.url, url) {
                        result.merge(
                            secondPRSkip(
                                sessionID: sessionID, url: url, sessionPR: own.url,
                                appState: capturedAppState, store: capturedStore),
                            uniquingKeysWith: { _, new in new })
                    }
                    return result
                }
                // A primary link takes over a secondary one with the same URL
                // (crow#1757): the agent printed its PR before registering it.
                let key = SessionLinkCapture.dedupeKey(url)
                let promoted = Set(capturedAppState.allLinks(for: sessionID)
                    .filter { $0.isSecondary && SessionLinkCapture.dedupeKey($0.url) == key }
                    .map(\.id))
                if !promoted.isEmpty {
                    capturedAppState.links[sessionID]?.removeAll { promoted.contains($0.id) }
                }
                capturedAppState.links[sessionID, default: []].append(link)
                capturedStore.mutate { data in
                    if !promoted.isEmpty { data.links.removeAll { promoted.contains($0.id) } }
                    data.links.append(link)
                }
                if linkType == .ticket {
                    adoptTicketLink(sessionID: sessionID, appState: capturedAppState, store: capturedStore)
                }
                return [
                    "link_id": .string(link.id.uuidString),
                    "skipped": .bool(false),
                ]
            }
        },

        "list-links": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            // Both kinds, in the order they were added, each with its `role`
            // (crow#1757). `pinned` / `hidden` appear only when set.
            let lnks = await MainActor.run { capturedAppState.allLinks(for: id) }
            return ["links": .array(lnks.map(linkJSON))]
        },

        "remove-link": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let linkID = params["link_id"]?.stringValue.flatMap { UUID(uuidString: $0) }
            let url = params["url"]?.stringValue
            guard linkID != nil || url != nil else {
                throw RPCError.invalidParams("link_id or url required")
            }
            func matches(_ l: SessionLink) -> Bool {
                (linkID != nil && l.id == linkID) || (url != nil && l.url == url)
            }
            return await MainActor.run {
                let before = capturedAppState.allLinks(for: sessionID).count
                if var existing = capturedAppState.links[sessionID] {
                    existing.removeAll(where: matches)
                    capturedAppState.links[sessionID] = existing.isEmpty ? nil : existing
                }
                capturedStore.mutate { data in
                    data.links.removeAll { $0.sessionID == sessionID && matches($0) }
                }
                let removed = before - capturedAppState.allLinks(for: sessionID).count
                return ["removed": .int(removed)]
            }
        },

        "edit-link": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let linkID = params["link_id"]?.stringValue.flatMap { UUID(uuidString: $0) }
            let selectorURL = params["url"]?.stringValue
            guard linkID != nil || selectorURL != nil else {
                throw RPCError.invalidParams("link_id or url required to identify the link")
            }
            let newLabel = params["label"]?.stringValue
            let newURL = params["new_url"]?.stringValue
            // Blank label/URL would break URL-keyed consumers; reject them
            // like add-link does rather than silently wiping a field.
            if let newLabel, newLabel.trimmingCharacters(in: .whitespaces).isEmpty {
                throw RPCError.invalidParams("label must not be empty")
            }
            if let newURL, newURL.trimmingCharacters(in: .whitespaces).isEmpty {
                throw RPCError.invalidParams("new_url must not be empty")
            }
            var newType: LinkType?
            if let typeStr = params["type"]?.stringValue {
                guard let parsed = LinkType(rawValue: typeStr) else {
                    throw RPCError.invalidParams("invalid type '\(typeStr)' (expected ticket, pr, repo, or custom)")
                }
                newType = parsed
            }
            // Pin and hide a secondary link (crow#1757): what the Artifacts
            // strip's pin and remove buttons send.
            let newPinned = try parseOptionalBool(params["pinned"], name: "pinned")
            let newHidden = try parseOptionalBool(params["hidden"], name: "hidden")
            guard newLabel != nil || newURL != nil || newType != nil || newPinned != nil || newHidden != nil else {
                throw RPCError.invalidParams("at least one of label, new_url, type, pinned, hidden required")
            }
            func matches(_ l: SessionLink) -> Bool {
                (linkID != nil && l.id == linkID) || (selectorURL != nil && l.url == selectorURL)
            }
            func apply(_ l: inout SessionLink) {
                if let newLabel { l.label = newLabel }
                if let newURL { l.url = newURL }
                if let newType { l.linkType = newType }
                if let newPinned { l.pinned = newPinned ? true : nil }
                if let newHidden { l.hidden = newHidden ? true : nil }
            }
            return try await MainActor.run {
                let targets = capturedAppState.allLinks(for: sessionID).filter(matches)
                if targets.contains(where: \.isSecondary), let newType, newType != .custom {
                    throw RPCError.invalidParams("a secondary link is always type custom")
                }
                if (newPinned != nil || newHidden != nil), targets.contains(where: { !$0.isSecondary }) {
                    throw RPCError.invalidParams("pinned and hidden apply to secondary links only")
                }
                var updated = 0
                if var existing = capturedAppState.links[sessionID] {
                    for i in existing.indices where matches(existing[i]) {
                        apply(&existing[i])
                        updated += 1
                    }
                    capturedAppState.links[sessionID] = existing
                }
                capturedStore.mutate { data in
                    for i in data.links.indices where data.links[i].sessionID == sessionID && matches(data.links[i]) {
                        apply(&data.links[i])
                    }
                }
                return ["updated": .int(updated)]
            }
        },
    ]
    return handlers
}

/// Whether the `threads.children` trial is on (crow#1833). No config reads
/// as off.
private func threadsChildrenOn(_ loadConfig: @Sendable () async -> (String, AppConfig)?) async -> Bool {
    guard let (_, config) = await loadConfig() else { return false }
    return ExperimentFlags.isOn(.threadsChildren, in: config)
}

/// Whether two URLs name one pull request: by ``ChildSpawn/prKey(_:)`` when
/// both are GitHub PR URLs (another case, a trailing `/files`), else exactly.
func samePR(_ a: String, _ b: String) -> Bool {
    if let ka = ChildSpawn.prKey(a), let kb = ChildSpawn.prKey(b) { return ka == kb }
    return a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// What `add-link --type pr` adds to its skip for a second PR (crow#1833):
/// the reason, the way out, and the session's own PR. A GitHub PR's `url` is
/// recorded on the session (``Session/prLinkSkips``), so the PR-link pass
/// offers it a child once it shows among the viewer's open PRs. Anything
/// else (a GitLab merge request) is neither recorded nor sent to
/// `spawn-child`, which takes only GitHub PRs: its hint says to link it as
/// `custom`.
@MainActor
private func secondPRSkip(
    sessionID: UUID, url: String, sessionPR: String, appState: AppState, store: JSONStore
) -> [String: JSONValue] {
    if SecondPROffers.key(url) != nil,
       let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }),
       appState.sessions[idx].recordPRLinkSkip(url) {
        let session = appState.sessions[idx]
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) { data.sessions[i] = session }
        }
        CrowLog.automation("add-link: session=\(sessionID.uuidString) has a PR; recorded second PR \(url)")
    }
    return [
        "reason": .string("session_has_pr"),
        "hint": .string(secondPRHint(url)),
        "session_pr_url": .string(sessionPR),
    ]
}

/// The `hint` of a `session_has_pr` skip. Only a GitHub pull request is
/// sent to `spawn-child`; for anything else (a GitLab merge request), a
/// `custom` link is the way to record it, and the summary says so.
func secondPRHint(_ url: String) -> String {
    guard SecondPROffers.key(url) != nil else {
        return "One session, one PR: Crow watches only this session's first PR. `crow spawn-child` takes only "
            + "GitHub pull requests, so link this one with `crow add-link --type custom` and say in your summary "
            + "that nothing watches it."
    }
    return "One session, one PR: Crow watches only this session's first PR. Run `crow spawn-child --pr \(url)` "
        + "to give this PR its own session. Don't link it as custom. If its branch is checked out in this "
        + "session's primary worktree, switch that worktree back to this session's own branch first: a child "
        + "can't take the worktree you work in."
}

/// One link as `list-links` returns it.
func linkJSON(_ link: SessionLink) -> JSONValue {
    var object: [String: JSONValue] = [
        "id": .string(link.id.uuidString),
        "label": .string(link.label),
        "url": .string(link.url),
        "type": .string(link.linkType.rawValue),
        "role": .string(link.effectiveRole.rawValue),
    ]
    if link.isPinned { object["pinned"] = .bool(true) }
    if link.isHidden { object["hidden"] = .bool(true) }
    return .object(object)
}

/// `role` of an RPC: absent means primary.
private func parseLinkRole(_ value: JSONValue?) throws -> LinkRole {
    guard let value, value != .null else { return .primary }
    guard let raw = value.stringValue, let role = LinkRole(rawValue: raw) else {
        throw RPCError.invalidParams("invalid role (expected primary or secondary)")
    }
    return role
}

private func parseOptionalBool(_ value: JSONValue?, name: String) throws -> Bool? {
    guard let value, value != .null else { return nil }
    if case .bool(let b) = value { return b }
    switch value.stringValue?.lowercased() {
    case "true": return true
    case "false": return false
    default: throw RPCError.invalidParams("\(name) must be true or false")
    }
}

/// `add-link --secondary`: the same dedupe and cap as a captured link
/// (crow#1757). A URL the session already has, as a link of either kind or
/// as its ticket, is skipped.
@MainActor
private func addSecondaryLink(
    sessionID: UUID, label: String, url: String, appState: AppState, store: JSONStore
) -> [String: JSONValue] {
    let existing = appState.allLinks(for: sessionID)
    let key = SessionLinkCapture.dedupeKey(url)
    if let match = existing.first(where: { SessionLinkCapture.dedupeKey($0.url) == key }) {
        return ["link_id": .string(match.id.uuidString), "skipped": .bool(true)]
    }
    let ticketURL = appState.sessions.first(where: { $0.id == sessionID })?.ticketURL
    let merged = SessionLinkCapture.merge(
        [SessionLinkCapture.Candidate(label: label, url: url)],
        into: existing, sessionID: sessionID, ticketURL: ticketURL)
    guard let link = merged.added.first else {
        return ["skipped": .bool(true)]
    }
    SecondaryLinkCaptureService.apply(merged, sessionID: sessionID, appState: appState, store: store)
    return ["link_id": .string(link.id.uuidString), "skipped": .bool(false)]
}

/// Fill `session.ticketURL` / provider / number from the first `.ticket` link
/// when `set-ticket` never ran (CROW-1244). Mirrors `set-ticket`'s provider
/// detection, including pairing a task-only tracker with the workspace's code
/// provider. No-op when `ticketURL` is already set.
@MainActor
private func adoptTicketLink(sessionID: UUID, appState: AppState, store: JSONStore) {
    guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
    let links = appState.links(for: sessionID)
    guard appState.sessions[idx].adoptTicketMetadataFromLinks(links) else { return }
    if appState.sessions[idx].codeProvider == nil,
       appState.sessions[idx].provider?.isTaskOnly == true {
        let wtPath = appState.worktrees[sessionID]?
            .first(where: { $0.isPrimary })?.worktreePath
            ?? appState.worktrees[sessionID]?.first?.worktreePath
        appState.sessions[idx].codeProvider = SessionService.resolvedCodeProvider(
            forTask: appState.sessions[idx].provider, worktreePath: wtPath)
    }
    store.mutate { data in
        if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
            data.sessions[i] = appState.sessions[idx]
        }
    }
}
