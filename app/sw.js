/* YBC Networks Web — Service Worker
   كاش لقشرة التطبيق والأيقونات فقط (تشغيل أسرع وأوفلاين للقشرة).
   طلبات Supabase وn8n تمر للشبكة دائماً ولا تُخزّن أبداً. */
const CACHE = "ybc-web-v1";
const SHELL = [
  "./",
  "./index.html",
  "./manifest.webmanifest",
  "./icons/icon-192.png",
  "./icons/icon-512.png",
  "./icons/apple-touch-icon.png"
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(SHELL)).then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const url = new URL(event.request.url);
  // بيانات حية: الشبكة فقط، بلا كاش
  if (url.hostname.endsWith("supabase.co") || url.hostname.endsWith("n8n.cloud")) return;
  if (event.request.method !== "GET") return;
  // قشرة التطبيق: الشبكة أولاً ثم الكاش (حتى تصل التحديثات فور نشرها)
  event.respondWith(
    fetch(event.request)
      .then((res) => {
        if (url.origin === self.location.origin && res.ok) {
          const copy = res.clone();
          caches.open(CACHE).then((cache) => cache.put(event.request, copy));
        }
        return res;
      })
      .catch(() => caches.match(event.request, { ignoreSearch: true }))
  );
});
