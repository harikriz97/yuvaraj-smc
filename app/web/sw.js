// SMC Desk service worker: makes the app installable and opens the shell instantly.
// Live data (/api/... on the laptop, the Apps Script relay on the phone) always comes from the network.
const CACHE = "smc-desk-v40";
const SHELL = ["./", "index.html", "style.css?v=31", "app.js?v=28", "vendor/lightweight-charts.js",
  "icon.svg", "icon-192.png", "icon-512.png", "manifest.json"];

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", (e) => {
  e.waitUntil(caches.keys()
    .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});

self.addEventListener("fetch", (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== "GET" || url.origin !== location.origin || url.pathname.includes("/api/")) return;
  // network first (always the newest app), cached shell when offline
  e.respondWith(
    fetch(e.request, { cache: "no-cache" })   // revalidate with the server, never a stale HTTP-cache copy
      .then((r) => { const copy = r.clone(); caches.open(CACHE).then((c) => c.put(e.request, copy)); return r; })
      .catch(() => caches.match(e.request).then((r) => r || caches.match("./")))
  );
});

// push alerts from the laptop (sweep / steps / entry / result / news)
self.addEventListener("push", (e) => {
  let d = {};
  try { d = e.data.json(); } catch (x) { d = { title: "FIFTO SMC", body: e.data ? e.data.text() : "" }; }
  e.waitUntil(self.registration.showNotification(d.title || "FIFTO SMC", {
    body: d.body || "", icon: "icon-192.png", badge: "icon-192.png", tag: d.tag || undefined, renotify: !!d.tag,
    vibrate: [200, 100, 200], data: { sym: d.sym || "" },
  }));
});

self.addEventListener("notificationclick", (e) => {
  e.notification.close();
  const sym = e.notification.data && e.notification.data.sym;
  const url = new URL(sym ? "./#/s/" + encodeURIComponent(sym) : "./", self.registration.scope).href;
  e.waitUntil(clients.matchAll({ type: "window", includeUncontrolled: true }).then((cs) => {
    for (const c of cs) if (c.url.startsWith(self.registration.scope) && "focus" in c) return c.focus().then((w) => w.navigate(url));
    return clients.openWindow(url);
  }));
});
