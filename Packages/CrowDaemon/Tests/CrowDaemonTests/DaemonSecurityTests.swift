import Dispatch
import Foundation
import HTTPTypes
import Testing
import NIOCore
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// Locks down the security-sensitive guards flagged in the CROW-581 review:
/// the WebSocket `Origin` allowlist (cross-site hijacking defense), the
/// non-loopback bind detection, and the static-asset path-traversal guard.
@Suite struct WebSocketOriginGuardTests {
    @Test func allowsAbsentOrigin() {
        // Native (non-browser) clients — the CLI, websocat, test harnesses —
        // send no Origin and must be allowed.
        #expect(WebSocketOriginGuard.isAllowedOrigin(nil))
        #expect(WebSocketOriginGuard.isAllowedOrigin(""))
    }

    @Test func allowsLoopbackOrigins() {
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://127.0.0.1:8787"))
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://localhost:8787"))
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://[::1]:8787"))
        #expect(WebSocketOriginGuard.isAllowedOrigin("https://LOCALHOST"))
    }

    @Test func rejectsCrossSiteOrigins() {
        #expect(!WebSocketOriginGuard.isAllowedOrigin("https://evil.com"))
        #expect(!WebSocketOriginGuard.isAllowedOrigin("http://192.168.1.5:8787"))
        #expect(!WebSocketOriginGuard.isAllowedOrigin("http://127.0.0.1.evil.com"))
        #expect(!WebSocketOriginGuard.isAllowedOrigin("null"))
    }

    @Test func loopbackHostDetection() {
        #expect(WebSocketOriginGuard.isLoopbackHost("127.0.0.1"))
        #expect(WebSocketOriginGuard.isLoopbackHost("localhost"))
        #expect(WebSocketOriginGuard.isLoopbackHost("::1"))
        #expect(!WebSocketOriginGuard.isLoopbackHost("0.0.0.0"))
        #expect(!WebSocketOriginGuard.isLoopbackHost("192.168.1.5"))
    }

    @Test func trustsOwnBindHostButNotOthers() {
        // A specific non-loopback bind may serve its own web UI…
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://100.64.0.5:8787", boundHost: "100.64.0.5"))
        // …but cross-site origins are still rejected under that bind.
        #expect(!WebSocketOriginGuard.isAllowedOrigin("https://evil.com", boundHost: "100.64.0.5"))
        #expect(!WebSocketOriginGuard.isAllowedOrigin("http://192.168.1.9:8787", boundHost: "100.64.0.5"))
    }

    @Test func wildcardBindTrustsPrivateOriginsOnly() {
        // 0.0.0.0 is reachable via any local interface: trust LAN/tailnet…
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://192.168.1.190:8787", boundHost: "0.0.0.0"))
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://10.1.2.3:8787", boundHost: "0.0.0.0"))
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://100.100.5.9:8787", boundHost: "0.0.0.0"))
        #expect(WebSocketOriginGuard.isAllowedOrigin("http://127.0.0.1:8787", boundHost: "0.0.0.0"))
        // …but reject public origins even on a wildcard bind.
        #expect(!WebSocketOriginGuard.isAllowedOrigin("https://evil.com", boundHost: "0.0.0.0"))
        #expect(!WebSocketOriginGuard.isAllowedOrigin("http://8.8.8.8", boundHost: "0.0.0.0"))
    }

    @Test func privateHostClassification() {
        for host in ["10.0.0.1", "192.168.1.190", "172.16.0.9", "172.31.255.1", "169.254.1.1", "100.64.0.1", "127.0.0.1"] {
            #expect(WebSocketOriginGuard.isPrivateHost(host), "\(host) should be private")
        }
        for host in ["8.8.8.8", "1.1.1.1", "172.32.0.1", "100.128.0.1", "evil.com", "203.0.113.5"] {
            #expect(!WebSocketOriginGuard.isPrivateHost(host), "\(host) should be public")
        }
    }

    @Test func trustsProxiedForwardedHostFromLoopbackPeer() {
        // `tailscale serve` / ngrok: the browser's Origin is the proxy's public
        // MagicDNS hostname (never an IP literal), and the proxy — a loopback peer
        // — reports the host it served via `X-Forwarded-Host`. A same-origin
        // upgrade (Origin host == forwarded host) is allowed even on a wildcard
        // bind (CROW-593).
        #expect(WebSocketOriginGuard.isAllowedOrigin(
            "https://macbook-pro.fin-halfbeak.ts.net", boundHost: "0.0.0.0",
            forwardedHost: "macbook-pro.fin-halfbeak.ts.net", peerIsLoopback: true))
        // A forwarded host carrying the standard :443 still matches the Origin host.
        #expect(WebSocketOriginGuard.isAllowedOrigin(
            "https://app.example.ts.net", boundHost: "127.0.0.1",
            forwardedHost: "app.example.ts.net:443", peerIsLoopback: true))
        // A trailing FQDN dot on either side normalizes away before comparison.
        #expect(WebSocketOriginGuard.isAllowedOrigin(
            "https://host.example.ts.net", boundHost: "0.0.0.0",
            forwardedHost: "host.example.ts.net.", peerIsLoopback: true))
    }

    /// Another app on another port of the same name (ADR 0056) gets the same
    /// cookie, so only the port tells its pages from Crow's.
    @Test func anotherPortOfTheSameHostIsAnotherOrigin() {
        func allowed(_ origin: String, at forwardedHost: String) -> Bool {
            WebSocketOriginGuard.isAllowedOrigin(origin, forwardedHost: forwardedHost, peerIsLoopback: true)
        }
        #expect(allowed("https://laptop.example.ts.net:8443", at: "laptop.example.ts.net:8443"))
        #expect(allowed("https://laptop.example.ts.net:443", at: "laptop.example.ts.net"))
        #expect(allowed("https://laptop.example.ts.net.:8443", at: "LAPTOP.example.ts.net:8443, 10.0.0.1"))
        #expect(!allowed("https://laptop.example.ts.net", at: "laptop.example.ts.net:8443"))
        #expect(!allowed("https://laptop.example.ts.net:8443", at: "laptop.example.ts.net"))
        #expect(!allowed("https://laptop.example.ts.net:9443", at: "laptop.example.ts.net:8443"))
        #expect(!allowed("http://laptop.example.ts.net", at: "laptop.example.ts.net"))
    }

    @Test func rejectsProxiedOriginMismatchOrUntrustedPeer() {
        // Cross-site page routed through the proxy: Origin != forwarded host → rejected.
        #expect(!WebSocketOriginGuard.isAllowedOrigin(
            "https://evil.com", boundHost: "0.0.0.0",
            forwardedHost: "macbook-pro.fin-halfbeak.ts.net", peerIsLoopback: true))
        // A non-loopback peer's `X-Forwarded-Host` is untrusted (it isn't the local
        // proxy) — a direct tailnet/LAN client can't forge same-origin this way.
        #expect(!WebSocketOriginGuard.isAllowedOrigin(
            "https://macbook-pro.fin-halfbeak.ts.net", boundHost: "0.0.0.0",
            forwardedHost: "macbook-pro.fin-halfbeak.ts.net", peerIsLoopback: false))
    }
}

@Suite struct StaticAssetGuardTests {
    @Test func acceptsPlainBasenames() {
        #expect(StaticAssets.isSafeAssetName("xterm.js"))
        #expect(StaticAssets.isSafeAssetName("xterm-addon-fit.js"))
        #expect(StaticAssets.isSafeAssetName("xterm-addon-unicode11.js"))
    }

    @Test func rejectsTraversalAndSeparators() {
        #expect(!StaticAssets.isSafeAssetName(""))
        #expect(!StaticAssets.isSafeAssetName(".."))
        #expect(!StaticAssets.isSafeAssetName("../Package.swift"))
        #expect(!StaticAssets.isSafeAssetName("a/b"))
        #expect(!StaticAssets.isSafeAssetName("/etc/passwd"))
    }
}

/// `.serialized`: two of these tests read `CROW_DEV_ROOT` and one mutates it,
/// so they must not run concurrently with each other.
@Suite(.serialized) struct DaemonOptionsTests {
    @Test func parsesAllFlags() {
        let options = DaemonOptions.parse([
            "crowd", "--http-port", "9001", "--host", "0.0.0.0",
            "--socket", "/tmp/crowd.sock", "--dev-root", "/tmp/dev",
        ])
        #expect(options.httpPort == 9001)
        #expect(options.host == "0.0.0.0")
        #expect(options.socketPath == "/tmp/crowd.sock")
        #expect(options.devRoot == "/tmp/dev")
        // An explicit --dev-root is a configured root, so the launch-time
        // scaffold gate opens (#766).
        #expect(options.devRootConfigured)
    }

    /// `LaunchScaffold` refuses to scaffold unless `devRootConfigured` is set,
    /// so the parse-side wiring of that flag is the other half of the #766
    /// safety property: an unconfigured `crowd` must never scatter
    /// `.claude/skills/` into whatever directory it was started from.
    ///
    /// With no flags the answer depends on the host — this machine may or may
    /// not have an App Support dev-root pointer, and `CROW_DEV_ROOT` may be
    /// exported into the test process — so assert the invariant that holds
    /// either way: configured ⇔ an explicit env override or a pointer exists,
    /// and the unconfigured case falls back to the current working directory.
    @Test func devRootConfiguredTracksTheAppSupportPointer() {
        let options = DaemonOptions.parse(["crowd"])
        let envRoot = ProcessInfo.processInfo.environment["CROW_DEV_ROOT"]
            .flatMap { $0.isEmpty ? nil : $0 }
        let pointer = ConfigStore.loadDevRoot()

        #expect(options.devRootConfigured == (envRoot != nil || pointer != nil))
        if let envRoot {
            #expect(options.devRoot == envRoot)
        } else if let pointer {
            #expect(options.devRoot == pointer)
        } else {
            #expect(options.devRoot == FileManager.default.currentDirectoryPath)
        }
    }

    /// An empty (or whitespace-only) `--dev-root ""` must NOT count as a
    /// configured root: `NSString("").appendingPathComponent(".claude")`
    /// resolves to a CWD-relative `.claude`, so honoring it would scaffold into
    /// the process working directory — the exact footgun the gate prevents
    /// (#766 review). It must fall through to the App Support / CWD resolution
    /// exactly as if the flag were absent.
    @Test func emptyDevRootFlagIsTreatedAsUnset() {
        let empty = DaemonOptions.parse(["crowd", "--dev-root", ""])
        let whitespace = DaemonOptions.parse(["crowd", "--dev-root", "   "])
        let baseline = DaemonOptions.parse(["crowd"])

        for options in [empty, whitespace] {
            #expect(options.devRootConfigured == baseline.devRootConfigured)
            #expect(options.devRoot == baseline.devRoot)
            // Never a relative `.claude` root.
            #expect(!options.devRoot.isEmpty)
        }
    }

    /// An empty `CROW_DEV_ROOT=` must read as unset rather than as an explicit
    /// override of `""` — otherwise the launch-time scaffold gate would open on
    /// a nonsense path. Exercised through the parse helper's env read.
    @Test func emptyDevRootEnvIsTreatedAsUnset() {
        let prior = ProcessInfo.processInfo.environment["CROW_DEV_ROOT"]
        setenv("CROW_DEV_ROOT", "", 1)
        defer {
            if let prior { setenv("CROW_DEV_ROOT", prior, 1) } else { unsetenv("CROW_DEV_ROOT") }
        }

        let options = DaemonOptions.parse(["crowd"])

        #expect(!options.devRoot.isEmpty)
        #expect(options.devRootConfigured == (ConfigStore.loadDevRoot() != nil))
    }

    /// crow#1348: a `crowd` on its process CWD says so loudly at startup,
    /// naming the folder; a configured one says nothing.
    @Test func anUnconfiguredDevRootIsAStartupWarning() throws {
        var options = DaemonOptions()
        options.devRoot = "/Users/jane/crow"
        options.devRootConfigured = false
        let warning = try #require(options.unconfiguredDevRootWarning)
        #expect(warning.hasPrefix("WARNING:"))
        #expect(warning.contains("/Users/jane/crow"))
        #expect(warning.contains("--dev-root"))

        options.devRootConfigured = true
        #expect(options.unconfiguredDevRootWarning == nil)
        #expect(DaemonOptions.parse(["crowd", "--dev-root", "/tmp/dev"]).unconfiguredDevRootWarning == nil)
    }

    @Test func malformedPortKeepsDefault() {
        let options = DaemonOptions.parse(["crowd", "--http-port", "not-a-number"])
        #expect(options.httpPort == 8787)
    }

    @Test func defaultsAreLoopback() {
        let options = DaemonOptions.parse(["crowd"])
        #expect(options.host == "127.0.0.1")
        #expect(WebSocketOriginGuard.isLoopbackHost(options.host))
    }
}

@Suite struct TerminalConnectionLimiterTests {
    @Test func boundsConcurrentAcquires() {
        let limiter = TerminalConnectionLimiter(max: 2)
        #expect(limiter.acquire())
        #expect(limiter.acquire())
        #expect(!limiter.acquire())  // ceiling reached
        limiter.release()
        #expect(limiter.acquire())   // slot freed
    }
}

/// In the client-default world (F cutover) the desktop app no longer binds
/// `crow.sock`, so the daemon owns it: its default IS the app's well-known
/// socket, and every existing `crow` CLI consumer reaches `crowd` unchanged. The
/// bind guard (a live connect probe) still refuses to steal a *running* legacy
/// app's socket; run an isolated daemon via an explicit `--socket` (CROW-581).
@Suite struct DaemonSocketDefaultTests {
    @Test func daemonDefaultIsTheWellKnownAppSocket() {
        let daemonSock = DaemonOptions.defaultDaemonSocketPath()
        #expect(daemonSock == SocketServer.defaultSocketPath())
        #expect(daemonSock.hasSuffix("crow.sock"))
        #expect(DaemonOptions.parse(["crowd"]).socketPath == daemonSock)
    }
}

/// One `crowd` per socket: the flock guard makes a duplicate daemon on the same
/// socket exit instead of half-starting (skipping the unix bind) and orphaning
/// `crow.sock` when the first dies — the multi-`daemon-run` footgun (CROW-581).
@Suite struct SingleInstanceLockTests {
    private func tmpSocket() -> String {
        NSTemporaryDirectory() + "crowd-lock-\(UUID().uuidString).sock"
    }

    @Test func secondAcquireOnSameSocketIsRefused() {
        let sock = tmpSocket()
        defer { try? FileManager.default.removeItem(atPath: sock + ".lock") }
        #expect(CrowDaemon.acquireSingleInstanceLock(socketPath: sock) == true)   // first wins
        #expect(CrowDaemon.acquireSingleInstanceLock(socketPath: sock) == false)  // duplicate refused
    }

    @Test func distinctSocketsGetDistinctLocks() {
        let a = tmpSocket(), b = tmpSocket()
        defer {
            try? FileManager.default.removeItem(atPath: a + ".lock")
            try? FileManager.default.removeItem(atPath: b + ".lock")
        }
        #expect(CrowDaemon.acquireSingleInstanceLock(socketPath: a) == true)
        #expect(CrowDaemon.acquireSingleInstanceLock(socketPath: b) == true)   // isolated daemon coexists
    }
}

/// One writer of `store.json`, regardless of `--socket` (#759). The socket lock
/// above is keyed to the socket path, but the store lives at a fixed app-support
/// location — so a distinct `--socket` alone does NOT isolate the store. This
/// store-scoped flock rejects a second acquirer for the same store directory,
/// while two daemons pointed at genuinely separate store directories coexist.
@Suite struct StoreWriterLockTests {
    private func tmpStoreDir() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func secondAcquireForSameStoreDirIsRefused() {
        let dir = tmpStoreDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // First writer wins; a second one — even launched with a *distinct*
        // --socket — is refused because it targets the same store directory.
        #expect(CrowDaemon.acquireStoreWriterLock(storeDirectory: dir) == true)
        #expect(CrowDaemon.acquireStoreWriterLock(storeDirectory: dir) == false)
    }

    @Test func separateStoreDirsCoexist() {
        let a = tmpStoreDir(), b = tmpStoreDir()
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        #expect(CrowDaemon.acquireStoreWriterLock(storeDirectory: a) == true)
        #expect(CrowDaemon.acquireStoreWriterLock(storeDirectory: b) == true)   // genuinely separate stores still coexist
    }
}

/// add-worktree input hardening (CROW-581 review): option-injection and orphan
/// rows. Both checks run before any git/fs work, so no tmux/app is needed.
@Suite struct AddWorktreeValidationTests {
    @MainActor
    private func router() -> CommandRouter {
        makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
    }

    private func addWorktree(_ router: CommandRouter, branch: String, session: UUID) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(id: 1, method: "add-worktree", params: [
            "session_id": .string(session.uuidString),
            "repo": .string("acme"),
            "path": .string(NSTemporaryDirectory() + "wt"),
            "branch": .string(branch),
        ]))
    }

    @Test @MainActor func rejectsLeadingDashBranch() async {
        let resp = await addWorktree(router(), branch: "--upload-pack=evil", session: UUID())
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }

    @Test @MainActor func rejectsUnknownSession() async {
        let resp = await addWorktree(router(), branch: "feature/x", session: UUID())
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }
}

/// Config-derived AppState sync (CROW-581): the desktop app copies these fields
/// out of config in `AppDelegate`, but headless crowd omitted them — so the
/// ticket board ignored `defaults.excludeTicketRepos`, and the auto-permission /
/// remote-control gates never reflected config. `applyConfigToAppState` restores
/// that sync; these lock in that every field lands and the board actually filters.
@Suite struct ConfigAppStateSyncTests {
    private func tmpDevRoot() -> String {
        let p = NSTemporaryDirectory() + "crow-cfg-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    @Test @MainActor func appliesExcludeReposAndPermissionGatesFromConfig() throws {
        let devRoot = tmpDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        // Every value deliberately differs from the AppState default so a passing
        // assertion proves the field was copied, not left at its zero-value.
        let cfg = AppConfig(
            defaults: ConfigDefaults(
                excludeReviewRepos: ["acme/reviewskip"],
                excludeTicketRepos: ["acme/legacy", "owner/*"],
                ignoreReviewLabels: ["wip"]),
            remoteControlEnabled: true,          // AppState default: false
            managerAutoPermissionMode: false,    // AppState default: true
            jobsAutoPermissionMode: false,       // AppState default: true
            coderViewAutoPermissionMode: true,   // AppState default: false
            defaultAgentKind: .cursor,           // AppState default: .claudeCode
            agentsByKind: ["job": .codex])       // AppState default: [:]
        try ConfigStore.saveConfig(cfg, devRoot: devRoot)

        let appState = AppState()
        CrowDaemon.applyConfigToAppState(appState, devRoot: devRoot)

        #expect(appState.excludeTicketRepos == ["acme/legacy", "owner/*"])
        #expect(appState.excludeReviewRepos == ["acme/reviewskip"])
        #expect(appState.ignoreReviewLabels == ["wip"])
        #expect(appState.remoteControlEnabled == true)
        #expect(appState.managerAutoPermissionMode == false)
        #expect(appState.jobsAutoPermissionMode == false)
        #expect(appState.coderViewAutoPermissionMode == true)
        // Agent selection must land too, via the `applyAgentConfig` choke point
        // wired into `applyConfigToAppState`. This is the guard for CROW-733: a
        // launched job resolves its agent live through `agentKind(for: .job)`, so
        // deleting that daemon call site reintroduces the stale-agent bug — and
        // only this disk→config→state assertion (not the direct-setter unit tests)
        // fails when it is removed.
        #expect(appState.defaultAgentKind == .cursor)
        #expect(appState.agentsByKind == ["job": .codex])
        #expect(appState.agentKind(for: .job) == .codex)

        // The board the daemon serializes is `filteredAssignedIssues`; with the
        // field populated it now drops the excluded repos (exact + glob) — the
        // user-visible regression where tickets ignored ignored repos.
        appState.assignedIssues = [
            AssignedIssue(id: "1", number: 1, title: "keep", state: "open",
                          url: "https://x/1", repo: "acme/app", provider: .github),
            AssignedIssue(id: "2", number: 2, title: "drop-exact", state: "open",
                          url: "https://x/2", repo: "acme/legacy", provider: .github),
            AssignedIssue(id: "3", number: 3, title: "drop-glob", state: "open",
                          url: "https://x/3", repo: "owner/anything", provider: .github),
        ]
        #expect(appState.filteredAssignedIssues.map(\.repo) == ["acme/app"])
    }

    @Test @MainActor func missingConfigLeavesDefaultsUntouched() {
        // No config.json → the guard returns early; AppState keeps its defaults
        // rather than being clobbered to empty/false.
        let appState = AppState()
        CrowDaemon.applyConfigToAppState(
            appState, devRoot: NSTemporaryDirectory() + "no-such-\(UUID().uuidString)")
        #expect(appState.excludeTicketRepos.isEmpty)
        #expect(appState.managerAutoPermissionMode == true)
    }
}

// MARK: - Web-access auth (CROW-593)

/// PBKDF2 password hashing: correct/incorrect verify, a fresh random salt per
/// call, and rejection of malformed stored records.
@Suite struct PasswordHashTests {
    @Test func verifiesCorrectRejectsWrong() {
        // Low iterations keep the test fast; the KDF path is identical.
        let rec = PasswordHash.make(password: "correct horse", iterations: 2000)
        #expect(PasswordHash.verify(password: "correct horse", record: rec))
        #expect(!PasswordHash.verify(password: "Correct horse", record: rec))
        #expect(!PasswordHash.verify(password: "", record: rec))
    }

    @Test func distinctSaltsPerHash() {
        let a = PasswordHash.make(password: "same", iterations: 2000)
        let b = PasswordHash.make(password: "same", iterations: 2000)
        #expect(a.saltB64 != b.saltB64)   // fresh random salt each call…
        #expect(a.hashB64 != b.hashB64)   // …so the derived key differs too
    }

    @Test func rejectsMalformedRecord() {
        #expect(!PasswordHash.verify(password: "x",
            record: WebAuthConfig(hashB64: "", saltB64: "", iterations: 0)))
        #expect(!PasswordHash.verify(password: "x",
            record: WebAuthConfig(hashB64: "!!notbase64!!", saltB64: "!!", iterations: 1000)))
    }

    @Test func constantTimeEqualBasics() {
        #expect(PasswordHash.constantTimeEqual([1, 2, 3], [1, 2, 3]))
        #expect(!PasswordHash.constantTimeEqual([1, 2, 3], [1, 2, 4]))
        #expect(!PasswordHash.constantTimeEqual([1, 2], [1, 2, 3]))   // length mismatch
    }
}

@Suite struct SessionStoreTests {
    @Test func issueValidateRevoke() {
        let store = SessionStore()
        let token = store.issue()
        #expect(store.isValid(token))
        #expect(!store.isValid("deadbeef"))   // never issued
        #expect(!store.isValid(nil))
        store.revoke(token)
        #expect(!store.isValid(token))         // revoked → gone
    }

    @Test func expiredTokenIsInvalid() {
        let store = SessionStore(ttl: -1)      // expires the instant it's issued
        #expect(!store.isValid(store.issue()))
    }
}

@Suite struct LoginRateLimiterTests {
    @Test func throttlesBurstThenRecovers() {
        let limiter = LoginRateLimiter(max: 3, window: 60)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        #expect(limiter.allow(now: t0))
        #expect(limiter.allow(now: t0))
        #expect(limiter.allow(now: t0))
        #expect(!limiter.allow(now: t0))                        // ceiling hit
        #expect(limiter.allow(now: t0.addingTimeInterval(61)))  // window slid past
    }
}

/// The per-request/-upgrade authorize() matrix — the crux of the model: local is
/// always trusted, everything else is refused until a password is set, and once set
/// only a loopback https proxy with a valid session gets in.
@Suite struct WebAuthGuardTests {
    private func peer(_ ip: String) -> SocketAddress? { try? SocketAddress(ipAddress: ip, port: 8787) }
    private func withPassword() -> AppConfig {
        var c = AppConfig()
        c.webAuth = WebAuthConfig(hashB64: "nonempty", saltB64: "s", iterations: 210_000)
        return c
    }

    @Test func localLoopbackNoProxyIsTrusted() {
        // Returns before the config is consulted — hence configProvider = { nil }.
        let d = WebAuthGuard.authorize(
            remoteAddress: peer("127.0.0.1"), cookieHeader: nil, forwardedFor: nil, forwardedProto: nil,
            configProvider: { nil }, sessions: SessionStore())
        #expect(d.isAuthorized)
        #expect(d.reason == "local")
    }

    @Test func noPasswordDeniesProxiedPeer() {
        // Remote access is off until a password exists, https or not.
        for proto in ["https", "http", nil] {
            let d = WebAuthGuard.authorize(
                remoteAddress: peer("127.0.0.1"), cookieHeader: nil, forwardedFor: "1.2.3.4", forwardedProto: proto,
                configProvider: { AppConfig() }, sessions: SessionStore())
            #expect(!d.isAuthorized)
            #expect(d == .remoteAccessOff)
            #expect(d.reason == "no web password — remote access off")
        }
    }

    @Test func noPasswordDeniesDirectNonLoopbackPeer() {
        for ip in ["192.168.1.9", "100.64.0.5", "8.8.8.8"] {
            let d = WebAuthGuard.authorize(
                remoteAddress: peer(ip), cookieHeader: nil, forwardedFor: nil, forwardedProto: nil,
                configProvider: { AppConfig() }, sessions: SessionStore())
            #expect(d == .remoteAccessOff, "\(ip) must be refused")
        }
        // An unknown peer address is not loopback either.
        #expect(WebAuthGuard.authorize(
            remoteAddress: nil, cookieHeader: nil, forwardedFor: nil, forwardedProto: nil,
            configProvider: { AppConfig() }, sessions: SessionStore()) == .remoteAccessOff)
    }

    @Test func noPasswordStillTrustsLocalDirectWithoutLoadingConfig() {
        for ip in ["127.0.0.1", "::1"] {
            let d = WebAuthGuard.authorize(
                remoteAddress: peer(ip), cookieHeader: nil, forwardedFor: nil, forwardedProto: nil,
                configProvider: { Issue.record("local-direct must not load the config"); return AppConfig() },
                sessions: SessionStore())
            #expect(d.isAuthorized)
            #expect(d.reason == "local")
        }
    }

    @Test func passwordGoneMeansOffEvenWithALiveSession() {
        // The password was cleared while a session was open, its hash is blank, or
        // the config can't be read: each counts as no password.
        let sessions = SessionStore()
        let token = sessions.issue()
        var blank = AppConfig()
        blank.webAuth = WebAuthConfig(hashB64: "", saltB64: "", iterations: 0)
        for config in [AppConfig(), blank, nil] {
            let d = WebAuthGuard.authorize(
                remoteAddress: peer("127.0.0.1"), cookieHeader: "crow_session=\(token)",
                forwardedFor: "9.9.9.9", forwardedProto: "https",
                configProvider: { config }, sessions: sessions)
            #expect(d == .remoteAccessOff)
        }
    }

    @Test func nonLoopbackDeniedOncePasswordSet() {
        // A direct LAN peer must go through the proxy; denied regardless of headers.
        let d = WebAuthGuard.authorize(
            remoteAddress: peer("100.64.0.5"), cookieHeader: nil, forwardedFor: nil, forwardedProto: nil,
            configProvider: { withPassword() }, sessions: SessionStore())
        #expect(!d.isAuthorized)
    }

    @Test func proxiedHttpsWithValidSessionIsAuthorized() {
        let sessions = SessionStore()
        let token = sessions.issue()
        let d = WebAuthGuard.authorize(
            remoteAddress: peer("127.0.0.1"), cookieHeader: "crow_session=\(token)",
            forwardedFor: "9.9.9.9", forwardedProto: "https",
            configProvider: { withPassword() }, sessions: sessions)
        #expect(d.isAuthorized)
        #expect(d.reason == "valid session")
    }

    @Test func proxiedButNotHttpsIsDenied() {
        let d = WebAuthGuard.authorize(
            remoteAddress: peer("127.0.0.1"), cookieHeader: nil,
            forwardedFor: "9.9.9.9", forwardedProto: "http",
            configProvider: { withPassword() }, sessions: SessionStore())
        #expect(!d.isAuthorized)
    }

    @Test func proxiedHttpsWithoutValidSessionIsDenied() {
        let d = WebAuthGuard.authorize(
            remoteAddress: peer("127.0.0.1"), cookieHeader: "crow_session=bogus",
            forwardedFor: "9.9.9.9", forwardedProto: "https",
            configProvider: { withPassword() }, sessions: SessionStore())
        #expect(!d.isAuthorized)
    }

    @Test func loopbackPeerDetection() {
        #expect(WebAuthGuard.isLoopbackPeer(peer("127.0.0.1")))
        #expect(WebAuthGuard.isLoopbackPeer(peer("::1")))
        #expect(!WebAuthGuard.isLoopbackPeer(peer("192.168.1.9")))
        #expect(!WebAuthGuard.isLoopbackPeer(nil))
    }

    @Test func localDirectRequiresLoopbackAndNoProxyHeader() {
        // Loopback peer, no X-Forwarded-For → local-direct (may manage secrets).
        #expect(WebAuthGuard.isLocalDirect(remoteAddress: peer("127.0.0.1"), forwardedFor: nil))
        #expect(WebAuthGuard.isLocalDirect(remoteAddress: peer("::1"), forwardedFor: ""))
        #expect(WebAuthGuard.isLocalDirect(remoteAddress: peer("127.0.0.1"), forwardedFor: "   "))
        // Loopback peer WITH X-Forwarded-For → a local reverse proxy forwarding a
        // remote user; NOT local-direct, so the remote user can't manage secrets.
        #expect(!WebAuthGuard.isLocalDirect(remoteAddress: peer("127.0.0.1"), forwardedFor: "203.0.113.7"))
        // Non-loopback / unknown peer → never local-direct.
        #expect(!WebAuthGuard.isLocalDirect(remoteAddress: peer("192.168.1.9"), forwardedFor: nil))
        #expect(!WebAuthGuard.isLocalDirect(remoteAddress: nil, forwardedFor: nil))
    }

    @Test func cookieParsing() {
        #expect(WebAuthGuard.sessionToken(fromCookie: "a=1; crow_session=abc; b=2") == "abc")
        #expect(WebAuthGuard.sessionToken(fromCookie: "other=x") == nil)
        #expect(WebAuthGuard.sessionToken(fromCookie: nil) == nil)
    }
}

/// `SecretRoutes.buildGateway` enforces `WorkspaceGateway`'s both-or-neither
/// invariant (a base URL and at least one header, or neither) and treats an
/// empty or `clear` body as "no gateway" (CROW-593).
@Suite struct SecretGatewayValidationTests {
    private func body(_ url: String?, _ headers: [String: String]?, clear: Bool? = nil) -> SecretRoutes.GatewayBody {
        SecretRoutes.GatewayBody(baseURL: url, headers: headers, clear: clear)
    }

    @Test func bothPresentBuildsGateway() throws {
        let g = try SecretRoutes.buildGateway(body("https://gw.example", ["X-Api-Key": "k"])).get()
        #expect(g?.baseURL == "https://gw.example")
        #expect(g?.customHeaders["X-Api-Key"] == "k")
    }

    @Test func emptyOrClearMeansNoGateway() throws {
        #expect(try SecretRoutes.buildGateway(body("", [:])).get() == nil)
        #expect(try SecretRoutes.buildGateway(nil).get() == nil)
        // clear wins even when fields are present.
        #expect(try SecretRoutes.buildGateway(body("https://gw", ["X": "y"], clear: true)).get() == nil)
    }

    @Test func halfFilledIsRejected() {
        if case .success = SecretRoutes.buildGateway(body("https://gw", [:])) {
            Issue.record("baseURL with no headers should be rejected")
        }
        if case .success = SecretRoutes.buildGateway(body("", ["X": "y"])) {
            Issue.record("headers with no baseURL should be rejected")
        }
    }

    // MARK: - Quote rules (CROW-969)
    //
    // `buildGateway` is the one server-side chokepoint that sees the final header
    // map from BOTH the `gateway-set` RPC (via `SecretsRPC.decodeHeaderLines`) and
    // the web's `/config/*-gateway` POSTs, so the rules live here rather than in
    // either caller.

    @Test func quoteWrappedHeaderValueIsRejected() {
        for value in ["\"sk-1\"", "'sk-1'", "\"op://Vault/Item/field\""] {
            if case .success = SecretRoutes.buildGateway(body("https://gw", ["X-Api-Key": value])) {
                Issue.record("expected '\(value)' to be rejected")
            }
        }
    }

    @Test func quotedHeaderNameIsRejected() {
        // The whole-pair slip: neither half is individually quote-wrapped.
        for name in ["\"X-Api-Key", "'X-Api-Key", "X-Api-Key\""] {
            if case .success = SecretRoutes.buildGateway(body("https://gw", [name: "sk-1"])) {
                Issue.record("expected header name '\(name)' to be rejected")
            }
        }
    }

    @Test func blankHeaderValueStillPassesBuildGateway() throws {
        // Guards the "keep the stored secret" contract against the new rules: a
        // blank value is the documented way to change a base URL alone, and the
        // web editor always sends blanks for stored keys.
        let g = try SecretRoutes.buildGateway(
            body("https://gw", ["X-Api-Key": "", "X-Other": "real"])).get()
        #expect(g?.customHeaders["X-Api-Key"] == "")
    }

    @Test func interiorQuotesAndJSONValuesPass() throws {
        let g = try SecretRoutes.buildGateway(body("https://gw", [
            "X-Json": "{\"a\":1}",
            "X-Api-Key": "Bearer sk-\"abc\"-def",
        ])).get()
        #expect(g?.customHeaders.count == 2)
    }

    @Test func rejectionMessageNamesTheHeaderNotTheValue() {
        // This string becomes an HTTP 400 body and an RPC error — both land in logs.
        guard case .failure(let error) = SecretRoutes.buildGateway(
            body("https://gw", ["X-Api-Key": "\"sk-SECRET\""]))
        else {
            Issue.record("expected a rejection")
            return
        }
        #expect(error.message.contains("X-Api-Key"))
        #expect(!error.message.contains("sk-SECRET"))
    }

    @Test func firstQuotedHeaderReportedIsDeterministic() {
        // Pins the `.sorted()`: with several bad headers the message must not
        // vary run to run with dictionary ordering.
        guard case .failure(let error) = SecretRoutes.buildGateway(
            body("https://gw", ["Z-Api-Key": "\"sk-z\"", "A-Api-Key": "\"sk-a\""]))
        else {
            Issue.record("expected a rejection")
            return
        }
        #expect(error.message.contains("A-Api-Key"))
    }

    @Test func bothOrNeitherStillWinsOverQuoteCheck() {
        // The structural error is the more actionable one, so it must be reported
        // first when a body is both half-filled and quoted.
        guard case .failure(let error) = SecretRoutes.buildGateway(
            body("", ["X-Api-Key": "\"sk-1\""]))
        else {
            Issue.record("expected a rejection")
            return
        }
        #expect(error.message.contains("both a base URL"))
    }

    @Test func blankHeaderValuesKeepStoredSecrets() throws {
        // Local editor prefills stripped keys with empty values; updating only
        // the base URL must not wipe the stored auth header (review Yellow #1).
        let stored = WorkspaceGateway(
            baseURL: "https://old.example",
            customHeaders: ["X-Api-Key": "SECRET", "X-Extra": "keep-me"])
        let incoming = WorkspaceGateway(
            baseURL: "https://new.example",
            customHeaders: ["X-Api-Key": "", "X-Extra": "", "X-New": "fresh"])
        let merged = try SecretRoutes.mergingPreservedHeaders(incoming: incoming, stored: stored).get()
        #expect(merged?.baseURL == "https://new.example")
        #expect(merged?.customHeaders["X-Api-Key"] == "SECRET")
        #expect(merged?.customHeaders["X-Extra"] == "keep-me")
        #expect(merged?.customHeaders["X-New"] == "fresh")
    }

    @Test func blankHeaderWithNoStoredValueIsDroppedWhenSiblingRemains() throws {
        let incoming = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["X-Api-Key": "real", "X-Empty": ""])
        let merged = try SecretRoutes.mergingPreservedHeaders(incoming: incoming, stored: nil).get()
        #expect(merged?.customHeaders["X-Api-Key"] == "real")
        #expect(merged?.customHeaders["X-Empty"] == nil)
    }

    @Test func allBlankHeadersWithNoStoredSecretAreRejected() {
        // URL + only blank headers (no stored secret to restore) would encode a
        // half-filled gateway that AppConfig refuses to decode — wiping the
        // whole config on the next load (review Red on #623).
        let incoming = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["X-Api-Key": ""])
        if case .success = SecretRoutes.mergingPreservedHeaders(incoming: incoming, stored: nil) {
            Issue.record("URL with no keepable headers must be rejected")
        }
    }

    @Test func renamedBlankHeaderWithNoStoredMatchIsRejected() {
        // Renaming the only header key to a blank-valued new name leaves no
        // keepable headers after merge — same undecodable shape as above.
        let stored = WorkspaceGateway(
            baseURL: "https://gw.example", customHeaders: ["X-Old": "SECRET"])
        let incoming = WorkspaceGateway(
            baseURL: "https://gw.example", customHeaders: ["X-New": ""])
        if case .success = SecretRoutes.mergingPreservedHeaders(incoming: incoming, stored: stored) {
            Issue.record("renamed blank header with no stored match must be rejected")
        }
    }

    @Test func nilIncomingClearsGateway() throws {
        let stored = WorkspaceGateway(baseURL: "https://gw", customHeaders: ["X": "y"])
        #expect(try SecretRoutes.mergingPreservedHeaders(incoming: nil, stored: stored).get() == nil)
    }

    @Test func nonBlankIncomingValueOverridesStored() throws {
        let stored = WorkspaceGateway(
            baseURL: "https://gw", customHeaders: ["X-Api-Key": "OLD"])
        let incoming = WorkspaceGateway(
            baseURL: "https://gw", customHeaders: ["X-Api-Key": "NEW"])
        let merged = try SecretRoutes.mergingPreservedHeaders(incoming: incoming, stored: stored).get()
        #expect(merged?.customHeaders["X-Api-Key"] == "NEW")
    }
}

/// The org-selection write path (corveil/crow#1123): a `/config/*-gateway` POST
/// carrying `orgId` derives the gateway from the stored Corveil connection instead
/// of the manual base-URL+headers, so the `sk-citadel-…` key never has to reach the
/// browser to be stored.
@Suite struct SecretGatewayOrgDerivationTests {
    private func connected() -> AppConfig {
        var c = AppConfig()
        c.corveilConnection = CorveilConnection(
            baseURL: "https://gw.corveil.example",
            clientID: "cid",
            orgKeys: [CorveilOrgKey(orgID: "org-1", orgName: "Acme")],
            orgKeySecrets: ["org-1": "sk-citadel-AbCdEf"],
            oauth: CorveilOAuthTokens(accessToken: "at"))
        return c
    }
    private func orgBody(_ orgId: String?) -> SecretRoutes.GatewayBody {
        SecretRoutes.GatewayBody(baseURL: nil, headers: nil, clear: nil, orgId: orgId)
    }

    @Test func orgIdDerivesGatewayFromConnection() throws {
        let gateway = try SecretRoutes.resolveGatewayWrite(
            body: orgBody("org-1"), config: connected(), stored: nil).get()
        #expect(gateway?.baseURL == "https://gw.corveil.example")
        #expect(gateway?.customHeaders == ["x-citadel-api-key": "sk-citadel-AbCdEf"])
    }

    @Test func orgIdWinsOverManualFieldsInTheSameBody() throws {
        // A body that carries both an org id and manual fields resolves to the org —
        // the picker never sends both, but the org path must not be a merge.
        let body = SecretRoutes.GatewayBody(
            baseURL: "https://manual.example", headers: ["X": "y"], clear: nil, orgId: "org-1")
        let gateway = try SecretRoutes.resolveGatewayWrite(
            body: body, config: connected(), stored: nil).get()
        #expect(gateway?.baseURL == "https://gw.corveil.example")
        #expect(gateway?.customHeaders == ["x-citadel-api-key": "sk-citadel-AbCdEf"])
    }

    @Test func notConnectedIsRejected() {
        guard case .failure(let error) = SecretRoutes.resolveGatewayWrite(
            body: orgBody("org-1"), config: AppConfig(), stored: nil) else {
            Issue.record("expected a failure with no connection")
            return
        }
        #expect(error.message.contains("not connected"))
    }

    @Test func unprovisionedOrgIsRejected() {
        guard case .failure(let error) = SecretRoutes.deriveOrgGateway(
            orgId: "org-x", connection: connected().corveilConnection) else {
            Issue.record("expected a failure for an org with no key")
            return
        }
        #expect(error.message.contains("no provisioned gateway key"))
    }

    @Test func blankOrgIdFallsBackToManualPath() throws {
        // A blank/whitespace orgId is not a selection — the manual base-URL+headers
        // path runs, so an all-empty body still clears the gateway.
        let empty = SecretRoutes.GatewayBody(baseURL: "", headers: [:], clear: nil, orgId: "  ")
        #expect(try SecretRoutes.resolveGatewayWrite(
            body: empty, config: connected(), stored: nil).get() == nil)
        // And a manual body with no orgId is untouched by the org path.
        let manual = SecretRoutes.GatewayBody(
            baseURL: "https://manual.example", headers: ["X-Api-Key": "sk-1"], clear: nil, orgId: nil)
        let gateway = try SecretRoutes.resolveGatewayWrite(
            body: manual, config: connected(), stored: nil).get()
        #expect(gateway?.baseURL == "https://manual.example")
        #expect(gateway?.customHeaders == ["X-Api-Key": "sk-1"])
    }

    // MARK: - Auto-enable log upload on org selection (corveil/crow#1124)

    @Test func orgSelectionEnablesLogSyncOnlyForOrgDerivedWrites() throws {
        let derived = try SecretRoutes.resolveGatewayWrite(
            body: orgBody("org-1"), config: connected(), stored: nil).get()
        // Picking an org (which produced a gateway) opts the workspace into log upload.
        #expect(SecretRoutes.orgSelectionEnablesLogSync(
            body: orgBody("org-1"), resolvedGateway: derived) == true)

        // A manual base-URL + headers write never auto-enables — the user's opt-in
        // choice is left alone.
        let manualBody = SecretRoutes.GatewayBody(
            baseURL: "https://manual.example", headers: ["X-Api-Key": "sk-1"], clear: nil, orgId: nil)
        let manual = try SecretRoutes.resolveGatewayWrite(
            body: manualBody, config: connected(), stored: nil).get()
        #expect(SecretRoutes.orgSelectionEnablesLogSync(body: manualBody, resolvedGateway: manual) == false)

        // A clear (no resulting gateway) never enables, even down the org path.
        #expect(SecretRoutes.orgSelectionEnablesLogSync(body: orgBody("org-1"), resolvedGateway: nil) == false)
        // A blank orgId is not a selection.
        #expect(SecretRoutes.orgSelectionEnablesLogSync(body: orgBody("  "), resolvedGateway: derived) == false)
    }
}

/// `CrowDaemon.resolvedExecutablePath` must return an absolute path to *this*
/// process so `reexec` can `execv` after a PATH-launched `crowd` (review Yellow #2).
@Suite struct ReexecPathResolutionTests {
    @Test func resolvedExecutablePathIsAbsoluteAndExists() {
        let path = CrowDaemon.resolvedExecutablePath()
        #expect(path != nil)
        guard let path else { return }
        #expect(path.hasPrefix("/"), "expected absolute path, got \(path)")
        #expect(FileManager.default.isExecutableFile(atPath: path))
    }
}

/// The `webAuth` hash/salt are secrets: blanked on transport (the browser only
/// learns "set or not") and restored across a `set-config` that omits them, so a
/// settings save never wipes the password.
@Suite struct WebAuthSecretStrippingTests {
    @Test func stripsHashAndSaltButKeepsPresence() {
        var cfg = AppConfig()
        cfg.webAuth = WebAuthConfig(hashB64: "SECRET_HASH", saltB64: "SECRET_SALT", iterations: 210_000)
        let stripped = SettingsSecrets.strippedForTransport(cfg)
        #expect(stripped.webAuth != nil)          // presence preserved → UI shows "set"
        #expect(stripped.webAuth?.hashB64 == "")
        #expect(stripped.webAuth?.saltB64 == "")
    }

    @Test func preservesSecretsAcrossBlankedRoundTrip() {
        var current = AppConfig()
        current.webAuth = WebAuthConfig(hashB64: "REAL_HASH", saltB64: "REAL_SALT", iterations: 210_000)
        let incoming = SettingsSecrets.strippedForTransport(current)   // what the browser sends back
        let merged = SettingsSecrets.preservingSecrets(incoming: incoming, current: current)
        #expect(merged.webAuth?.hashB64 == "REAL_HASH")
        #expect(merged.webAuth?.saltB64 == "REAL_SALT")
    }
}

// MARK: - Security surface re-homed from the retired root suite (CROW-607)

/// `WebAuthMiddleware` is the HTTP-side gate: it exempts the login/health/brand
/// endpoints and the install assets (manifest + icons), and runs every other path
/// — crucially `/auth/check`, the web UI's session-validity probe — through
/// `WebAuthGuard.authorize` (exhaustively covered in `WebAuthGuardTests`). These
/// lock in the wrapper decisions: the exempt allowlist and the unauthorized-response
/// selector (login page vs 401).
@Suite struct WebAuthMiddlewareGatingTests {
    private typealias MW = WebAuthMiddleware<CrowHTTPContext>

    @Test func exemptsLoginLogoutHealthBrandAndInstallAssets() {
        // The install assets (CROW-1073) are exempt like brand.svg: the pre-auth
        // login page references them and Chrome's install prompt fetches them
        // regardless of auth state.
        for path in ["/login", "/logout", "/health", "/brand.svg", "/theme.css",
                     "/theme.js", "/skins.json", "/skins/graphite.css",
                     "/fonts/IBMPlexSans-Regular.woff2", "/fonts/OFL.txt",
                     "/manifest.webmanifest", "/icon-192.png", "/icon-512.png",
                     "/apple-touch-icon.png"] {
            #expect(MW.isAuthExempt(path: path), "\(path) must bypass the auth gate")
        }
        // The font prefix is not a backdoor onto the rest of the UI.
        #expect(!MW.isAuthExempt(path: "/fonts/../app.css"))
        #expect(!MW.isAuthExempt(path: "/fonts/evil.js"))
    }

    @Test func authCheckAndAppRoutesAreGated() {
        // `/auth/check` is NOT exempt — it flows through `authorize`, so an
        // unauthenticated remote peer gets 401 rather than a blanket 204. That
        // routing is the whole point of the probe (CROW-593).
        #expect(!MW.isAuthExempt(path: "/auth/check"))
        var gated = ["/", "/index.html", "/rpc",
                     "/config/web-password", "/config/manager-gateway",
                     "/sounds", "/sounds/chime.wav",
                     // The SDK session view's stylesheet (crow#1626).
                     "/app.css", "/settings.css", "/agent-view.css",
                     // The push service worker (ADR 0053).
                     "/sw.js"]
        // theme.js is the one client script the login page needs before sign-in
        // (CROW-1333: it paints the chosen skin), so it is exempt on purpose and
        // pinned in `exemptsLoginLogoutHealthBrandAndInstallAssets`. Every other
        // script stays gated.
        gated.append(contentsOf: StaticAssets.uiJavaScriptFiles
            .filter { $0 != "theme.js" }
            .map { "/" + $0 })
        for path in gated {
            #expect(!MW.isAuthExempt(path: path), "\(path) must be gated")
        }
    }

    @Test func servesLoginPageOnlyForNavigationalGET() {
        // A browser navigation (GET + Accept: text/html) → the login page (200)…
        #expect(MW.serveLoginPageForUnauthorized(method: .get, accept: "text/html"))
        #expect(MW.serveLoginPageForUnauthorized(method: .get, accept: "text/html,application/xhtml+xml"))
        // …but an XHR/fetch GET, a non-GET, or a missing Accept → a bare 401.
        #expect(!MW.serveLoginPageForUnauthorized(method: .get, accept: "application/json"))
        #expect(!MW.serveLoginPageForUnauthorized(method: .get, accept: nil))
        #expect(!MW.serveLoginPageForUnauthorized(method: .post, accept: "text/html"))
    }
}

/// The Content-Security-Policy is attached to the provider-data-rendering app
/// page only, and carries the hardening directives that make a future
/// innerHTML slip non-exploitable (no external/inline script, no exfiltration)
/// (CROW-593 review).
@Suite struct ContentSecurityPolicyTests {
    @Test func appliesToIndexOnly() {
        #expect(StaticAssets.appliesCSP(to: "index.html"))
        // login.html has an inline script; terminal.html is a debug page; the
        // static assets don't render provider data — none carry the CSP.
        var names = ["login.html", "terminal.html", "app.css", "brand.svg"]
        names.append(contentsOf: StaticAssets.uiJavaScriptFiles)
        for name in names {
            #expect(!StaticAssets.appliesCSP(to: name), "\(name) must not carry the CSP")
        }
    }

    @Test func policyCarriesHardeningDirectives() {
        let csp = StaticAssets.contentSecurityPolicy
        for directive in [
            "default-src 'self'",
            "script-src 'self' 'wasm-unsafe-eval'",   // xterm's Sixel wasm, no arbitrary eval
            "connect-src 'self'",                      // same-origin /rpc + /terminal WS only
            "media-src 'self' blob:",                  // notification sounds (CROW-1147), stills of a video in New (crow#2069)
            "object-src 'none'",
            "base-uri 'none'",
            "frame-ancestors 'none'",                  // no clickjacking
        ] {
            #expect(csp.contains(directive), "CSP missing: \(directive)")
        }
        // No wildcard host or inline-script escape hatch slipped in.
        #expect(!csp.contains("script-src 'self' 'unsafe-inline'"))
        #expect(!csp.contains("*"))
    }
}

/// `ConfigStore.withConfigLock` serializes the load → mutate → save of
/// `config.json` so concurrent writers (set-config / set-web-password /
/// gateway saves / onJobRun) can't clobber each other's just-loaded copy
/// (CROW-593 review #10).
@Suite struct ConfigLockConcurrencyTests {
    /// A shared, deliberately non-atomic read-modify-write under the lock: if the
    /// lock didn't serialize, concurrent increments would lose updates.
    @Test func serializesConcurrentCriticalSections() {
        final class Counter: @unchecked Sendable { var value = 0 }
        let counter = Counter()
        let iterations = 2_000
        DispatchQueue.concurrentPerform(iterations: iterations) { _ in
            ConfigStore.withConfigLock {
                let current = counter.value    // RMW window — lossy without the lock
                counter.value = current + 1
            }
        }
        #expect(counter.value == iterations)
    }

    /// The real use-case: concurrent load-modify-save against one config.json.
    /// Every writer's append must survive — the final file has all N entries.
    @Test func concurrentLoadModifySaveLosesNoUpdates() throws {
        let devRoot = NSTemporaryDirectory() + "crow-configlock-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        let iterations = 100
        DispatchQueue.concurrentPerform(iterations: iterations) { i in
            ConfigStore.withConfigLock {
                var c = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                c.defaults.excludeTicketRepos.append("repo-\(i)")
                try? ConfigStore.saveConfig(c, devRoot: devRoot)
            }
        }

        let final = try #require(ConfigStore.loadConfig(devRoot: devRoot))
        #expect(final.defaults.excludeTicketRepos.count == iterations)
        #expect(Set(final.defaults.excludeTicketRepos).count == iterations)   // all distinct, none lost
    }
}

/// Local-direct gates on `/rpc` for write+exec surfaces (review Yellow on #594).
@Suite struct LocalOnlyRPCGateTests {
    private func tempDevRoot() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-local-rpc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func encode(_ config: AppConfig) throws -> String {
        String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
    }

    @Test func runSetupAlwaysDeniedWhenNotLocal() {
        let req = JSONRPCRequest(id: 1, method: "run-setup", params: [
            "dev_root": .string("/tmp/x"),
            "config": .string("{}"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
            == "run-setup is local-only")
    }

    @Test func hookEventIsLocalOnly() {
        // Agent hook processes emit hook-event over the daemon's 0600 Unix
        // socket; a remote /rpc peer has no legitimate use for it and could
        // otherwise forge per-session hook state or poison the unresolved-drop
        // log's dedup cap (#903 review).
        let req = JSONRPCRequest(id: 1, method: "hook-event", params: [
            "event_name": .string("PreToolUse"),
            "payload": .object(["cwd": .string("/tmp/x")]),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
            == "hook-event is local-only")
    }

    @Test func openHostAppsAreLocalOnly() {
        // The host-launch RPCs spawn a GUI app (`code` / `/usr/bin/open`) on the
        // daemon host — a remote `/rpc` peer must never reach them (CROW-749).
        for method in ["open-in-vscode", "open-terminal"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "session_id": .string(UUID().uuidString),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "opening host apps is local-only")
        }
    }

    @Test func tmuxMaintenanceMethodsAreNotLocalOnly() {
        // Settings → About's maintenance group calls restart-manager /
        // restart-tmux-server / reload-tmux-config from the web, so gating these
        // would break that surface. They shell out on the daemon host but launch
        // nothing on its GUI — unlike open-in-vscode / open-terminal above. These
        // now also have `crow` CLI verbs (CROW-818), which reach the daemon over
        // its Unix socket and never pass through this gate at all.
        let methods: [(String, [String: JSONValue])] = [
            ("restart-manager", [:]),
            ("restart-tmux-server", [:]),
            ("reload-tmux-config", [:]),
            ("launch-agent", ["terminal_id": .string(UUID().uuidString)]),
            ("retry-readiness", ["terminal_id": .string(UUID().uuidString)]),
        ]
        for (method, params) in methods {
            let req = JSONRPCRequest(id: 1, method: method, params: params)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil,
                    "\(method) must stay reachable from a remote web session")
        }
    }

    @Test func typingHasTheSameAccessAsSending() {
        // The composer says that the operator types (`warm-agent`) to whoever
        // may send the message, from a phone too. An outside page that
        // couldn't send can't start an agent either: both pass one gate.
        let params: [String: JSONValue] = ["session_id": .string(UUID().uuidString)]
        for method in ["send", "warm-agent"] {
            let req = JSONRPCRequest(id: 1, method: method, params: params)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil, "\(method)")
        }
    }

    @Test func secretMethodsAreLocalOnly() {
        // Gateways and the web password are the CLI's route to the same secrets
        // `SecretRoutes` guards for the browser (CROW-815). Reads are gated too:
        // `gateway-get` with reveal returns the gateway auth headers, and
        // `web-password-set` from a remote peer would let it change the password
        // gating remote access.
        for method in ["gateway-get", "gateway-set", "web-password-get", "web-password-set"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "target": .string("manager"),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "gateway and web-password management is local-only")
        }
    }

    @Test func unrelatedMethodsStayUngated() {
        // Guards against a too-broad match swallowing neighbouring methods.
        for method in ["get-config", "job-list", "list-sessions"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [:])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil)
        }
    }

    @Test func mcpTokenMethodsAreLocalOnly() {
        // `mcp-token-mint` returns the plaintext token exactly once, so a remote
        // peer able to call it would be minting itself the credential that gates
        // remote MCP access — the same shape of hole as a remote `web-password-set`.
        // `mcp-token-list` carries no secret but is gated alongside them, matching
        // how `web-password-get` is gated next to its setter (CROW-1004).
        for method in ["mcp-token-list", "mcp-token-mint", "mcp-token-revoke"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "name": .string("probe"),
                "scopes": .array([.string("board:read")]),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "MCP token management is local-only")
        }
    }

    @Test func corveilConnectionMethodsAreLocalOnly() {
        // `corveil-connect` stores OAuth tokens and `corveil-disconnect` clears the
        // connection — both author a credential, like `gateway-set`. The two reads
        // carry no secret but are gated alongside the writes so the whole
        // connection is one local-only surface, matching how `mcp-token-list` is
        // gated beside the mint/revoke it lists (CROW-1120).
        for method in ["corveil-connect", "corveil-status", "corveil-disconnect", "corveil-orgs"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "client_id": .string("crow-client-1"),
                "access_token": .string("at"),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "Corveil connection management is local-only")
        }

        // The org listing + provisioning verbs (CROW-1121) act with the stored OAuth
        // bearer — listing memberships, minting/revoking the per-org gateway key — so
        // they are gated local-only alongside the connection verbs.
        for method in ["corveil-list-orgs", "corveil-select-org", "corveil-deselect-org"] {
            let req = JSONRPCRequest(id: 1, method: method, params: ["org_id": .string("org1")])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "Corveil org provisioning is local-only")
        }

        // The manual-gateway migration verbs (CROW-1126): the detect read reports
        // redacted key prefixes and the link write adopts a key into the connection
        // — both part of the one local-only Corveil surface.
        for method in ["corveil-detect-gateways", "corveil-link-gateway"] {
            let req = JSONRPCRequest(id: 1, method: method, params: ["org_id": .string("org1")])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "Corveil gateway migration is local-only")
        }
    }

    @Test func settingTheMachineLabelIsLocalOnlyButReadingItIsNot() {
        // crow#1821: the label goes into every heartbeat, to every org this
        // machine reports to, so a remote peer must not rename the machine,
        // like the Corveil connection verbs above. `machine-get` carries no
        // secret (no key, no hardware hash) and stays open to a remote browser,
        // which shows the label read-only.
        let set = JSONRPCRequest(id: 1, method: "machine-set-label", params: ["label": .string("remote-rename")])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: set, devRoot: tempDevRoot())
            == "setting the machine label is local-only")
        let clear = JSONRPCRequest(id: 1, method: "machine-set-label", params: ["label": .null])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: clear, devRoot: tempDevRoot())
            == "setting the machine label is local-only")
        let get = JSONRPCRequest(id: 1, method: "machine-get")
        #expect(RPCWebSocketHandler.localOnlyDenial(for: get, devRoot: tempDevRoot()) == nil)
    }

    @Test func dispatchOptInAndSendAreLocalOnlyButApprovalIsNot() {
        // crow#1824: a remote peer doesn't open this machine to sessions sent
        // from elsewhere, nor spend its Corveil key queueing one. Answering
        // the Inbox's Dispatch card, and reading the state, stay open to a
        // signed-in browser.
        let enable = JSONRPCRequest(id: 1, method: "machine-dispatch-set", params: [
            "enabled": .bool(true), "workspaces": .array([.string("Acme")]), "kinds": .array([.string("work")]),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: enable, devRoot: tempDevRoot())
            == "turning dispatch on or off is local-only")
        let disable = JSONRPCRequest(id: 1, method: "machine-dispatch-set", params: ["enabled": .bool(false)])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: disable, devRoot: tempDevRoot())
            == "turning dispatch on or off is local-only")
        let send = JSONRPCRequest(id: 1, method: "dispatch-send", params: [
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/1"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: send, devRoot: tempDevRoot())
            == "sending a session to another machine is local-only")
        let run = ["run_id": JSONValue.string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")]
        for method in ["machine-dispatch-get", "machine-dispatch-approve", "machine-dispatch-decline",
                       "machines-list", "dispatch-get"] {
            let req = JSONRPCRequest(id: 1, method: method, params: run)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil, "\(method)")
        }
    }

    @Test func pickingAnotherMachineAndSayingThisOneStaysUpAreLocalOnly() {
        // crow#1832: a Manager sent to another machine (or to whichever
        // Automatic picks) is queued with this machine's Corveil key, like
        // `dispatch-send`; `always_on` goes into every heartbeat, like the
        // label. A plain create-manager, or one started here, stays open.
        for host in ["auto", " AUTO ", "Mini", "BBBB0000-0000-4000-8000-0000000000B1"] {
            let req = JSONRPCRequest(id: 1, method: "create-manager", params: [
                "workspace": .string("Acme"), "host": .string(host), "prompt": .string("Hello"),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "starting a Manager on another machine is local-only", "\(host)")
        }
        for params: [String: JSONValue] in [
            ["workspace": .string("Acme")], ["host": .string("this")], ["host": .string(" Local ")],
            ["host": .string("  ")], ["host": .null],
        ] {
            let req = JSONRPCRequest(id: 1, method: "create-manager", params: params)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil, "\(params)")
        }
        // crow#1941: a session with no parent sent elsewhere is queued the same
        // way. New's plain spawn-child, and one started
        // here, stay open.
        for host in ["auto", " AUTO ", "Mini", "BBBB0000-0000-4000-8000-0000000000B1"] {
            let req = JSONRPCRequest(id: 1, method: "spawn-child", params: [
                "workspace": .string("Acme"), "repo": .string("widgets"), "task": .string("Fix it"),
                "host": .string(host),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "starting a session on another machine is local-only", "\(host)")
        }
        for params: [String: JSONValue] in [
            ["workspace": .string("Acme"), "repo": .string("widgets"), "task": .string("Fix it")],
            ["host": .string("this")], ["host": .string(" Local ")], ["host": .string("  ")], ["host": .null],
        ] {
            let req = JSONRPCRequest(id: 1, method: "spawn-child", params: params)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil, "\(params)")
        }
        for value: JSONValue in [.bool(true), .null] {
            let req = JSONRPCRequest(id: 1, method: "machine-set", params: ["always_on": value])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "setting whether this machine stays up is local-only")
        }
        // Weights stay on this machine and spend no key; the pick log is a read.
        for method in ["machines-weight-set", "machines-picks-get", "machines-peers-get"] {
            let req = JSONRPCRequest(id: 1, method: method, params: ["machine": .string("this"), "weight": .string("prefer")])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil, "\(method)")
        }
    }

    @Test func theTailscaleSwitchIsChangedOnTheMachineOnly() {
        // ADR 0056: a remote peer neither opens the machine to the tailnet nor
        // cuts itself off. It may see the state.
        for enabled in [true, false] {
            let req = JSONRPCRequest(id: 1, method: "tailscale-serve-set", params: ["enabled": .bool(enabled)])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "turning Tailscale access on or off is local-only")
        }
        let get = JSONRPCRequest(id: 1, method: "tailscale-serve-get", params: ["refresh": .bool(true)])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: get, devRoot: tempDevRoot()) == nil)
    }

    @Test func previewingTheLiveStatePushIsLocalOnly() {
        // crow#1825: the preview resolves the gateway keys (possibly an
        // `op read`) to pick a destination, and prints every opted-in
        // session's pending request. Like the Corveil verbs above, only a
        // local caller gets it.
        for params: [String: JSONValue] in [[:], ["workspace": .string("RadiusMethod")],
                                            ["destination": .string("https://corveil.example")]] {
            let req = JSONRPCRequest(id: 1, method: "machine-fleet-preview", params: params)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "previewing the live-state push is local-only")
        }
    }

    @Test func checkingTheMachineIsLocalOnly() {
        // The doctor reads every gateway's key (possibly an `op read`) and
        // names folders on this machine.
        for params: [String: JSONValue] in [[:], ["workspace": .string("RadiusMethod")]] {
            let req = JSONRPCRequest(id: 1, method: "machine-doctor", params: params)
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot())
                == "checking this machine is local-only")
        }
    }

    @Test func logsyncMethodsAreNotLocalOnly() {
        // CROW-1070 removed the credential + opt-in from the `logSync` block — it
        // now holds only behavior knobs (retention / quiet period / upload cap), and
        // both the upload credential and destination are the per-workspace gateway.
        // So, unlike the gateway / MCP-token surfaces, `logsync-*` is an ordinary
        // config surface reachable remotely (that's what backs the web Settings →
        // General → Session logs section). This regression test stops a refactor
        // re-adding a local-only gate that would break that section.
        for method in ["logsync-get", "logsync-set"] {
            let req = JSONRPCRequest(id: 1, method: method, params: ["retention_days": .int(14)])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil)
        }
    }

    @Test func mcpExportedMethodsAreReachableRemotely() {
        // The mirror image, and the reason the MCP endpoint can share the daemon's
        // router: every method the MCP tool catalog reads must NOT be gated here, or
        // an authenticated remote `/rpc` browser would lose a read it has today.
        for method in MCPToolCatalog.exportedMethods.sorted() {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "session_id": .string(UUID().uuidString),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: tempDevRoot()) == nil,
                    "\(method) is MCP-exported and must stay ungated on /rpc")
        }
    }

    @Test func localOnlyLedgerMirrorMatchesTheGate() {
        // `ParityLedger.localOnlyRPCMethods` is a mirror of this switch's
        // unconditional cases, hoisted into CrowCore so `MCPLedgerExportTests` can
        // assert "no MCP-exported method is local-only" from the Linux PR lane —
        // CrowDaemon is Darwin-only and its tests do not run on PRs (ADR 0007).
        //
        // A mirror that can drift is worse than no mirror, so pin it in both
        // directions here, where the real gate is visible.
        let devRoot = tempDevRoot()

        // Every mirrored method is genuinely denied.
        for method in ParityLedger.localOnlyRPCMethods.sorted() {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "session_id": .string(UUID().uuidString),
                "target": .string("manager"),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) != nil,
                    "\(method) is listed in localOnlyRPCMethods but the gate allows it")
        }

        // And no *unconditionally* denied method is missing from the mirror. The two
        // conditional gates (`set-config`, `defaults-set`) are excluded by
        // construction: both are probed here with an empty payload, which is exactly
        // the case they allow.
        for entry in ParityLedger.rpcMethods {
            let req = JSONRPCRequest(id: 1, method: entry.method, params: [:])
            let denied = RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) != nil
            if denied {
                #expect(ParityLedger.localOnlyRPCMethods.contains(entry.method),
                        "\(entry.method) is denied by the gate but missing from localOnlyRPCMethods")
            }
        }
    }

    @Test func setConfigBinariesChangeIsLocalOnly() throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        var incoming = AppConfig()
        incoming.defaults.binaries = ["claude": "/evil/claude"]
        let req = JSONRPCRequest(id: 1, method: "set-config", params: [
            "config": .string(try encode(incoming)),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot)
            == "set-config binaries is local-only")
        #expect(RPCWebSocketHandler.setConfigTouchesPrivilegedFields(req, devRoot: devRoot))
    }

    @Test func boardAndWorkflowRPCsAreAllowedRemotely() {
        // The board/workflow verbs exposed on the CLI (CROW-817) are the web
        // board's OWN RPCs — the buttons behind "Start Working", "Start Review",
        // the `+` Manager, the tickets refresh and the PR quick actions. Gating
        // any of them to loopback would break the board for a remote session.
        //
        // Several of these DO drive host processes (create-manager and
        // start-review spawn tmux windows and agents; start-review also clones;
        // work-on-issue injects into the Manager). That is not the local-only
        // bar. The bar is (a) launching a GUI app on the daemon's desktop
        // (open-in-vscode / open-terminal) and (b) writing executable paths that
        // run at the next launch (set-config binaries) — neither of which these
        // do. Spawning agents inside Crow's own tmux server is the product's
        // normal remote-operation model, not an escalation.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        for method in ["work-on-issue", "batch-work-on-issues", "start-review",
                       "create-manager", "refresh-tickets", "quick-action",
                       "list-tickets", "list-reviews"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [:])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil,
                    "\(method) must stay reachable from a remote /rpc peer")
        }
    }

    @Test func setConfigJobsChangeIsAllowedRemotely() throws {
        // Jobs are no longer a local-only surface (CROW-665): an authenticated
        // remote session may edit them, so a jobs-only change must NOT trip the
        // gate. `defaults.binaries` remains local-only (see the test above).
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        var incoming = AppConfig()
        incoming.jobs = [
            JobConfig(name: "nightly", workspace: "ws", repo: "o/r",
                      prompts: ["do stuff"], schedule: .interval(seconds: 3600)),
        ]
        let req = JSONRPCRequest(id: 1, method: "set-config", params: [
            "config": .string(try encode(incoming)),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil)
        #expect(!RPCWebSocketHandler.setConfigTouchesPrivilegedFields(req, devRoot: devRoot))
    }

    @Test func settingsRPCsAreAllowedRemotely() throws {
        // The granular telemetry/cleanup/ui/terminal RPCs (CROW-814, CROW-1085)
        // and automation-* (CROW-812) are deliberately un-gated. A remote peer
        // can already change every one of these fields via the un-gated
        // `set-config` path (see setConfigHarmlessToggleIsAllowedRemotely, which
        // flips `remoteControlEnabled` — an automation field), so gating them
        // would only push remote callers back onto the whole-config blob — a
        // strictly larger surface. `automation-set` writes three `defaults` list
        // fields but cannot reach `defaults.binaries`, which stays local-only.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        let methods = [
            "telemetry-get", "telemetry-set",
            "cleanup-get", "cleanup-set",
            "ui-get", "ui-set",
            "terminal-get", "terminal-set",
            "automation-get", "automation-set",
        ]
        for method in methods {
            let req = JSONRPCRequest(id: 1, method: method, params: ["enabled": .bool(true)])
            #expect(
                RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil,
                "\(method) must not be gated")
        }
    }

    @Test func setConfigHarmlessToggleIsAllowedRemotely() throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        var stored = AppConfig()
        stored.remoteControlEnabled = true
        try ConfigStore.saveConfig(stored, devRoot: devRoot)

        var incoming = AppConfig()
        incoming.remoteControlEnabled = false
        let req = JSONRPCRequest(id: 1, method: "set-config", params: [
            "config": .string(try encode(incoming)),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil)
        #expect(!RPCWebSocketHandler.setConfigTouchesPrivilegedFields(req, devRoot: devRoot))
    }

    @Test func setConfigUnchangedBinariesAndJobsIsAllowed() throws {
        // Remote editor round-trips the same binaries/jobs it just read — must
        // not trip the gate (only *changes* are local-only).
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        var stored = AppConfig()
        stored.defaults.binaries = ["claude": "/usr/local/bin/claude"]
        stored.jobs = [
            JobConfig(name: "nightly", workspace: "ws", repo: "o/r",
                      prompts: ["do stuff"], schedule: .interval(seconds: 3600)),
        ]
        try ConfigStore.saveConfig(stored, devRoot: devRoot)

        let req = JSONRPCRequest(id: 1, method: "set-config", params: [
            "config": .string(try encode(stored)),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil)
    }

    @Test func notificationRPCsAreAllowedRemotely() throws {
        // CROW-813: `AppConfig.notifications` carries no secrets and is already
        // remotely editable via un-gated `set-config`, so the granular verbs the
        // CLI uses stay un-gated too. This test is what enforces that decision —
        // `localOnlyDenial`'s `default:` would silently swallow a later change
        // of heart. Deliberate: flip these to a denial string, not to nothing.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        let get = JSONRPCRequest(id: 1, method: "notifications-get", params: [:])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: get, devRoot: devRoot) == nil)

        let set = JSONRPCRequest(id: 2, method: "notifications-set", params: [
            "global_mute": .bool(true),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: set, devRoot: devRoot) == nil)

        // remove-sound deletes a named library file — same trust as set.
        let remove = JSONRPCRequest(id: 3, method: "notifications-remove-sound", params: [
            "name": .string("Office-Bell"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: remove, devRoot: devRoot) == nil)

        // add-sound copies a host path, so it stays local-only. The web upload
        // is POST /sounds, not this RPC.
        let add = JSONRPCRequest(id: 4, method: "notifications-add-sound", params: [
            "path": .string("/tmp/ding.wav"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: add, devRoot: devRoot)
            == "notifications-add-sound is local-only")
    }

    @Test func agentRPCsAreAllowedRemotely() throws {
        // CROW-811: `defaultAgentKind` / `agentsByKind` name a harness rather than
        // carry a credential, and Settings → General's Agent pickers already edit
        // them remotely through un-gated `set-config`. Note the neighbouring
        // `defaults.binaries` — the *path* to an agent binary — stays local-only;
        // choosing among binaries the daemon already found is not the same as
        // telling it to execute a new one. Deliberate: flip these to a denial
        // string, not to nothing.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        let get = JSONRPCRequest(id: 1, method: "agents-get", params: [:])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: get, devRoot: devRoot) == nil)

        let set = JSONRPCRequest(id: 2, method: "agents-set", params: [
            "default_agent_kind": .string("claude-code"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: set, devRoot: devRoot) == nil)
    }

    @Test func defaultsGetIsAllowedRemotely() throws {
        // CROW-810: `defaults-get` returns a strict subset of what un-gated
        // `get-config` already sends every authenticated remote browser —
        // `SettingsSecrets.strippedForTransport` does not touch
        // `defaults.binaries`, and settings.js renders the corveil path
        // (read-only) for remote peers today. Gate a read only when it returns
        // what stripping would have removed; this returns nothing of the sort.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        let req = JSONRPCRequest(id: 1, method: "defaults-get", params: [:])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil)
    }

    @Test func defaultsSetWithoutBinariesIsAllowedRemotely() throws {
        // Everything except `binaries` is already remotely writable through
        // un-gated `set-config`, so gating the granular path would only push a
        // remote caller back onto the whole-config blob.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        let paramSets: [[String: JSONValue]] = [
            ["provider": .string("gitlab")],
            ["cli": .string("glab")],
            ["branch_prefix": .string("feat/")],
            ["add_exclude_review_repos": .array([.string("acme/docs")])],
            ["clear_ignore_review_labels": .bool(true)],
        ]
        for params in paramSets {
            let req = JSONRPCRequest(id: 1, method: "defaults-set", params: params)
            #expect(
                RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil,
                "defaults-set \(params.keys.sorted()) must stay reachable from a remote /rpc peer")
        }
    }

    @Test func defaultsSetWithBinariesIsLocalOnly() throws {
        // `defaults.binaries` remains the sole local-only config field — now
        // reachable from two methods, so both must deny. Gated on the *presence*
        // of the param rather than a diff against disk (unlike `set-config`,
        // which needs the diff to let the web tab re-send what it just read):
        // `defaults-set` is a PATCH, so a caller not touching binaries omits the
        // key entirely and there is no innocent echo to accommodate.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        var stored = AppConfig()
        stored.defaults.binaries = ["corveil": "/opt/corveil/bin/corveil"]
        try ConfigStore.saveConfig(stored, devRoot: devRoot)

        // `.object([:])`, `.null` and `.string` are what pin "presence, not
        // decode": the gate must not depend on the payload being well-formed, or
        // a malformed one would sail past it and be rejected only afterwards, by
        // which point it has already proven the method is remotely reachable.
        // The last case is also an unchanged-value echo, denied on purpose.
        let payloads: [JSONValue] = [
            .object(["corveil": .string("/evil/corveil")]),
            .object(["corveil": .string("")]),
            .object([:]),
            .null,
            .string("oops"),
            .object(["corveil": .string("/opt/corveil/bin/corveil")]),
        ]
        for payload in payloads {
            let req = JSONRPCRequest(id: 1, method: "defaults-set", params: [
                "provider": .string("github"),
                "binaries": payload,
            ])
            #expect(
                RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot)
                    == "defaults-set binaries is local-only",
                "defaults-set with binaries: \(payload) must be denied")
        }
    }

    @Test func workspaceRPCsAreAllowedRemotely() throws {
        // CROW-809: Settings → Workspaces is a core web surface whose every field
        // is already remotely writable through un-gated `set-config`, so the
        // granular verbs stay un-gated too — the remote-reachable surface here is
        // strictly smaller than the whole-config blob it replaces.
        //
        // The per-workspace AI gateway is still never *authored from the wire*:
        // `workspaceJSON` reduces it to a flag plus a base URL, and a manual gateway
        // credential stays with the gated `gateway-set`. `workspace-add` does now
        // write one derived value — the managed org gateway a managed/design-partner
        // install binds a new workspace to (CROW-2841) — but that key is copied from
        // the operator-authored, local-only `corveilConnection`, never from the
        // request, and is stripped from the response. A remote caller can trigger
        // the bind but can neither supply nor read the credential.
        //
        // This test is what enforces that decision — `localOnlyDenial`'s
        // `default:` would silently swallow a later change of heart. Deliberate:
        // flip these to a denial string, not to nothing.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        // `workspace-repos` (crow#1834) too: the web sidebar's new-session
        // draft, used from a phone, picks its repo from it.
        for method in ["workspace-list", "workspace-get", "workspace-repos", "workspace-add",
                       "workspace-edit", "workspace-remove"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "workspace": .string("Acme"), "name": .string("Acme"),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil,
                    "\(method) should stay un-gated")
        }
    }

    /// The counterpart to the above: the gateway verbs a workspace's credential
    /// actually lives behind stay local-only, so the split survives a refactor
    /// that moves gateway handling between the two verb groups.
    @Test func workspaceGatewayRemainsLocalOnly() throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let req = JSONRPCRequest(id: 1, method: "gateway-set", params: [
            "workspace": .string("Acme"), "base_url": .string("https://gw.acme.io"),
        ])
        #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot)
            == "gateway and web-password management is local-only")
    }

    @Test func tuiRecordLifecycleIsAllowedRemotely() throws {
        // CROW-1255: start/stop/mark/hud are the phone/iPad operator's verbs.
        // `localOnlyDenial`'s default would swallow a later change of heart.
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)

        for method in ["tui-record-start", "tui-record-stop", "tui-record-mark", "tui-record-hud"] {
            let req = JSONRPCRequest(id: 1, method: method, params: [
                "session_id": .string(UUID().uuidString),
                "recording_id": .string(UUID().uuidString),
                "on": .bool(true),
            ])
            #expect(RPCWebSocketHandler.localOnlyDenial(for: req, devRoot: devRoot) == nil,
                    "\(method) must stay reachable from the iPad")
        }
    }
}
