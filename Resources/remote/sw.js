// ClaudeHub remote: shows a push as a notification, and opens the session
// when the notification is tapped. It caches nothing: every page and every
// answer comes live from the Mac.
'use strict';

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));

self.addEventListener('push', (event) => {
  let data = {};
  try {
    data = event.data ? event.data.json() : {};
  } catch (error) {
    data = { body: event.data ? event.data.text() : '' };
  }
  event.waitUntil(self.registration.showNotification(data.title || 'ClaudeHub', {
    body: data.body || '',
    // One notification per session: a newer one replaces the older.
    tag: data.tab || 'claudehub',
    data: { tab: data.tab || null },
    icon: '/icon.png',
  }));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const tab = event.notification.data && event.notification.data.tab;
  event.waitUntil((async () => {
    const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    if (windows.length) {
      const client = windows[0];
      if (tab) client.postMessage({ open: tab });
      return client.focus();
    }
    return self.clients.openWindow(tab ? '/#tab=' + encodeURIComponent(tab) : '/');
  })());
});
