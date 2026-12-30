# 0053 — crowd sends Web Push itself, to devices that turn it on

- **Status:** Accepted
- **Date:** 2026-12-29
- **Deciders:** @dgershman

## Context

Crow's web UI is used from a phone, and its notifications need an open page. With the phone locked, an agent that waits for an answer waits unseen.

A native app could be pushed to, but Apple's push service, TestFlight and the App Store need an approved developer account. Web Push needs no account: browsers have it, and iOS has it since 16.4 for a site added to the Home Screen.

The web client works out most events itself, by comparing the sessions it drew with the ones it draws next. With no page open, nobody does. Only the automation events start in `crowd`.

## Decision

`crowd` sends standard Web Push to each device that turned it on.

- **No relay and no new dependency.** `crowd` signs (VAPID, RFC 8292) and encrypts (RFC 8291) with swift-crypto, and posts straight to the browser's push service. That service sees when a push is sent and to which device, not what it says.
- **On is per device,** from Settings → Notifications on the device, because only a tap there can ask for permission. A device gets what needs the operator, or everything. The mutes and per-event switches of the `notifications` settings apply too.
- **`crowd` derives the session events again** from `AppState`, for pushes only. The first look after a start sets a baseline and sends nothing.
- **A push carries the same tag as the page's banner,** so on one device the two replace each other.
- **Only known push services are addressed** (Apple, Google, Mozilla, Microsoft), over HTTPS. A signed-in client chooses the address, and `crowd` must not become a way to send requests into the network it is on.
- **Devices live in `web-push.json`,** readable only by the user, not in `config.json`: an address with its keys lets its holder push to that device. No reply returns them.
- **The service worker has no `fetch` handler.** It shows a push and opens what was tapped. It caches nothing, so it can't serve an old Crow.

## Consequences

- A phone hears from Crow while locked, with no app and no account.
- It needs HTTPS, so a proxy such as `tailscale serve` in front of `crowd`, and on iOS the Home Screen step.
- The event rules exist twice, in `notifications.js` and in `WebPushSessionState`. A change to one belongs in both.
- The Mac has to be awake and online. A push that keeps failing is dropped, and the device's row says why.
- A browser with another push service can't turn it on until its host is added to the list.

## Alternatives considered

- **A native app with APNs.** Blocked until the developer account is approved, and it needs a relay that holds the APNs key. It can still come later; the event side here serves it too.
- **A hosted relay or a service such as ntfy or Pushover.** Session names and questions would pass through a third party, or need another app and account.
- **Moving every event into `crowd` and making the page only display them.** One set of rules, but it changes how each open client chimes, speaks and dedups today. Not needed for this.

## References

- Related ADRs: [0012](./0012-tests-never-touch-live-data.md), [0016](./0016-cli-control-plane-parity.md)
- Code: `Packages/CrowDaemon/Sources/CrowDaemon/WebPushService.swift`, `WebPushCrypto.swift`, `WebPushStore.swift`, `WebPushRPCHandlers.swift`, `Resources/web/push.js`, `Resources/web/sw.js`; `Packages/CrowCore/Sources/CrowCore/Models/WebPush.swift`
