/* E1 ShuffleDrummer PWA shell.
   Only explicit static shell assets and navigation are cached.  Dynamic APIs,
   tickets, Range requests and no-store responses always go to the network. */
const CACHE = "e1-shuffledrummer-v2";
const SHELL = [
  "/manifest.webmanifest",
  "/icon-192.png",
  "/icon-512.png",
  "/offline.html",
  "/e1-pwa.js",
  "/sw.js"
];
const MAX_CACHE_ENTRIES = 32;

function isCacheable(req) {
  if (req.mode === "navigate") return true;
  if (req.method !== "GET") return false;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return false;
  if (url.pathname.startsWith("/api/") || url.pathname.startsWith("/t/") || url.pathname === "/ws") return false;
  if (req.headers.has("range")) return false;
  return SHELL.indexOf(url.pathname) >= 0;
}

function trimCache(cache) {
  return cache.keys().then((keys) => {
    if (keys.length <= MAX_CACHE_ENTRIES) return;
    return Promise.all(keys.slice(0, keys.length - MAX_CACHE_ENTRIES).map((k) => cache.delete(k)));
  });
}

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(SHELL)).then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys().then((keys) =>
      Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k)))
    ).then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;

  if (!isCacheable(req)) {
    event.respondWith(fetch(req));
    return;
  }

  if (req.mode === "navigate") {
    event.respondWith(
      fetch(req)
        .then((res) => {
          if (res && res.ok) {
            const copy = res.clone();
            caches.open(CACHE).then((c) => c.put(req, copy).then(() => trimCache(c))).catch(() => {});
          }
          return res;
        })
        .catch(() => caches.match(req).then((hit) => hit || caches.match("/offline.html")))
    );
    return;
  }

  event.respondWith(
    caches.match(req).then((hit) => {
      if (hit) return hit;
      return fetch(req)
        .then((res) => {
          if (res && res.ok && res.type === "basic" && !(res.headers.get("cache-control") || "").includes("no-store")) {
            const copy = res.clone();
            caches.open(CACHE).then((c) => c.put(req, copy).then(() => trimCache(c))).catch(() => {});
          }
          return res;
        })
        .catch(() => caches.match("/offline.html"));
    })
  );
});
