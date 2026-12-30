'use strict';
// Crow web UI: push notifications to this device with Crow closed (ADR 0053).
// The banners in notifications.js need an open page; these reach sw.js through
// the browser's own push service. The control is in Settings → Notifications.

// The id crowd gave this device. Set only while push is on here.
const PUSH_DEVICE_KEY = 'crow.push.device';

// Why this browser can't have push, or null when it can.
function pushUnavailable() {
  if (inTauri()) return 'The desktop app shows notifications itself while it runs. Turn push on from your phone.';
  if (window.isSecureContext === false) return 'Push needs HTTPS. Open Crow through your HTTPS address.';
  if ('serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window) return null;
  if (/iPhone|iPad|iPod/.test(navigator.userAgent) || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1)) {
    return 'On an iPhone or iPad, tap Share → Add to Home Screen, then open Crow from there and turn this on.';
  }
  return 'This browser has no push notifications.';
}

function pushDeviceName() {
  const ua = navigator.userAgent;
  const find = (pairs) => (pairs.find(([re]) => re.test(ua)) || [null, ''])[1];
  const os = /Macintosh/.test(ua) && navigator.maxTouchPoints > 1 ? 'iPad'
    : find([[/iPhone/, 'iPhone'], [/iPad/, 'iPad'], [/Android/, 'Android'], [/Macintosh/, 'Mac'], [/Windows/, 'Windows'], [/Linux/, 'Linux']]);
  const browser = find([[/Edg/, 'Edge'], [/Firefox|FxiOS/, 'Firefox'], [/Chrome|CriOS/, 'Chrome'], [/Safari/, 'Safari']]);
  return [os, browser].filter(Boolean).join(' ') || 'Browser';
}

function pushKeyBytes(base64url) {
  const raw = atob(base64url.replace(/-/g, '+').replace(/_/g, '/'));
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

async function pushSubscription() {
  const reg = await navigator.serviceWorker.getRegistration('/');
  return reg ? reg.pushManager.getSubscription() : null;
}

// Subscribe this browser and tell crowd. `replaces` keeps the device's id and
// choices when its push service gave it a new address.
async function pushSubscribe(publicKey, replaces) {
  await navigator.serviceWorker.register('/sw.js', { scope: '/', updateViaCache: 'none' });
  const reg = await navigator.serviceWorker.ready;
  const opts = { userVisibleOnly: true, applicationServerKey: pushKeyBytes(publicKey) };
  let sub;
  try { sub = await reg.pushManager.subscribe(opts); } catch (e) {
    // Left from another crowd key: a subscription works with one key only.
    const old = await reg.pushManager.getSubscription();
    if (!old) throw e;
    await old.unsubscribe();
    sub = await reg.pushManager.subscribe(opts);
  }
  const j = sub.toJSON();
  const params = { endpoint: j.endpoint, p256dh: j.keys.p256dh, auth: j.keys.auth, name: pushDeviceName() };
  if (replaces) params.replaces = replaces;
  const { device } = await rpc('push-device-add', params);
  try { localStorage.setItem(PUSH_DEVICE_KEY, device.id); } catch (_) { /* private mode: no upkeep */ }
  return device;
}

// Turn push on. Call it straight from a tap: iOS shows its permission prompt
// only then, so the prompt comes before anything is awaited.
async function pushEnable(publicKey) {
  const permission = await Notification.requestPermission();
  if (permission !== 'granted') {
    throw new Error(permission === 'denied'
      ? 'Notifications are blocked for Crow. Allow them in this device\'s settings, then try again.'
      : 'Notifications were not allowed.');
  }
  return pushSubscribe(publicKey);
}

async function pushDisable(id) {
  await rpc('push-device-remove', { id });
  await pushForget();
}

async function pushForget() {
  try { localStorage.removeItem(PUSH_DEVICE_KEY); } catch (_) { /* nothing stored */ }
  const sub = await pushSubscription();
  if (sub) await sub.unsubscribe();
}

// { public_key, devices, this_device } from crowd.
async function pushState() {
  const sub = pushUnavailable() ? null : await pushSubscription();
  return rpc('push-device-list', sub ? { endpoint: sub.endpoint } : {});
}

// On load, on a device with push on: a push service can replace or drop a
// subscription at any time, and only the browser hears of it. A device that was
// removed from another one stays off.
async function pushUpkeep() {
  let id = null;
  try { id = localStorage.getItem(PUSH_DEVICE_KEY); } catch (_) { return; }
  if (!id || pushUnavailable()) return;
  const state = await pushState();
  if (state.this_device) return;
  if (state.devices.some((d) => d.id === id)) {
    if (Notification.permission === 'granted') await pushSubscribe(state.public_key, id);
  } else {
    await pushForget();
  }
}

if (typeof navigator !== 'undefined' && 'serviceWorker' in navigator) {
  // A tapped notification, handed over by sw.js to the page that is open.
  navigator.serviceWorker.addEventListener('message', (e) => {
    const hash = e.data && e.data.type === 'crow-open' && e.data.hash;
    if (typeof hash === 'string' && hash.startsWith('#/')) location.hash = hash;
  });
  navigator.serviceWorker.startMessages();
}
