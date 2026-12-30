'use strict';
// Crow's service worker: shows a push while Crow is closed, and opens what it
// names when tapped (ADR 0053). push.js registers it only on a device that
// turned push on. It has no `fetch` handler on purpose: it caches nothing, so
// it can never serve an old page.

self.addEventListener('install', () => self.skipWaiting());

self.addEventListener('push', (event) => {
  let m = {};
  try { m = event.data.json(); } catch (_) { /* show something: iOS drops a subscription that stays silent */ }
  event.waitUntil(self.registration.showNotification(m.title || 'Crow', {
    body: m.body || '',
    tag: m.tag || 'crow',
    icon: '/icon-192.png',
    data: { url: m.url || '/' },
  }));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const url = new URL((event.notification.data && event.notification.data.url) || '/', self.location.origin);
  event.waitUntil((async () => {
    if (url.origin !== self.location.origin) return;
    const pages = (await self.clients.matchAll({ type: 'window', includeUncontrolled: true }))
      .filter((c) => new URL(c.url).pathname === '/');
    const page = pages.find((c) => c.focused) || pages.find((c) => c.visibilityState === 'visible') || pages[0];
    if (!page) { await self.clients.openWindow(url.href); return; }
    page.postMessage({ type: 'crow-open', hash: url.hash });
    await page.focus();
  })());
});
