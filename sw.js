/* EaglerRock offline shell service worker.
 *
 * This worker owns only the launcher shell (index.html, manifest, icons). The
 * game packages stay in the loader's existing "cronus-package" Cache Storage
 * entries so the 222 MB of package data is never copied a second time.
 *
 * A shell version is only used after its bytes match the sizes and SHA-256
 * hashes recorded below. A new navigation refreshes the cached launcher only
 * when the response matches the same build. Package range requests are served
 * from the loader's cached full package when one exists; a missing or invalid
 * range is answered honestly with 416 instead of a fabricated success.
 */

const SCOPE = self.registration.scope;
const CACHE_PREFIX = "eaglerock-app-";
const PACKAGE_CACHE = "cronus-package";

const INDEX_URL = new URL("./index.html", SCOPE).href;
const INDEX_BYTES = 1895736;
const INDEX_SHA256 = "81871d3016fe2f25f2564d82ec39241faad2519fbc718e798a5d99688f8fced0";

// The cache name follows the launcher build, so an updated hash also retires
// the previous offline shell on activation instead of mixing two builds.
const CACHE_NAME = `${CACHE_PREFIX}${INDEX_SHA256.slice(0, 12)}`;

const SHELL = [
  { path: "./manifest.webmanifest", type: "application/manifest+json", size: 543,
    sha256: "f57ea3d00055a945d9a77f40db4c2202459474ca41258807205a86618e34064a" },
  { path: "./icons/icon-192.png", type: "image/png", size: 5051,
    sha256: "3d2462ab5de8aff72b7f55aea7485b106f307af89d3d6f0bbd3cb0829b687bb5" },
  { path: "./icons/icon-512.png", type: "image/png", size: 14727,
    sha256: "bbfbe15ad049ec7a43c8255c0b420ae15bb7aed4c4eb3e400118a99513e98e72" },
];

const SHELL_PATHS = new Set(SHELL.map((item) => new URL(item.path, SCOPE).pathname));
const ISOLATION = {
  "Cross-Origin-Opener-Policy": "same-origin",
  "Cross-Origin-Embedder-Policy": "require-corp",
  "Cross-Origin-Resource-Policy": "same-origin",
};

function headers(type, length) {
  const value = new Headers(ISOLATION);
  value.set("Content-Type", type);
  if (length !== undefined) value.set("Content-Length", String(length));
  value.set("Cache-Control", "no-store");
  return value;
}

async function sha256(bytes) {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function verified(entry, response) {
  if (!response.ok) throw new Error(`${entry.path} answered HTTP ${response.status}`);
  const bytes = await response.arrayBuffer();
  if (bytes.byteLength !== entry.size) throw new Error(`${entry.path} is ${bytes.byteLength} bytes, expected ${entry.size}`);
  if (await sha256(bytes) !== entry.sha256) throw new Error(`${entry.path} does not match its SHA-256`);
  return bytes;
}

async function cacheShell() {
  const cache = await caches.open(CACHE_NAME);
  const index = await fetch(INDEX_URL, { cache: "reload", credentials: "same-origin" });
  if (!index.ok) throw new Error(`index.html answered HTTP ${index.status}`);
  const bytes = await index.arrayBuffer();
  if (bytes.byteLength !== INDEX_BYTES) throw new Error(`index.html is ${bytes.byteLength} bytes, expected ${INDEX_BYTES}`);
  if (await sha256(bytes) !== INDEX_SHA256) throw new Error("index.html does not match its SHA-256");
  await cache.put(INDEX_URL, new Response(bytes, { headers: headers("text/html; charset=utf-8", bytes.byteLength) }));
  for (const entry of SHELL) {
    const url = new URL(entry.path, SCOPE).href;
    const response = await fetch(url, { cache: "reload", credentials: "same-origin" });
    const content = await verified(entry, response);
    await cache.put(url, new Response(content, { headers: headers(entry.type, content.byteLength) }));
  }
}

async function refreshIndex(cache, response) {
  const bytes = await response.arrayBuffer();
  if (bytes.byteLength !== INDEX_BYTES || await sha256(bytes) !== INDEX_SHA256) {
    console.warn("[offline] served index.html does not match this service worker build; keeping the stored copy");
    return;
  }
  await cache.put(INDEX_URL, new Response(bytes, { headers: headers("text/html; charset=utf-8", bytes.byteLength) }));
}

async function navigate(event) {
  const cache = await caches.open(CACHE_NAME);
  try {
    const response = await fetch(event.request);
    if (response.ok) {
      try {
        await refreshIndex(cache, response.clone());
      } catch (e) {
        console.warn(`[offline] could not refresh the stored launcher: ${e}`);
      }
    }
    return response;
  } catch (e) {
    const stored = await cache.match(INDEX_URL);
    if (!stored) {
      return new Response("EaglerRock is not stored on this device yet. Connect to the internet, load the game once, " +
        "then reload so the offline copy can be completed.\n", { status: 503,
        headers: headers("text/plain; charset=utf-8") });
    }
    const bytes = await stored.arrayBuffer();
    return new Response(bytes, { headers: headers("text/html; charset=utf-8", bytes.byteLength) });
  }
}

function parseRange(value, size) {
  const match = /^bytes=(\d*)-(\d*)$/.exec(String(value || "").trim());
  if (!match || (!match[1] && !match[2])) return null;
  let start, end;
  if (!match[1]) {
    const suffix = Number(match[2]);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return null;
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(match[1]);
    end = match[2] === "" ? size - 1 : Math.min(Number(match[2]), size - 1);
  }
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || start >= size || start > end) return null;
  return [start, end];
}

async function packageRange(event) {
  let cache;
  try {
    cache = await caches.open(PACKAGE_CACHE);
  } catch {
    return fetch(event.request);
  }
  const stored = await cache.match(event.request, { ignoreSearch: true });
  if (!stored) return fetch(event.request);
  const blob = await stored.blob();
  const size = blob.size;
  const range = parseRange(event.request.headers.get("range"), size);
  if (!range) {
    const value = headers(stored.headers.get("content-type") || "application/octet-stream");
    value.set("Content-Range", `bytes */${size}`);
    return new Response(null, { status: 416, headers: value });
  }
  const [start, end] = range;
  const value = headers(stored.headers.get("content-type") || "application/octet-stream", end - start + 1);
  value.set("Content-Range", `bytes ${start}-${end}/${size}`);
  value.set("Accept-Ranges", "bytes");
  return new Response(blob.slice(start, end + 1), { status: 206, headers: value });
}

async function shellResponse(request) {
  const cache = await caches.open(CACHE_NAME);
  const stored = await cache.match(request, { ignoreSearch: true });
  return stored || fetch(request);
}

self.addEventListener("install", (event) => {
  event.waitUntil(cacheShell().then(() => self.skipWaiting()));
});

self.addEventListener("activate", (event) => {
  event.waitUntil((async () => {
    for (const key of await caches.keys())
      if (key.startsWith(CACHE_PREFIX) && key !== CACHE_NAME) await caches.delete(key);
    await self.clients.claim();
  })());
});

self.addEventListener("fetch", (event) => {
  const request = event.request;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;
  if (request.mode === "navigate") {
    event.respondWith(navigate(event));
    return;
  }
  if (SHELL_PATHS.has(url.pathname)) {
    event.respondWith(shellResponse(request));
    return;
  }
  if (request.headers.has("Range") && /\/cronus(?:-extra)?\.pak$/.test(url.pathname)) {
    event.respondWith(packageRange(event));
  }
});
