// Crow desktop shell (Tauri v2).
//
// Spawns the `crowd` daemon as a sidecar on launch, waits for it to listen,
// then points the window at its web UI; kills it on exit. If a crowd is already
// listening on PORT (e.g. one started manually), it is reused instead of
// spawning a second — a second crowd on the same devRoot would contend on the
// shared store.json + tmux cockpit.
use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};
use tauri::menu::{AboutMetadataBuilder, MenuBuilder, MenuItemBuilder, SubmenuBuilder};
use tauri::Manager;

/// Port the sidecar crowd binds. Honors CROW_HTTP_PORT (matching
/// scripts/daemon-run.sh) so launching the app beside a custom-port crowd reuses
/// it instead of spawning a second daemon on 8787 against the same devRoot
/// (review #11).
fn port() -> u16 {
    std::env::var("CROW_HTTP_PORT").ok().and_then(|s| s.parse().ok()).unwrap_or(8787)
}

/// Holds the spawned crowd child so we can kill it when the app exits.
struct Crowd(Mutex<Option<Child>>);

/// Path to the crowd binary.
///
/// `CROWD_BIN` always wins. Debug builds keep the SwiftPM output at
/// `<repo>/.build/debug/crowd` (same as `make run`). Release builds look next to
/// this executable for a Tauri sidecar: `crowd-<target-triple>` (what
/// `bundle.externalBin` installs into `Contents/MacOS`), then unsuffixed
/// `crowd` (what `tauri-build` copies next to an unbundled `target/release/Crow`).
fn crowd_bin() -> PathBuf {
    resolve_crowd_bin(
        std::env::var_os("CROWD_BIN").map(PathBuf::from),
        cfg!(debug_assertions),
        std::env::current_exe().ok(),
        env!("TAURI_ENV_TARGET_TRIPLE"),
        Path::new(env!("CARGO_MANIFEST_DIR")),
    )
}

/// Pure resolver so release/debug/sidecar layout can be unit-tested without
/// spawning the window. `debug` is passed in rather than read from
/// `cfg!(debug_assertions)` so the release branch is reachable from debug tests.
fn resolve_crowd_bin(
    override_bin: Option<PathBuf>,
    debug: bool,
    current_exe: Option<PathBuf>,
    target_triple: &str,
    manifest_dir: &Path,
) -> PathBuf {
    if let Some(p) = override_bin {
        if !p.as_os_str().is_empty() {
            return p;
        }
    }
    if debug {
        return manifest_dir.join("../../.build/debug/crowd");
    }
    let dir = current_exe
        .as_deref()
        .and_then(Path::parent)
        .unwrap_or_else(|| Path::new("."));
    let suffixed = dir.join(format!("crowd-{target_triple}"));
    if suffixed.exists() {
        return suffixed;
    }
    dir.join("crowd")
}

/// The development root crowd should run against: the App Support pointer
/// `~/Library/Application Support/crow/devroot` the setup wizard writes, or
/// None when it is missing or blank (first run: crowd then falls back to its
/// process CWD until the wizard runs and re-execs it).
///
/// See `sidecar_dev_root_arg` for when the sidecar passes it.
fn dev_root_pointer(home: &Path) -> Option<String> {
    let pointer = home.join("Library/Application Support/crow/devroot");
    let raw = std::fs::read_to_string(pointer).ok()?;
    let root = raw.trim();
    if root.is_empty() {
        None
    } else {
        Some(root.to_string())
    }
}

/// The `--dev-root` the sidecar passes crowd (crow#1348): the App Support
/// pointer (`dev_root_pointer`), so crowd never falls back to its process CWD
/// (the crow checkout in debug builds), where a primary Manager once created
/// runs without the `/crow-*` skills.
///
/// None when `CROW_DEV_ROOT` is set (non-blank, as crowd reads it). crowd
/// applies `--dev-root` after `CROW_DEV_ROOT` (`DaemonOptions.parse`), so the
/// flag would override the variable. Passing nothing leaves the precedence
/// as it was: `CROW_DEV_ROOT`, then the pointer, which crowd reads itself.
fn sidecar_dev_root_arg(crow_dev_root: Option<&str>, home: Option<&Path>) -> Option<String> {
    if crow_dev_root.is_some_and(|root| !root.trim().is_empty()) {
        return None;
    }
    home.and_then(dev_root_pointer)
}

/// Whether something is accepting TCP connections on 127.0.0.1:PORT.
fn port_open() -> bool {
    match ("127.0.0.1", port()).to_socket_addrs().ok().and_then(|mut a| a.next()) {
        Some(addr) => TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok(),
        None => false,
    }
}

/// Whether the listener on 127.0.0.1:`port` is actually crowd — verified by the
/// `Server: crowd` response header (present on every crowd HTTP response). Guards
/// against pointing the privileged webview (which carries Tauri IPC) at another
/// local process squatting on the port (review #7).
fn is_crowd(port: u16) -> bool {
    use std::io::{Read, Write};
    let addr = match ("127.0.0.1", port).to_socket_addrs().ok().and_then(|mut a| a.next()) {
        Some(a) => a,
        None => return false,
    };
    let mut stream = match TcpStream::connect_timeout(&addr, Duration::from_millis(500)) {
        Ok(s) => s,
        Err(_) => return false,
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(1000)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(1000)));
    let req =
        format!("GET /version.json HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    if stream.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = [0u8; 1024];
    let mut resp = Vec::new();
    while let Ok(n) = stream.read(&mut buf) {
        if n == 0 {
            break;
        }
        resp.extend_from_slice(&buf[..n]);
        if resp.len() >= 4096 {
            break;
        }
    }
    String::from_utf8_lossy(&resp)
        .to_ascii_lowercase()
        .contains("server: crowd")
}

fn wait_for_port(timeout: Duration) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if port_open() {
            return true;
        }
        thread::sleep(Duration::from_millis(150));
    }
    false
}

/// Force-enable this app's accessibility so the embedded WKWebView exposes its
/// web-content accessibility tree to the macOS Accessibility (AX) API (CROW-750).
///
/// The web UI runs in a WKWebView, which builds its AX tree out-of-process and
/// only *lazily* — WebKit (like Chromium/Gecko) waits until the host app's
/// `NSApplication.accessibilityEnhancedUserInterface` is set (the flag VoiceOver
/// flips) before it exposes the DOM to the AX API. Safari sets this proactively;
/// a bare wry WKWebView never does. So AX-based dictation tools (Wispr Flow) and
/// other non-VoiceOver assistive clients see *no* focused text field and fall
/// back to "click where to paste" instead of pasting on mic release. In a plain
/// browser the tree is exposed, which is why dictation only breaks in the app.
///
/// We set the flag directly on our own `NSApplication` (the internal AppKit
/// setter — self-targeting needs no accessibility permission). Note: driving the
/// *same* attribute through the AX API against our own pid returns
/// `kAXErrorNotImplemented` (that path is only meant for a second process like
/// VoiceOver), so the direct property setter is the one that actually takes.
///
/// Must run on the main thread (it touches `NSApplication`). Known trade-off:
/// this attribute also nudges some window-manager/zoom behavior once (it
/// disables a couple of window animations) — benign for a single-window app.
#[cfg(target_os = "macos")]
fn enable_webkit_accessibility() {
    use objc2::msg_send;
    use objc2::MainThreadMarker;
    use objc2_app_kit::NSApplication;

    let Some(mtm) = MainThreadMarker::new() else {
        eprintln!("[crow-desktop] a11y enable skipped: not on the main thread");
        return;
    };
    let app = NSApplication::sharedApplication(mtm);
    // Safety: `app` is the live shared NSApplication; the selector takes a BOOL.
    unsafe {
        let _: () = msg_send![&app, setAccessibilityEnhancedUserInterface: true];
        // Opt-in readback for verifying the flag actually took at runtime
        // (`CROW_AX_DEBUG=1`); silent otherwise.
        if std::env::var_os("CROW_AX_DEBUG").is_some() {
            let on: bool = msg_send![&app, isAccessibilityEnhancedUserInterface];
            eprintln!("[crow-desktop][a11y] accessibilityEnhancedUserInterface = {on}");
        }
    }
}

/// No-op on non-macOS: the AX/WKWebView plumbing this addresses is macOS-only.
#[cfg(not(target_os = "macos"))]
fn enable_webkit_accessibility() {}

/// CROW-1030: the commit page for a stamped build SHA on the upstream repo.
/// `None` for anything that would land on a 404 — `dev` (built outside a git
/// checkout), empty, or non-hex — so the menu item disables instead of opening
/// a broken page. Mirrors `crowCommitURL` in the web UI and
/// `VersionUpdateClient.githubCompareURL` in Swift.
fn crow_commit_url(sha: &str) -> Option<String> {
    let s = sha.trim().to_ascii_lowercase();
    if !(7..=40).contains(&s.len()) || !s.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    Some(format!("https://github.com/corveil/crow/commit/{s}"))
}

/// Native menu: a Crow app menu, standard Edit (so copy/paste shortcuts work in
/// the web UI), a View menu with Reload (handy for a web frontend), and Window.
fn build_menu(app: &tauri::App) -> tauri::Result<tauri::menu::Menu<tauri::Wry>> {
    let about = AboutMetadataBuilder::new()
        .name(Some("Crow"))
        .version(Some(format!("0.1.0 · {}", env!("CROW_GIT_SHA"))))
        .icon(app.default_window_icon().cloned())
        .build();
    // macOS draws the About panel itself (NSAboutPanel) and muda hands it plain
    // strings, so the SHA *inside* that panel cannot be made clickable. The
    // control lives beside it instead: same commit, one menu item away, and
    // disabled when the SHA isn't a real commit (CROW-1030).
    let build_link = MenuItemBuilder::with_id("build-on-github", "Build on GitHub")
        .enabled(crow_commit_url(env!("CROW_GIT_SHA_FULL")).is_some())
        .build(app)?;
    let app_menu = SubmenuBuilder::new(app, "Crow")
        .about(Some(about))
        .item(&build_link)
        .separator()
        .hide()
        .hide_others()
        .show_all()
        .separator()
        .quit()
        .build()?;
    let edit_menu = SubmenuBuilder::new(app, "Edit")
        .undo()
        .redo()
        .separator()
        .cut()
        .copy()
        .paste()
        .select_all()
        .build()?;
    let reload = MenuItemBuilder::with_id("reload", "Reload")
        .accelerator("CmdOrCtrl+R")
        .build(app)?;
    let view_menu = SubmenuBuilder::new(app, "View")
        .item(&reload)
        .separator()
        .fullscreen()
        .build()?;
    let window_menu = SubmenuBuilder::new(app, "Window")
        .minimize()
        .maximize()
        .separator()
        .close_window()
        .build()?;
    MenuBuilder::new(app)
        .items(&[&app_menu, &edit_menu, &view_menu, &window_menu])
        .build()
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_notification::init())
        .manage(Crowd(Mutex::new(None)))
        .on_menu_event(|app, event| {
            if event.id().as_ref() == "reload" {
                if let Some(win) = app.get_webview_window("main") {
                    let _ = win.eval("window.location.reload()");
                }
            } else if event.id().as_ref() == "build-on-github" {
                // Unreachable while the SHA is unlinkable — the item is built
                // disabled — but re-derived rather than captured so the URL has
                // one source of truth (CROW-1030).
                if let Some(url) = crow_commit_url(env!("CROW_GIT_SHA_FULL")) {
                    if let Err(e) = tauri_plugin_opener::open_url(&url, None::<&str>) {
                        eprintln!("[crow-desktop] open {url} failed: {e}");
                    }
                }
            }
        })
        .setup(|app| {
            let menu = build_menu(app)?;
            app.set_menu(menu)?;

            // Enable accessibility before the real UI loads so the WKWebView's
            // WebContent process inherits the enabled state and exposes its AX
            // tree to dictation/assistive tools (CROW-750). Re-asserted after
            // navigate() below as belt-and-suspenders.
            enable_webkit_accessibility();

            // Reuse an already-running crowd; otherwise spawn our own sidecar.
            // Only reuse a listener that identifies as crowd (review #7).
            if port_open() {
                if is_crowd(port()) {
                    eprintln!("[crow-desktop] crowd already listening on {}; reusing it", port());
                } else {
                    eprintln!(
                        "[crow-desktop] 127.0.0.1:{} is held by a non-crowd process; not spawning a \
                         sidecar and refusing to load until it is free.",
                        port()
                    );
                }
            } else {
                let bin = crowd_bin();
                let mut cmd = Command::new(&bin);
                cmd.arg("--host")
                    .arg("127.0.0.1")
                    .arg("--http-port")
                    .arg(port().to_string());
                // Pass through a custom unix socket so a CROW_SOCKET-configured
                // crowd doesn't contend on the default socket (review #11).
                if let Ok(sock) = std::env::var("CROW_SOCKET") {
                    if !sock.is_empty() {
                        cmd.arg("--socket").arg(sock);
                    }
                }
                // Run against the configured development root, never the
                // sidecar's own CWD (crow#1348). `CROW_DEV_ROOT` still wins.
                let env_root = std::env::var("CROW_DEV_ROOT").ok();
                let home = std::env::var_os("HOME").map(PathBuf::from);
                if let Some(root) = sidecar_dev_root_arg(env_root.as_deref(), home.as_deref()) {
                    cmd.arg("--dev-root").arg(root);
                }
                // No --web-dir: the sidecar serves the frozen web assets baked
                // into crowd's resource bundle at `make daemon` time, so UI edits
                // don't show until an explicit rebuild. The `make daemon-run`
                // dev loop serves the same frozen assets (no live-from-source).
                match cmd.spawn() {
                    Ok(child) => {
                        eprintln!(
                            "[crow-desktop] spawned crowd ({}) pid {}",
                            bin.display(),
                            child.id()
                        );
                        *app.state::<Crowd>().0.lock().unwrap() = Some(child);
                    }
                    Err(e) => eprintln!(
                        "[crow-desktop] failed to spawn crowd at {}: {e}",
                        bin.display()
                    ),
                }
            }

            // Wait for crowd off the UI thread, then navigate the window to it —
            // but only after confirming the listener is actually crowd, so the
            // privileged webview can't be pointed at a foreign process on the port
            // (review #7).
            let handle = app.handle().clone();
            thread::spawn(move || {
                if !wait_for_port(Duration::from_secs(30)) {
                    eprintln!("[crow-desktop] crowd did not come up on {} within 30s", port());
                    return;
                }
                if !is_crowd(port()) {
                    eprintln!(
                        "[crow-desktop] refusing to navigate: 127.0.0.1:{} did not identify as crowd",
                        port()
                    );
                    return;
                }
                if let Some(win) = handle.get_webview_window("main") {
                    match format!("http://127.0.0.1:{}", port()).parse() {
                        Ok(url) => {
                            let _ = win.navigate(url);
                            // Re-assert accessibility for the freshly navigated
                            // document's WebContent process (CROW-750). The flag
                            // is app-global, but re-setting it is cheap and keeps
                            // the guarantee independent of process (re)spawn order.
                            // We're on a worker thread here; the NSApplication
                            // setter must run on the main thread.
                            let _ = handle.run_on_main_thread(enable_webkit_accessibility);
                        }
                        Err(e) => eprintln!("[crow-desktop] bad crowd url: {e}"),
                    }
                }
            });
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(|app, event| {
            if let tauri::RunEvent::Exit = event {
                if let Some(state) = app.try_state::<Crowd>() {
                    if let Some(mut child) = state.0.lock().unwrap().take() {
                        // Graceful shutdown: SIGTERM, wait briefly for crowd to
                        // flush its store / release tmux + socket, then SIGKILL as a
                        // fallback, and reap so no zombie is left (review #12).
                        let pid = child.id();
                        eprintln!("[crow-desktop] stopping crowd pid {pid} (SIGTERM)");
                        unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM); }
                        let deadline = Instant::now() + Duration::from_millis(1500);
                        loop {
                            match child.try_wait() {
                                Ok(Some(_)) => break,
                                Ok(None) if Instant::now() < deadline => {
                                    thread::sleep(Duration::from_millis(50));
                                }
                                _ => {
                                    let _ = child.kill();
                                    break;
                                }
                            }
                        }
                        let _ = child.wait();
                    }
                }
            }
        });
}

#[cfg(test)]
mod tests {
    use super::{crow_commit_url, dev_root_pointer, resolve_crowd_bin, sidecar_dev_root_arg};
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    #[test]
    fn crate_name_does_not_collide_with_sidecar_names() {
        // Tauri's build.rs errors with "Cannot define a sidecar with the same
        // name as the Cargo package name" — that is what blocked the v0.2.0
        // Crow.app release job (CROW-1195). cargo test never runs `tauri build`,
        // so assert the invariant here.
        let pkg = env!("CARGO_PKG_NAME");
        let conf = fs::read_to_string(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("tauri.sidecar.conf.json"),
        )
        .expect("tauri.sidecar.conf.json");
        let json: serde_json::Value = serde_json::from_str(&conf).expect("sidecar json");
        let bins = json["bundle"]["externalBin"]
            .as_array()
            .expect("bundle.externalBin");
        for b in bins {
            let path = b.as_str().expect("externalBin entry is a string");
            let name = Path::new(path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(path);
            assert_ne!(
                pkg, name,
                "Tauri forbids a sidecar named {name:?} when the crate is also {pkg:?} (CROW-1195)"
            );
        }
    }

    #[test]
    fn links_a_real_sha() {
        assert_eq!(
            crow_commit_url("2a24aeb3").as_deref(),
            Some("https://github.com/corveil/crow/commit/2a24aeb3")
        );
        // Full 40-char hashes and mixed case both normalize to a lowercase URL.
        let full = "abc1234567890abcdef1234567890abcdef12345";
        assert_eq!(
            crow_commit_url(&full.to_ascii_uppercase()).as_deref(),
            Some(format!("https://github.com/corveil/crow/commit/{full}").as_str())
        );
        assert!(crow_commit_url("  2a24aeb3 \n").is_some(), "trims whitespace");
    }

    #[test]
    fn refuses_anything_that_would_404() {
        for sha in [
            "dev",      // built outside a git checkout
            "",         // never stamped
            "   ",
            "2a24ae",   // 6 chars — below git's minimum unambiguous prefix
            "abc1234567890abcdef1234567890abcdef123456", // 41 chars
            "zzzzzzz",  // non-hex
            "2a24aeb3/../../evil",
        ] {
            assert!(crow_commit_url(sha).is_none(), "expected None for {sha:?}");
        }
    }

    fn scratch_dir() -> PathBuf {
        // Process-wide counter: pid + nanos is not unique when libtest runs
        // these two resolver tests on the same tick (review #1191).
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "crow-desktop-crowd-bin-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed),
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn crowd_bin_override_wins_in_debug_and_release() {
        let override_bin = PathBuf::from("/tmp/custom-crowd");
        let manifest = Path::new("/repo/crow-desktop/src-tauri");
        for debug in [true, false] {
            let got = resolve_crowd_bin(
                Some(override_bin.clone()),
                debug,
                Some(PathBuf::from("/Applications/Crow.app/Contents/MacOS/Crow")),
                "aarch64-apple-darwin",
                manifest,
            );
            assert_eq!(got, override_bin, "debug={debug}");
        }
    }

    #[test]
    fn crowd_bin_debug_uses_swiftpm_debug_output() {
        let manifest = Path::new("/repo/crow-desktop/src-tauri");
        let got = resolve_crowd_bin(None, true, None, "aarch64-apple-darwin", manifest);
        assert_eq!(got, PathBuf::from("/repo/crow-desktop/src-tauri/../../.build/debug/crowd"));
    }

    #[test]
    fn crowd_bin_empty_override_falls_through() {
        let manifest = Path::new("/repo/crow-desktop/src-tauri");
        let got = resolve_crowd_bin(
            Some(PathBuf::from("")),
            true,
            None,
            "aarch64-apple-darwin",
            manifest,
        );
        assert_eq!(got, PathBuf::from("/repo/crow-desktop/src-tauri/../../.build/debug/crowd"));
    }

    #[test]
    fn crowd_bin_release_prefers_tauri_sidecar_triple_suffix() {
        let dir = scratch_dir();
        let exe = dir.join("Crow");
        fs::write(&exe, []).unwrap();
        let sidecar = dir.join("crowd-aarch64-apple-darwin");
        fs::write(&sidecar, []).unwrap();
        let unsuffixed = dir.join("crowd");
        fs::write(&unsuffixed, []).unwrap();

        let got = resolve_crowd_bin(
            None,
            false,
            Some(exe),
            "aarch64-apple-darwin",
            Path::new("/unused"),
        );
        assert_eq!(got, sidecar);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn crowd_bin_release_falls_back_to_unsuffixed_next_to_exe() {
        let dir = scratch_dir();
        let exe = dir.join("Crow");
        fs::write(&exe, []).unwrap();
        let unsuffixed = dir.join("crowd");
        fs::write(&unsuffixed, []).unwrap();

        let got = resolve_crowd_bin(
            None,
            false,
            Some(exe),
            "aarch64-apple-darwin",
            Path::new("/unused"),
        );
        assert_eq!(got, unsuffixed);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn dev_root_pointer_reads_the_trimmed_app_support_pointer() {
        let home = scratch_dir();
        let support = home.join("Library/Application Support/crow");
        fs::create_dir_all(&support).unwrap();
        fs::write(support.join("devroot"), "/Users/jane/Dev\n").unwrap();
        assert_eq!(dev_root_pointer(&home), Some("/Users/jane/Dev".to_string()));
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn dev_root_pointer_is_none_when_missing_or_blank() {
        let home = scratch_dir();
        assert_eq!(dev_root_pointer(&home), None, "no pointer: first run");
        let support = home.join("Library/Application Support/crow");
        fs::create_dir_all(&support).unwrap();
        fs::write(support.join("devroot"), "  \n").unwrap();
        assert_eq!(dev_root_pointer(&home), None, "blank pointer");
        let _ = fs::remove_dir_all(&home);
    }

    /// crowd applies `--dev-root` after `CROW_DEV_ROOT`, so passing the
    /// pointer while the variable is set would override it (crow#1348 review).
    #[test]
    fn sidecar_dev_root_arg_leaves_crow_dev_root_in_charge() {
        let home = scratch_dir();
        let support = home.join("Library/Application Support/crow");
        fs::create_dir_all(&support).unwrap();
        fs::write(support.join("devroot"), "/Users/jane/Dev\n").unwrap();

        assert_eq!(
            sidecar_dev_root_arg(None, Some(&home)),
            Some("/Users/jane/Dev".to_string()),
            "no CROW_DEV_ROOT: the pointer is passed"
        );
        assert_eq!(
            sidecar_dev_root_arg(Some("/Users/jane/Other"), Some(&home)),
            None,
            "CROW_DEV_ROOT set: no --dev-root, so the variable wins inside crowd"
        );
        // A blank CROW_DEV_ROOT is unset to crowd, so the pointer is passed.
        assert_eq!(
            sidecar_dev_root_arg(Some("  "), Some(&home)),
            Some("/Users/jane/Dev".to_string())
        );
        assert_eq!(sidecar_dev_root_arg(None, None), None, "no HOME");
        let _ = fs::remove_dir_all(&home);
    }
}
