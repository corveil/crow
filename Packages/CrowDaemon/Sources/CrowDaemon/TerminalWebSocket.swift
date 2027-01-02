import CrowCore
import CrowPersistence
import CrowTerminal
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdWebSocket
import NIOCore

/// Streams a PTY attached to a private grouped view of the shared tmux cockpit
/// to xterm.js over a WebSocket (`/terminal`). Replaces the macOS WKWebView
/// message bus with the same message types: raw PTY bytes out (binary), input
/// in (binary), and JSON control frames — `resize` and `select-window`.
///
/// Each connection opens its own grouped tmux session, so `select-window` shows
/// the chosen window without disturbing any other client — including the
/// running desktop app, which shares the same cockpit (CROW-581).
enum TerminalWebSocket {
    /// What xterm sends for Ctrl-C. Alone in its message: the same byte inside a
    /// paste is not someone asking for the output to stop.
    private static let interrupt = Data([0x03])

    static func mount(
        on router: Router<CrowWSContext>,
        cockpit: TerminalCockpit,
        boundHost: String,
        sessions: SessionStore,
        devRoot: String,
        tuiRecorder: TuiRecorder? = nil,
        makeOutbox: @escaping @Sendable () -> TerminalOutbox = { TerminalOutbox() }
    ) {
        router.ws("/terminal") { request, context in
            // Reject cross-site upgrades AND unauthenticated non-local access — a
            // plain attach yields an interactive shell, so an unguarded upgrade is
            // effectively RCE (CROW-581 review, CROW-593).
            let originOK = WebSocketOriginGuard.isAllowedOrigin(
                request.headers[.origin],
                boundHost: boundHost,
                forwardedHost: request.headers[HTTPField.Name("x-forwarded-host")!],
                peerIsLoopback: WebAuthGuard.isLoopbackPeer(context.remoteAddress))
            let auth = WebAuthGuard.authorize(
                remoteAddress: context.remoteAddress,
                cookieHeader: request.headers[.cookie],
                forwardedFor: request.headers[HTTPField.Name("x-forwarded-for")!],
                forwardedProto: request.headers[HTTPField.Name("x-forwarded-proto")!],
                configProvider: { ConfigStore.loadConfig(devRoot: devRoot) },
                sessions: sessions)
            return (originOK && auth.isAuthorized) ? .upgrade() : .dontUpgrade
        } onUpgrade: { inbound, outbound, wsContext in
            // Bound concurrent PTY + tmux attaches.
            guard TerminalConnectionLimiter.shared.acquire() else {
                try? await outbound.write(.text("[crow] terminal connection limit reached"))
                return
            }
            defer { TerminalConnectionLimiter.shared.release() }

            // Private grouped view of the cockpit — independent current-window,
            // torn down when the browser disconnects.
            let group = cockpit.openViewSession()
            defer { cockpit.closeViewSession(group) }

            // CROW-1403: attach at the size the target window already has, so
            // attaching never resizes it. `?window=` names the window the
            // browser is about to select; an index tmux doesn't know is a
            // harmless failed select-window.
            let requestedWindow = wsContext.request.uri.queryParameters["window"]
                .flatMap { Int(String($0)) }
                .flatMap { $0 >= 0 ? $0 : nil }
            let initialSize = cockpit.attachSize(group: group, window: requestedWindow)

            // deliverOnMainQueue: false — the daemon has no main run loop, so PTY
            // output is delivered synchronously on the PTY read queue and bridged
            // into this async task via the outbox.
            let pty = PTYProcess(deliverOnMainQueue: false)
            let outbox = makeOutbox()
            pty.onOutput = { [weak pty] data in
                outbox.append(data)
                // Nothing will be sent any more, so stop tmux from drawing for it.
                if outbox.overflowed { pty?.terminate() }
            }
            pty.onExit = { _ in outbox.finish() }

            do {
                try pty.start(
                    command: cockpit.attachCommand(group: group),
                    workingDirectory: nil,
                    initialSize: initialSize)
            } catch {
                return
            }

            // Connection-local tee (CROW-1255). A tiny slot so the inbound
            // task and outputTask can share the pointer without a process-wide
            // map. The hot path is still `if let tee { tee.yield }` — the lock
            // is one word, not a registry lookup.
            let slot = TuiTeeSlot()

            // Pump PTY output → binary WebSocket frames. Tee at dequeue so
            // CROW-606 replay (`outbox.append(replay)`) is captured too.
            let outputTask = Task {
                while let chunk = await outbox.next() {
                    if let tee = slot.tee { tee.yieldOutput(chunk) }
                    try await outbound.write(.binary(ByteBuffer(bytes: chunk)))
                }
                if outbox.overflowed {
                    CrowDaemon.log("WARNING: /terminal client fell too far behind and was disconnected")
                    try await outbound.close(.goingAway, reason: "too far behind")
                }
            }
            defer {
                pty.terminate()
                outbox.close()
                outputTask.cancel()
            }

            // Whether the window on screen is a shell. Set on every
            // `select-window`, because one socket shows many windows.
            var showsShell = false
            // Only a shell may miss output: its page fetches history again
            // (ADR 0013). A recording gets every byte, when it always did.
            func updateLimit() {
                outbox.limited = showsShell && slot.tee == nil
                outbox.joinsReads = slot.tee == nil
            }
            // Drop what waits and have tmux draw the screen again. Asks tmux what
            // is on screen at that moment: the last `select-window` can be out of
            // date, and an agent's output must never be dropped.
            func skipAhead() {
                guard outbox.canSkip else { return }
                showsShell = cockpit.showsShell(group: group)
                updateLimit()
                if outbox.skipBacklog() { pty.redraw() }
            }

            // Inbound: binary = keystrokes → PTY; text = JSON control frame.
            do {
                for try await message in inbound.messages(maxSize: CrowDaemon.maxWebSocketFrameSize) {
                    switch message {
                    case .binary(let buffer):
                        let bytes = Data(buffer.readableBytesView)
                        if let tee = slot.tee { tee.yieldInput(bytes) }
                        pty.write(bytes)
                        // Ctrl-C: don't make the user sit through output that
                        // was waiting for a slow link.
                        if bytes == Self.interrupt { skipAhead() }
                    case .text(let text):
                        guard let data = text.data(using: .utf8),
                              let control = try? JSONDecoder().decode(TerminalControl.self, from: data) else { continue }
                        switch control.type {
                        case "tui-bind":
                            if let recorder = tuiRecorder,
                               let raw = control.recording_id,
                               let id = UUID(uuidString: raw) {
                                let result = recorder.bind(group: group, recordingID: id)
                                if result.ok {
                                    slot.tee = result.tee
                                    slot.recordingID = id
                                } else {
                                    slot.tee = nil
                                    slot.recordingID = nil
                                }
                            }
                            updateLimit()
                        case "ack":
                            if let bytes = control.bytes { outbox.acked(bytes) }
                            if outbox.isFarBehind { skipAhead() }
                        case "tui-sample":
                            if slot.tee != nil, let recorder = tuiRecorder,
                               let id = slot.recordingID, let sample = control.sample {
                                recorder.ingestSample(sample, recordingID: id)
                            }
                        case "tui-mark":
                            if slot.tee != nil, let recorder = tuiRecorder,
                               let id = slot.recordingID {
                                // Immediate client sample on Mark (ticket: "Immediate on Mark"),
                                // then the history dump. Ingest is queued before mark's sync
                                // wait, so the sample lands first on the serial ingest queue.
                                if let sample = control.sample {
                                    recorder.ingestSample(sample, recordingID: id)
                                }
                                try? recorder.mark(recordingID: id, note: control.note)
                            }
                        case "resize":
                            // Floor at 1×1 so a zero/negative request can't drive a
                            // degenerate tmux resize (CROW-581 review).
                            let rows = max(1, control.rows ?? 24)
                            let cols = max(1, control.cols ?? 80)
                            // CROW-1162: a tab-refocus sends `if_needed` to reclaim
                            // `window-size latest` without a same-size TIOCSWINSZ
                            // (which always SIGWINCHes the agent TUI). Skip the
                            // ioctl when the window is already this size; if
                            // another surface reshaped it, fall through.
                            if control.if_needed == true,
                               let current = cockpit.windowSize(group: group),
                               current.cols == cols, current.rows == rows {
                                break
                            }
                            // Log the request *before* TIOCSWINSZ so the
                            // recording shows the SIGWINCH that followed.
                            if let tee = slot.tee { tee.yieldResize(cols: cols, rows: rows, src: "client") }
                            pty.resize(
                                rows: UInt16(clamping: rows),
                                cols: UInt16(clamping: cols))
                        case "select-window":
                            // Switch this browser's grouped view to the window; other
                            // clients (incl. the desktop app) keep their own view.
                            if let window = control.window {
                                if let tee = slot.tee { tee.yieldSelectWindow(window) }
                                // `repaint`: the client cleared its screen first, so
                                // the window is redrawn even when this view is
                                // already on it (#1678).
                                cockpit.selectWindow(
                                    group: group, index: window, repaint: control.repaint == true)
                                // Re-arm the pane's mouse-tracking mode (CROW-1043).
                                // In-place agent switches clear the xterm buffer without
                                // a full `term.reset()` (see `clearTermBuffer` in app.js),
                                // but tmux emits mouse-mode changes as deltas — so an
                                // agent→agent switch (same mouse state) restores no DECSET
                                // and the forwarded wheel goes dead until a full Reload.
                                // Re-sending the pane's actual mouse mode fixes the wheel
                                // deterministically; it's inert on a plain shell
                                // (`swallowMouseMode` drops it). Yielded through the same
                                // stream as the replay/live output so it serializes on
                                // the single `outputTask`.
                                let pane = cockpit.selectedPane(group: group, index: window)
                                showsShell = pane.isShell
                                updateLimit()
                                if let reArm = pane.mouseModes {
                                    outbox.append(reArm, live: false)
                                }
                                // Replay the pane's tmux scrollback into the xterm buffer
                                // so history survives a crowd restart / browser reload —
                                // the client re-selects its window on every reconnect and
                                // tab switch (CROW-606). Alt-buffer panes skip the replay
                                // (CROW-1035): capture-pane returns only the current
                                // frame, and injecting it races the live attach redraw.
                                // Yield through the same stream the PTY writes to, so this
                                // serializes with live output on the single `outputTask`
                                // (no concurrent `outbound` writes). `replay: false` still
                                // skips it, though the web client no longer sends that:
                                // in-place agent switches replay again since the frame
                                // stopped painting the screen one row low (CROW-1403).
                                if control.replay != false,
                                   let replay = cockpit.replayData(
                                       group: group, index: window, lines: control.lines) {
                                    outbox.append(replay, live: false)
                                }
                            }
                        default:
                            break
                        }
                    }
                }
            } catch {
                // CROW-956, same rule and same measured scope as `/rpc`: a normal
                // disconnect ends the sequence without throwing, so this stays
                // quiet for an ordinary browser close, and cancellation is our own
                // teardown. It catches a *fragmented* message over the ceiling,
                // not a single oversized FRAME — NIO closes that one below this
                // handler, leaving the client's close code as its only signal.
                //
                // The only client message big enough to reach either path here is
                // a paste: `sendToPTY` ships the whole clipboard in one frame,
                // which at the old 16 KiB default made a large paste vanish in
                // silence — the socket died with 1009 and the client reconnected
                // as if nothing had happened.
                if !(error is CancellationError) {
                    CrowDaemon.log(
                        "WARNING: /terminal read ended abnormally (per-message limit "
                        + "\(CrowDaemon.maxWebSocketFrameSize) bytes) — PTY detached: \(error)")
                }
                // Rethrow: this is purely an observation point. `WSCore` turns
                // the error into the close code the client sees, and swallowing
                // it here would silently downgrade a 1009 to a normal close.
                throw error
            }
            if let id = slot.recordingID, let recorder = tuiRecorder {
                recorder.unbind(group: group, recordingID: id, reason: "disconnect")
            }
            slot.tee = nil
            slot.recordingID = nil
        }
    }
}

private final class TuiTeeSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var _tee: TuiBoundedTee?
    private var _recordingID: UUID?

    var tee: TuiBoundedTee? {
        get { lock.lock(); defer { lock.unlock() }; return _tee }
        set { lock.lock(); _tee = newValue; lock.unlock() }
    }
    var recordingID: UUID? {
        get { lock.lock(); defer { lock.unlock() }; return _recordingID }
        set { lock.lock(); _recordingID = newValue; lock.unlock() }
    }
}

private struct TerminalControl: Decodable {
    let type: String
    let rows: Int?
    let cols: Int?
    let window: Int?
    /// When `false`, skip the CROW-606 capture-pane replay. In-place agent tab
    /// switches sent this from CROW-1035 until CROW-1403 fixed the frame's
    /// one-row offset; the field stays for older clients. Omitted or `true`
    /// replays.
    let replay: Bool?
    /// `select-window` only. `true` when the client cleared its screen before
    /// the select (the in-place agent switch), so crowd makes tmux redraw the
    /// window even if this view is already on it (#1678). Other selects (the
    /// one on connect, the CROW-1027 heal, the CROW-934 hydrate) leave it out:
    /// the attach or the replay already paints those, and a redraw on top would
    /// be a second paint. Omitted or `false` selects as before.
    let repaint: Bool?
    /// `select-window` only: how many of the pane's newest history lines to
    /// replay. Omitted (and every older web client omits it) replays them all.
    let lines: Int?
    /// When `true`, skip the PTY ioctl if the tmux window is already this size
    /// so a tab-refocus can reclaim `window-size latest` without a same-size
    /// SIGWINCH (CROW-1162). Omitted/`false` always resizes (ordinary fit).
    let if_needed: Bool?
    /// `ack` only: output bytes the page has received on this socket so far.
    let bytes: Int?
    let recording_id: String?
    let sample: TuiClientSample?
    let note: String?
}
