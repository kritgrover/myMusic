'use strict';

// Only the public, locally bundled Flutter shell. User data and audio live in
// separate account-scoped storage and never pass through this cache.
const CACHE = 'myMusic-player-shell-v1';
const shell = new Set([
  'index.html', 'album.svg', 'manifest.json', 'flutter_bootstrap.js', 'main.dart.js',
  'assets/AssetManifest.bin.json', 'assets/FontManifest.json',
  'assets/fonts/MaterialIcons-Regular.otf', 'assets/fonts/fallback/Roboto-Regular.ttf',
  'assets/packages/cupertino_icons/assets/CupertinoIcons.ttf',
  'assets/shaders/ink_sparkle.frag', 'assets/shaders/stretch_effect.frag',
  'canvaskit/canvaskit.js', 'canvaskit/canvaskit.wasm',
  'canvaskit/chromium/canvaskit.js', 'canvaskit/chromium/canvaskit.wasm',
].map(file => new URL(file, self.registration.scope).href));

async function refreshShell() {
  const cache = await caches.open(CACHE);
  // addAll commits as a batch. A failed refresh leaves the last complete
  // build available. Never use a visitor's credentials to populate the cache.
  await cache.addAll([...shell].map(url => new Request(url, {
    credentials: 'omit', redirect: 'error', cache: 'no-cache',
  })));
}

self.addEventListener('install', event => {
  event.waitUntil(refreshShell().then(() => self.skipWaiting()));
});
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
self.addEventListener('message', event => {
  if (event.data === 'refresh-shell') {
    event.waitUntil(refreshShell().catch(() => {}));
  }
});

self.addEventListener('fetch', event => {
  const request = event.request;
  if (request.method !== 'GET' || request.headers.has('Authorization') ||
      request.headers.has('Range')) return;

  const url = request.url === self.registration.scope ? request.url + 'index.html' : request.url;
  // Exact URLs exclude API paths, third parties, queries and media tokens.
  if (!shell.has(url)) return;
  event.respondWith(fetch(request).catch(async error => {
    const cached = await (await caches.open(CACHE)).match(url);
    if (!cached) throw error;
    return cached;
  }));
});
