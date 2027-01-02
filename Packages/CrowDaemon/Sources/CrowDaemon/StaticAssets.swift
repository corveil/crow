import CrowCore
import CrowTerminal
import Crypto
import Foundation
import Hummingbird
import NIOCore

/// Serves the web UI (`/`, `/app.css`, `/app.js` and the CROW-1155 concern
/// scripts) from the daemon's own resource bundle and the xterm.js 6.0.0 assets
/// (`/xterm/*`) straight out of `CrowTerminal`'s bundle — so the browser reuses
/// the exact same xterm build as the macOS app instead of duplicating it
/// (CROW-581).
///
/// When `webDir` is set (`--web-dir` / `CROW_WEB_DIR`), the UI files are read
/// live from that source directory instead of the compiled bundle — edit +
/// refresh, no rebuild.
enum StaticAssets {
    /// Classic client scripts in `index.html` load order (CROW-1155 / CROW-1160 /
    /// CROW-1238 / CROW-1242 / CROW-1257). Exact literal paths — `crowd` has no
    /// catch-all. Settings tab bodies load before the Settings shell;
    /// `settings.js` is last. `session-modals.js` precedes sidebar callers.
    static let uiJavaScriptFiles = [
        "theme.js", "rpc.js", "motion.js", "web-diag.js", "notifications.js", "push.js", "webhooks.js", "session-modals.js",
        "brand-points.js", "brand-particles.js", "dom-morph.js", "session-needs.js", "sidebar.js", "sidebar-chrome.js",
        "machine-picker.js",
        "pr-glyphs.js", "recording-glyphs.js", "session-row.js", "session-menu.js", "merge-setting.js",
        "session-nesting.js",
        "session-snooze.js", "switcher.js",
        "session.js", "session-header.js", "runtime-switch.js", "session-tabs.js", "boards.js", "scorecard-board.js", "scorecard-merges.js",
        "tickets-board.js", "reviews-board.js", "scratch-board.js", "dispatch-log.js", "manager-list.js",
        "machines-graph.js", "machines-map.js", "ci-queue-view.js",
        "merge-train.js", "composer-box.js", "new-box.js", "new-box-files.js", "dictation.js", "new-box-record.js", "quick-spawn.js",
        "terminal.js", "message-copy.js", "composer-viewport.js", "chat.js", "agent-stream.js", "agent-timeline.js", "agent-view.js", "agent-history.js", "agent-requests.js", "agent-subagents.js", "agent-tools.js", "agent-background.js", "agent-composer.js", "agent-model-picker.js", "agent-slash.js", "agent-suggestion.js",
        "agent-components.js", "composer-focus.js", "inbox.js", "release-card.js", "release-approve.js",
        "tui-record.js", "setup.js",
        "router.js", "app.js",
        "settings-general.js", "settings-automation.js", "settings-notifications.js",
        "settings-webaccess.js", "settings-integrations.js", "settings-workspaces.js",
        "settings-jobs.js", "settings-experimental.js", "settings-about.js", "settings.js",
    ]

    /// `skins` adds the operator's custom skins and daemon-wide default
    /// (CROW-1334); nil serves the built-ins under `webDir` alone.
    /// `brandmark` reads the configured mark color per request (CROW-1469);
    /// the default serves gold.
    static func mount(on router: Router<CrowHTTPContext>, webDir: String? = nil,
                      skins: WebSkinSources? = nil,
                      brandmark: @escaping @Sendable () -> BrandmarkColor = { .default }) {
        let skinSources = skins ?? WebSkinSources(webDir: webDir)
        router.get("/") { req, _ in webResponse("index.html", webDir: webDir, request: req) }
        router.get("/index.html") { req, _ in webResponse("index.html", webDir: webDir, request: req) }
        // Login page (CROW-593) — reachable without auth; the auth middleware
        // also serves it as the fallback for unauthenticated navigational GETs.
        router.get("/login") { req, _ in webResponse("login.html", webDir: webDir, request: req) }
        router.get("/theme.css") { req, _ in webResponse("theme.css", webDir: webDir, request: req) }
        // Skins (CROW-1333): the catalog the Settings picker lists, and one
        // skin's CSS generated from web/skins/<id>.json. Auth-exempt with
        // theme.css so the login page paints in the chosen skin too.
        router.get("/skins.json") { req, _ in
            fileResponse(WebSkinCatalog.catalogJSON(skinSources), name: "skins.json", request: req)
        }
        router.get("/skins/:file") { req, context -> Response in
            guard let file = context.parameters.get("file"), let id = skinID(fromCSSFile: file),
                  let listed = WebSkinCatalog.skin(id: id, sources: skinSources) else {
                return Response(status: .notFound)
            }
            return fileResponse(Data(listed.skin.css().utf8), name: file, request: req)
        }
        router.get("/app.css") { req, _ in webResponse("app.css", webDir: webDir, request: req) }
        // Classic client scripts (CROW-1155). Each is an exact literal path with
        // the CROW-1024 revalidate policy, which `fileResponse` applies.
        for name in uiJavaScriptFiles {
            let file = name
            router.get("/\(file)") { req, _ in webResponse(file, webDir: webDir, request: req) }
        }
        // The push service worker (ADR 0053), registered by push.js. At the
        // root because a worker's path is the widest scope it can have.
        router.get("/sw.js") { req, _ in webResponse("sw.js", webDir: webDir, request: req) }
        // Dictation's audio-thread half, loaded by dictation.js when you talk.
        router.get("/dictation-worklet.js") { req, _ in webResponse("dictation-worklet.js", webDir: webDir, request: req) }
        // markdown-it 14.1.1 (MIT), vendored for the Chat view and the SDK
        // session view. Not in `uiJavaScriptFiles` — `chat.js` and
        // `agent-timeline.js` load it on first use, so the terminal view never
        // pays for it.
        router.get("/markdown-it.min.js") { req, _ in webResponse("markdown-it.min.js", webDir: webDir, request: req) }
        // Web Settings modal stylesheet (CROW-581) — split out of app.css.
        router.get("/settings.css") { req, _ in webResponse("settings.css", webDir: webDir, request: req) }
        // The SDK session view's stylesheet (crow#1626, agent-view.js).
        router.get("/agent-view.css") { req, _ in webResponse("agent-view.css", webDir: webDir, request: req) }
        // The static particle crow (CROW-1469) in the configured color, so the
        // favicon, the login card (before sign-in, when the page has no config),
        // the manifest and About all follow `sidebar.brandmarkColor` with no
        // client code. `?color=gold|pink` pins a variant: the web client uses it
        // to swap an in-page <img> the moment the setting changes, since the same
        // URL would keep showing the image the page already decoded. Both files
        // revalidate (`no-cache` + ETag), so a change also lands on reload.
        router.get("/brand.svg") { req, _ in
            let color = brandmarkColor(query: req.uri.queryParameters.get("color"), configured: brandmark)
            return webResponse(brandSVGFile(color), webDir: webDir, request: req)
        }
        // Web app manifest + install icons (CROW-1073) so Chrome installs Crow as a
        // standalone app with the Crow mark instead of a page screenshot. The manifest
        // and its PNG icons are auth-exempt (WebAuthMiddleware.isAuthExempt) like
        // brand.svg, so the pre-auth login page can reference them and Chrome's install
        // prompt can fetch them on a remote session.
        router.get("/manifest.webmanifest") { req, _ in webResponse("manifest.webmanifest", webDir: webDir, request: req) }
        router.get("/icon-192.png") { req, _ in webResponse("icon-192.png", webDir: webDir, request: req) }
        router.get("/icon-512.png") { req, _ in webResponse("icon-512.png", webDir: webDir, request: req) }
        router.get("/apple-touch-icon.png") { req, _ in webResponse("apple-touch-icon.png", webDir: webDir, request: req) }
        // Build info for the Settings → About tab, written by
        // scripts/generate-build-info.sh. 404s gracefully when absent (the daemon
        // stays buildable without it — CROW-581).
        router.get("/version.json") { req, _ in webResponse("version.json", webDir: webDir, request: req) }
        // Session-validity probe, gated by WebAuthMiddleware: 204 when the session
        // cookie is valid (or loopback), 401 when it isn't, 403 when no web password
        // is set and the peer is remote. The web UI polls this on disconnect to tell
        // "session expired" and "remote access is off" from "crowd is down" (CROW-593).
        router.get("/auth/check") { _, _ in Response(status: .noContent) }
        // The standalone single-terminal page from M1, kept for debugging.
        router.get("/terminal.html") { req, _ in webResponse("terminal.html", webDir: webDir, request: req) }

        // Bundled IBM Plex (CROW-1316). Basename-only, same traversal guard as
        // /xterm/:file. Auth-exempt so the login page can load faces before sign-in.
        router.get("/fonts/:file") { req, context -> Response in
            guard let file = context.parameters.get("file"), isSafeAssetName(file) else {
                return Response(status: .badRequest)
            }
            return fontResponse(file, webDir: webDir, request: req)
        }

        router.get("/xterm/:file") { req, context -> Response in
            // Basename-only guard against path traversal.
            guard let file = context.parameters.get("file"), isSafeAssetName(file) else {
                return Response(status: .badRequest)
            }
            guard let dir = BundledResources.xtermDirectoryURL,
                  let data = try? Data(contentsOf: dir.appendingPathComponent(file)) else {
                return Response(status: .notFound)
            }
            return fileResponse(data, name: file, request: req)
        }
    }

    /// The color `/brand.svg` serves: a valid `?color=` wins, else the setting.
    /// The setting is only read when the query doesn't decide, so a pinned
    /// request never touches config.json.
    static func brandmarkColor(query: String?, configured: () -> BrandmarkColor) -> BrandmarkColor {
        query.flatMap(BrandmarkColor.init(rawValue:)) ?? configured()
    }

    /// `brand-gold.svg` / `brand-pink.svg` under `web/`.
    static func brandSVGFile(_ color: BrandmarkColor) -> String { "brand-\(color.rawValue).svg" }

    /// `corveil-classic.css` → `corveil-classic`; nil for anything that is not a
    /// well-formed skin id plus `.css` (so no traversal reaches the catalog).
    static func skinID(fromCSSFile file: String) -> String? {
        guard file.hasSuffix(".css") else { return nil }
        let id = String(file.dropLast(4))
        return WebSkin.isValidID(id) ? id : nil
    }

    /// Whether `name` is a safe single path component for `/xterm/*`: non-empty,
    /// no separators, no `..`. The router decodes percent-escapes before this
    /// runs, so `%2e%2e`/`%2f` are caught here (CROW-581 review).
    static func isSafeAssetName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("..")
    }

    /// The login page as a 200 response — used by the auth middleware as the
    /// fallback for unauthenticated navigational GETs (CROW-593). The `request`,
    /// when the caller has one, lets the response answer a conditional GET.
    static func loginPage(webDir: String?, request: Request? = nil) -> Response {
        webResponse("login.html", webDir: webDir, request: request)
    }

    /// The "Remote access is off" page as a 403: what a remote page load gets while
    /// no web password is set. Never cached, so the reload after setting a password
    /// reaches the login page.
    static func remoteAccessOffPage(webDir: String?) -> Response {
        let page = webResponse("remote-off.html", webDir: webDir)
        guard page.status == .ok else {
            return Response(
                status: .forbidden,
                headers: [.contentType: "text/plain; charset=utf-8", .cacheControl: "no-store"],
                body: .init(byteBuffer: ByteBuffer(string: "Remote access is off. This Crow has no web password.\n")))
        }
        return Response(
            status: .forbidden,
            headers: [
                .contentType: "text/html; charset=utf-8",
                .xContentTypeOptions: "nosniff",
                .cacheControl: "no-store",
            ],
            body: page.body)
    }

    /// Load a web UI file — from `webDir` on disk when set (live/hot-reload),
    /// otherwise from the daemon bundle's `web/` resource directory.
    private static func webResponse(_ name: String, webDir: String?, request: Request? = nil) -> Response {
        if let webDir {
            let url = URL(fileURLWithPath: webDir).appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) {
                return fileResponse(data, name: name, request: request)
            }
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        guard let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "web"),
              let data = try? Data(contentsOf: url) else {
            return Response(status: .notFound)
        }
        return fileResponse(data, name: name, request: request)
    }

    /// A page this build can't serve, or nil. For its trial (ADR 0058): a build
    /// copied without its resources starts fine and shows nothing.
    static func missingFile() -> String? {
        [("index", "html"), ("app", "js"), ("version", "json")].first {
            Bundle.module.url(forResource: $0.0, withExtension: $0.1, subdirectory: "web") == nil
        }.map { "\($0.0).\($0.1)" }
    }

    /// A face or the OFL text under `web/fonts/`. `webDir` is the live source
    /// tree (`--web-dir`); otherwise the copy inside the daemon bundle.
    private static func fontResponse(_ name: String, webDir: String?, request: Request?) -> Response {
        if let webDir {
            let url = URL(fileURLWithPath: webDir).appendingPathComponent("fonts").appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) {
                return fileResponse(data, name: name, request: request)
            }
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        guard let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "web/fonts"),
              let data = try? Data(contentsOf: url) else {
            return Response(status: .notFound)
        }
        return fileResponse(data, name: name, request: request)
    }

    private static func fileResponse(_ data: Data, name: String, request: Request?) -> Response {
        var headers: HTTPFields = [
            .contentType: contentType(for: name),
            .xContentTypeOptions: "nosniff",
        ]
        // Content-Security-Policy on the main app page. It renders provider-sourced
        // strings (ticket/PR titles, branches, authors), so a future innerHTML slip
        // must not be able to pull external script or exfiltrate. Scoped to
        // index.html — login.html carries an inline script and terminal.html is a
        // debug-only page. `style-src 'unsafe-inline'` covers xterm's injected
        // renderer styles; blob:/data: cover its canvas/image atlases; `connect-src
        // 'self'` covers the same-origin /rpc + /terminal WebSockets (CROW-593 review).
        if appliesCSP(to: name) {
            headers[.contentSecurityPolicy] = contentSecurityPolicy
        }
        // Every file here, `/xterm/*` included, must be revalidated so a fresh build
        // lands on a normal reload instead of the browser running a stale
        // heuristically cached `app.js` (CROW-1024). `no-cache` = "may cache, but
        // revalidate before reuse"; the strong ETag lets that revalidation return an
        // empty 304 when the bytes are unchanged, so it stays cheap. Without a tag there
        // is nothing to revalidate with, and browsers download the file again on every
        // load, as they did with `/xterm/*` (1 MB).
        headers[.cacheControl] = "no-cache"

        // The compressed and the plain body are different bytes, so each has its own
        // strong tag (RFC 9110 §8.8.3.3). Both name the same content, so a client that
        // may be sent gzip gets a 304 for either, and the 304 repeats the tag the
        // client holds. One that refuses gzip is never told its gzip copy is good.
        let hash = contentHash(data)
        let plainTag = "\"\(hash)\"", gzipTag = "\"\(hash)-gzip\""
        let compressible = StaticAssetGzip.isCompressible(name)
        if compressible { headers[.vary] = "Accept-Encoding" }
        let gzipAllowed = compressible && StaticAssetGzip.isAccepted(request?.headers[.acceptEncoding])
        if let request,
           let held = (gzipAllowed ? [gzipTag, plainTag] : [plainTag])
               .first(where: { ifNoneMatch(request, matches: $0) }) {
            headers[.eTag] = held
            return Response(status: .notModified, headers: headers)
        }
        if gzipAllowed, let body = StaticGzipCache.shared.body(for: data, hash: hash) {
            headers[.eTag] = gzipTag
            headers[.contentEncoding] = "gzip"
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: body))
        }
        headers[.eTag] = plainTag
        return Response(
            status: .ok,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    /// The hex SHA-256 of `data`, which the ETags are made of. Content-based (not
    /// mtime/path), so identical bytes validate identically across installs and
    /// between the `webDir` and bundle sources (CROW-1024).
    private static func contentHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the request's `If-None-Match` matches `etag` (or is `*`). Handles a
    /// comma-separated list and an optional `W/` weak-validator prefix on each
    /// candidate, per RFC 9110 §13.1.2.
    static func ifNoneMatch(_ request: Request, matches etag: String) -> Bool {
        guard let header = request.headers[.ifNoneMatch] else { return false }
        if header.trimmingCharacters(in: .whitespaces) == "*" { return true }
        for raw in header.split(separator: ",") {
            var candidate = raw.trimmingCharacters(in: .whitespaces)
            if candidate.hasPrefix("W/") { candidate = String(candidate.dropFirst(2)) }
            if candidate == etag { return true }
        }
        return false
    }

    /// Whether the Content-Security-Policy is attached to `name`. Scoped to the
    /// main app page: `login.html` carries an inline script and `terminal.html`
    /// is a debug-only page, so neither gets it (CROW-593 review).
    static func appliesCSP(to name: String) -> Bool { name == "index.html" }

    static let contentSecurityPolicy = [
        "default-src 'self'",
        // `wasm-unsafe-eval` lets xterm's image addon compile its Sixel-decoder
        // WebAssembly without enabling arbitrary `eval` (CROW-593 review).
        "script-src 'self' 'wasm-unsafe-eval'",
        "style-src 'self' 'unsafe-inline'",
        "img-src 'self' data: blob:",
        "font-src 'self'",
        // Same-origin web app manifest (CROW-1073). Redundant with default-src 'self'
        // today, but explicit so a future default-src tightening can't break install.
        "manifest-src 'self'",
        "connect-src 'self'",
        // `blob:` is a video in New, still in the page while its stills are
        // taken (new-box-record.js, crow#2069).
        "media-src 'self' blob:",
        "worker-src 'self' blob:",
        "object-src 'none'",
        "base-uri 'none'",
        "frame-ancestors 'none'",
    ].joined(separator: "; ")

    private static func contentType(for file: String) -> String {
        if file.hasSuffix(".js") { return "text/javascript; charset=utf-8" }
        if file.hasSuffix(".css") { return "text/css; charset=utf-8" }
        if file.hasSuffix(".html") { return "text/html; charset=utf-8" }
        if file.hasSuffix(".svg") { return "image/svg+xml" }
        if file.hasSuffix(".json") { return "application/json; charset=utf-8" }
        if file.hasSuffix(".webmanifest") { return "application/manifest+json" }
        if file.hasSuffix(".png") { return "image/png" }
        if file.hasSuffix(".woff2") { return "font/woff2" }
        if file.hasSuffix(".woff") { return "font/woff" }
        if file.hasSuffix(".ttf") { return "font/ttf" }
        if file.hasSuffix(".otf") { return "font/otf" }
        if file.hasSuffix(".txt") { return "text/plain; charset=utf-8" }
        return "application/octet-stream"
    }
}
