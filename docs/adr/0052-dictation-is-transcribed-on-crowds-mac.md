# 0052 — Speech is transcribed on the machine crowd runs on

- **Status:** Accepted
- **Date:** 2026-12-29
- **Deciders:** @dgershman

## Context

New gets a microphone button (crow#2068), and narrated screen recordings (crow#2069) need a transcript of a recorded file. Something has to turn speech into text. The web UI runs in Crow.app's WKWebView, in Safari and Chrome on localhost, and on phones over https.

## Decision

The page records, and crowd transcribes on its own machine with Apple's `SpeechTranscriber` (macOS 26, Apple silicon). `SpeechToText.swift` is the one place that does it.

- The page records with `MediaRecorder` and decodes the recording to 16 kHz mono 16-bit samples itself, so crowd reads one format whatever the browser recorded.
- `POST /dictation` holds the samples in memory for that request. Neither side writes audio to disk. The page keeps a recording that couldn't be transcribed until you try again, discard it, start, or leave the page.
- While you talk, the page also sends the samples over a WebSocket, `/dictation/live`, and shows the words so far. They are a preview: what lands in the text is still the transcript of the whole recording, so a browser, connection or crowd that can't do it live loses only the preview.
- Where crowd can't transcribe (Linux, an older macOS, an Intel Mac, a language macOS lacks), `GET /dictation` says so and the button is hidden.
- Only Crow.app's bundle is signed with the microphone entitlement (`Crow-app.entitlements`). `crowd` never opens the microphone, and macOS asks no permission to transcribe samples.

## Consequences

- No audio goes to a browser vendor, and every browser gets the same words.
- Live words run about a second behind you, and the last few change as more is heard. The text gets its words when you stop, about a second later for a short request.
- A dictation is transcribed twice: live, and whole at the end.
- Dictation needs macOS 26 on crowd's machine. The rest of Crow still runs on macOS 14.
- Release and CI builds need Xcode 26, whose SDK has `SpeechTranscriber`. An older toolchain still builds a crowd, without dictation. Crow.app is linked against that SDK too, so on macOS 26 its window takes that system's look, as local builds already do.
- The first use of a language can download its model from Apple.

## Alternatives considered

- **The browser's `SpeechRecognition`:** live words for little code, but Chrome sends the audio to Google, support differs by browser, and it can't read a recorded file.
- **`SFSpeechRecognizer` in crowd:** works on macOS 14, but needs its own permission, which a daemon started by launchd has no window to ask for.
- **whisper.cpp:** runs on Linux and older macOS too, but means shipping, signing and updating a native binary and a model of 100 MB or more.

## References

- Tickets: https://github.com/corveil/crow/issues/2068, https://github.com/corveil/crow/issues/2069
- Related ADRs: [0009](./0009-crowd-sole-authority-clients-only.md), [0021](./0021-signed-notarized-macos-releases.md), [0024](./0024-tauri-sidecar-app.md)
- Code: `Packages/CrowDaemon/Sources/CrowDaemon/SpeechToText.swift`, `DictationRoutes.swift`, `Resources/web/dictation.js`, `dictation-worklet.js`
