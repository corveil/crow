import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// HTTP-side web auth (CROW-593): a middleware that gates every route except the
/// login/health endpoints, plus `POST /login` (verify password → issue session
/// cookie) and `POST /logout`. Pairs with the WS-upgrade gates in
/// `RPCWebSocketHandler` / `TerminalWebSocket`.
enum WebAuthRoutes {
    struct LoginBody: Decodable { let password: String }

    static func mount(
        on router: Router<CrowHTTPContext>,
        sessions: SessionStore,
        loginLimiter: LoginRateLimiter,
        devRoot: String,
        webDir: String?
    ) {
        router.add(middleware: WebAuthMiddleware<CrowHTTPContext>(
            sessions: sessions, devRoot: devRoot, webDir: webDir, seenOrigin: .shared))

        router.post("/login") { request, _ -> Response in
            guard loginLimiter.allow() else { return Response(status: .tooManyRequests) }
            let buffer = try await request.body.collect(upTo: 4096)
            let password = (try? JSONDecoder().decode(LoginBody.self, from: Data(buffer.readableBytesView)))?.password
            guard let webAuth = ConfigStore.loadConfig(devRoot: devRoot)?.webAuth, !webAuth.hashB64.isEmpty,
                  let password, PasswordHash.verify(password: password, record: webAuth) else {
                return Response(status: .unauthorized)
            }
            let token = sessions.issue()
            var headers = HTTPFields()
            headers[.setCookie] = WebAuthGuard.setCookieValue(token: token, ttl: sessions.ttl)
            return Response(status: .noContent, headers: headers, body: .init())
        }

        router.post("/logout") { request, _ -> Response in
            sessions.revoke(WebAuthGuard.sessionToken(fromCookie: request.headers[.cookie]))
            var headers = HTTPFields()
            headers[.setCookie] = WebAuthGuard.clearCookieValue()
            return Response(status: .noContent, headers: headers, body: .init())
        }
    }
}

/// Requires `WebAuthGuard.authorize` for every route `isAuthExempt` doesn't list.
/// With a web password set, unauthenticated navigational GETs get the login page
/// (200) and other unauthenticated requests get 401. With none set, a request that
/// isn't local-direct gets 403: the "Remote access is off" page for a navigational
/// GET, a JSON body for anything else.
struct WebAuthMiddleware<Context: RemoteAddressRequestContext>: RouterMiddleware {
    let sessions: SessionStore
    let devRoot: String
    let webDir: String?
    /// Where an authorized request's proxied origin is recorded, for
    /// `mcp-connect-get` (CROW-1705). Nil records nothing, which is what a test
    /// router that doesn't pass one gets.
    var seenOrigin: MCPSeenOrigin? = nil

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        // A page load of `/login` is exempt but still checked for one thing: with no
        // web password the login form can't work, so it gets the 403 page too.
        let isLoginPageLoad = request.uri.path == "/login"
            && Self.serveLoginPageForUnauthorized(method: request.method, accept: request.headers[.accept])
        if Self.isAuthExempt(path: request.uri.path), !isLoginPageLoad {
            return try await next(request, context)
        }
        let decision = WebAuthGuard.authorize(
            remoteAddress: context.remoteAddress,
            cookieHeader: request.headers[.cookie],
            forwardedFor: request.headers[HTTPField.Name("x-forwarded-for")!],
            forwardedProto: request.headers[HTTPField.Name("x-forwarded-proto")!],
            configProvider: { ConfigStore.loadConfig(devRoot: devRoot) },
            sessions: sessions)
        if decision.isAuthorized {
            // Recorded only once the request is authorized, so a stranger on
            // the far side of the proxy can't plant the origin Settings and
            // `crow mcp connect` hand out. `MCPSeenOrigin` keeps only a loopback
            // peer's `X-Forwarded-Host`.
            seenOrigin?.record(
                forwardedHost: request.headers[HTTPField.Name("x-forwarded-host")!],
                forwardedProto: request.headers[HTTPField.Name("x-forwarded-proto")!],
                peerIsLoopback: WebAuthGuard.isLoopbackPeer(context.remoteAddress))
            return try await next(request, context)
        }
        let isPageLoad = Self.serveLoginPageForUnauthorized(method: request.method, accept: request.headers[.accept])
        if decision == .remoteAccessOff {
            return isPageLoad ? StaticAssets.remoteAccessOffPage(webDir: webDir) : Self.remoteAccessOffJSON()
        }
        if isPageLoad {
            return StaticAssets.loginPage(webDir: webDir, request: request)
        }
        return Response(status: .unauthorized)
    }

    /// The 403 for a request that isn't a page load (`fetch`, `POST /rpc`,
    /// `/auth/check`) while remote access is off. The web client looks for this
    /// `error` in a 403 from `/auth/check`, and then stops reconnecting for good.
    static func remoteAccessOffJSON() -> Response {
        let body = #"{"error":"remote_access_off","message":"Remote access is off: no web password is set. "#
            + #"Run crow web-password set on the machine that runs crowd, and connect through an HTTPS proxy "#
            + #"on that machine. Direct connections from other hosts are always refused."}"#
        return Response(
            status: .forbidden,
            headers: [
                .contentType: "application/json; charset=utf-8",
                .cacheControl: "no-store",
            ],
            body: .init(byteBuffer: ByteBuffer(string: body)))
    }

    /// Paths served without the web-auth gate: the login/logout endpoints, the
    /// health probe, the brand asset the login page needs before auth, theme.css
    /// and the bundled fonts (CROW-1316 — the pre-auth login page paints with
    /// them), theme.js and the skin catalog + skin CSS (CROW-1333 — the login
    /// page applies the browser's chosen skin the same way the app does), the
    /// web app manifest + its install icons (CROW-1073 — Chrome's install
    /// prompt fetches them regardless of auth state), and the MCP
    /// endpoint. Every other path (incl. `/auth/check`, `/`, `/rpc`, the secret
    /// POSTs) is gated.
    ///
    /// `/mcp` is exempt because it authenticates **differently and more strictly**
    /// (CROW-1004): this middleware gates on the `crow_session` cookie, trusts a
    /// local-direct peer without one, and refuses every remote peer while no web
    /// password is set — whereas `MCPRoutes` requires a valid, unexpired,
    /// scope-bearing bearer token on every request with no loopback bypass. Gating
    /// `/mcp` here would refuse every legitimate token client, which has no cookie
    /// and needs no web password. `MCPRoutesTests` pins the stricter behavior.
    ///
    /// The OAuth surface for `/mcp` (CROW-1465 — every path `MCPOAuth.isOAuthPath`
    /// accepts: the `.well-known` metadata and `/oauth/register|authorize|token`) is
    /// exempt on the same argument: a Claude connector has no cookie, and this
    /// middleware would wave a local consent through without a password. Instead the
    /// consent POST always demands the web password, and refuses outright when none
    /// is set.
    ///
    /// `CrowPeerDescriptor.path` is exempt because the operator's other Crows ask
    /// for it, and have no cookie (ADR 0055). `MachineDescriptorRoute` answers only
    /// while its trial flag is on, or to crowd's own check of its address
    /// (ADR 0056), and with nothing but this machine's id, label and build.
    ///
    /// `/fonts/<face>` is only a single safe component that is a font or the OFL
    /// text. A traversal or a script under that prefix stays gated.
    static func isBundledFont(path: String) -> Bool {
        let prefix = "/fonts/"
        guard path.hasPrefix(prefix) else { return false }
        let name = String(path.dropFirst(prefix.count))
        guard StaticAssets.isSafeAssetName(name) else { return false }
        return name == "OFL.txt"
            || name.hasSuffix(".woff2") || name.hasSuffix(".woff")
            || name.hasSuffix(".ttf") || name.hasSuffix(".otf")
    }

    /// `/skins/<id>.css` (CROW-1333): one well-formed skin id, nothing else
    /// under that prefix.
    static func isSkinCSS(path: String) -> Bool {
        let prefix = "/skins/"
        guard path.hasPrefix(prefix) else { return false }
        return StaticAssets.skinID(fromCSSFile: String(path.dropFirst(prefix.count))) != nil
    }

    static func isAuthExempt(path: String) -> Bool {
        if isBundledFont(path: path) { return true }
        return path == "/login" || path == "/logout" || path == "/health" || path == "/brand.svg"
            || path == "/theme.css" || path == "/theme.js" || path == "/skins.json"
            || isSkinCSS(path: path)
            || path == "/manifest.webmanifest" || path == "/icon-192.png"
            || path == "/icon-512.png" || path == "/apple-touch-icon.png"
            || path == "/mcp"
            || path == CrowPeerDescriptor.path
            || MCPOAuth.isOAuthPath(path)
    }

    /// Whether a refused request gets a page (the login page, or "Remote access is
    /// off") rather than a bare status: only for navigational GETs (an `Accept:
    /// text/html` GET), so XHR/fetch and WS-adjacent probes still get a clean 401
    /// or a JSON 403.
    static func serveLoginPageForUnauthorized(method: HTTPRequest.Method, accept: String?) -> Bool {
        method == .get && (accept ?? "").contains("text/html")
    }
}
