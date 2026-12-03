// SMC Desk service worker: makes the app installable and opens the shell instantly.
// Live data (/api/... on the laptop, the Apps Script relay on the phone) always comes from the network.
const CACHE = "smc-desk-v9";
const SHELL = ["./", "index.html", "style.css?v=7", "app.js?v=7", "vendor/lightweight-charts.js",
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
    fetch(e.request)
      .then((r) => { const copy = r.clone(); caches.open(CACHE).then((c) => c.put(e.request, copy)); return r; })
      .catch(() => caches.match(e.request).then((r) => r || caches.match("./")))
  );
});
