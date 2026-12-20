// The service worker: the page, and what is upcoming with its files, kept on the device for when
// there is no network; and the owner's notifications, shown from push messages, answered from
// their buttons where the platform has them. Questions need the network: they are never kept.
"use strict";

const shell = "krisis-shell-v4";
const documents = "krisis-documents";
// The owner's token, where the page signs in with one rather than a session, and this device's
// label: what the worker needs of the page's to act for it.
const auth = "krisis-auth";
const shellFiles = ["/", "/app.js", "/return.js", "/files.js", "/style.css", "/manifest.webmanifest",
  "/icon-192.png", "/badge-96.png"];

self.addEventListener("install", (event) => {
  event.waitUntil(caches.open(shell).then((c) => c.addAll(shellFiles))
    .then(() => self.skipWaiting()));
});

self.addEventListener("activate", (event) => {
  event.waitUntil((async () => {
    for (const k of await caches.keys()) {
      if (![shell, documents, auth].includes(k)) await caches.delete(k);
    }
    await self.clients.claim();
  })());
});

async function kept(name) {
  const r = await (await caches.open(auth)).match(name);
  return r ? r.text() : null;
}

// The owner's request, with the token if the page signs in with one.
async function withToken(request) {
  const token = await kept("/token");
  if (!token || request.headers.has("Authorization")) return request;
  const headers = new Headers(request.headers);
  headers.set("Authorization", "Bearer " + token);
  return new Request(request, { headers });
}

async function ownerHeaders(json) {
  const headers = json ? { "Content-Type": "application/json" } : {};
  const token = await kept("/token");
  if (token) headers.Authorization = "Bearer " + token;
  return headers;
}

self.addEventListener("fetch", (event) => {
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin || event.request.method !== "GET") return;
  const path = url.pathname;
  if (path === "/api/upcoming") event.respondWith(upcoming(event));
  else if (/^\/api\/upcoming\/[^/]+\/files\/[^/]+$/.test(path)) {
    event.respondWith(file(event.request));
  }
  else if (!path.startsWith("/api/") && path !== "/login" && path !== "/callback") {
    event.respondWith(page(event.request));
  }
});

// The page: from the network, and from the device without one. Every other path is the page.
async function page(request) {
  const cache = await caches.open(shell);
  const key = request.mode === "navigate" ? "/" : request;
  try {
    const res = await fetch(request);
    if (res.ok) await cache.put(key, res.clone());
    return res;
  } catch (e) {
    const hit = await cache.match(key);
    if (hit) return hit;
    throw e;
  }
}

// What is upcoming: from the network, kept with its files; from the device without one.
async function upcoming(event) {
  const cache = await caches.open(documents);
  try {
    const res = await fetch(await withToken(event.request));
    if (res.ok) {
      await cache.put("/api/upcoming", res.clone());
      event.waitUntil(keepFiles(await res.clone().json()));
    }
    return res;
  } catch (e) {
    const hit = await cache.match("/api/upcoming");
    if (hit) return hit;
    throw e;
  }
}

// Every file of what is upcoming, kept at the revision of its document; the files of documents
// no longer upcoming are let go.
async function keepFiles(data) {
  const cache = await caches.open(documents);
  const wanted = new Map();
  for (const doc of data.upcoming || []) {
    for (const f of doc.files) wanted.set(f.url, String(doc.revision));
  }
  for (const req of await cache.keys()) {
    const path = new URL(req.url).pathname;
    if (path !== "/api/upcoming" && !wanted.has(path)) await cache.delete(req);
  }
  for (const [url, revision] of wanted) {
    const hit = await cache.match(url);
    if (hit && hit.headers.get("X-Krisis-Revision") === revision) continue;
    try {
      const res = await fetch(await withToken(new Request(url)));
      if (!res.ok) continue;
      const headers = new Headers(res.headers);
      headers.set("X-Krisis-Revision", revision);
      await cache.put(url, new Response(await res.blob(), { status: 200, headers }));
    } catch (e) {
      // Kept next time.
    }
  }
}

// Files the page has just said it opens in a tab, by path, until when that is good for.
const opening = new Map();

self.addEventListener("message", (event) => {
  if (!event.data || typeof event.data.opening !== "string") return;
  opening.set(event.data.opening, Date.now() + 10000);
  if (event.ports[0]) event.ports[0].postMessage(true);
});

// Whether a navigation to a file is krisis's own, and so gets the token. Anything a page fetches
// is: only krisis's pages are this worker's. A frame is: only krisis's pages may frame a file
// (`frame-ancestors 'self'`), and the browser keeps another site's frames apart from this
// worker and its caches anyway. A tab is if the page said, just before, that it opens that
// file -- a link on another site to the same URL is not; it gets the file only with a session.
function own(request) {
  if (request.mode !== "navigate" || request.destination !== "document") return true;
  const path = new URL(request.url).pathname;
  const until = opening.get(path);
  opening.delete(path);
  return until !== undefined && until >= Date.now();
}

// A file: from the device if it is kept there -- a ticket opens at once, network or not -- and
// else from the network. A frame of the ticket (a PDF, a mail) or a tab opening a file is a
// navigation, which cannot be given headers: it is fetched anew, with the token.
async function file(request) {
  if (!own(request)) return fetch(new Request(request.url, { credentials: "same-origin" }));
  const hit = await (await caches.open(documents)).match(new URL(request.url).pathname);
  if (hit) return hit;
  if (request.mode === "navigate") {
    return fetch(await withToken(new Request(request.url, { credentials: "same-origin" })));
  }
  return fetch(await withToken(request));
}

// Notifications.

// A document's notification goes when the document is past.
async function closePast() {
  const now = Date.now() / 1000;
  for (const n of await self.registration.getNotifications()) {
    if (n.data && n.data.hideAt && n.data.hideAt <= now) n.close();
  }
}

self.addEventListener("push", (event) => {
  let m;
  try {
    m = event.data.json();
  } catch (e) {
    m = { title: "krisis", body: "", tag: "krisis", url: "/" };
  }
  event.waitUntil(show(m));
});

async function show(m) {
  await closePast();
  const options = {
    body: m.body || "",
    tag: m.tag || "krisis",
    renotify: m.renotify !== false,
    silent: !!m.silent,
    requireInteraction: !!m.requireInteraction,
    timestamp: (m.timestamp || Date.now() / 1000) * 1000,
    icon: "/icon-192.png",
    badge: "/badge-96.png",
    data: { url: m.url || "/", hideAt: m.hideAt || null, answer: m.answer || null },
  };
  // A question answered with a button, where there are enough of them for its options.
  const max = (self.Notification && self.Notification.maxActions) || 0;
  if (m.answer && m.answer.options.length > 0 && m.answer.options.length <= max) {
    options.actions = m.answer.options.map((o, i) => ({ action: "answer:" + i, title: o }));
  }
  await self.registration.showNotification(m.title || "krisis", options);
}

self.addEventListener("notificationclick", (event) => {
  const n = event.notification;
  const data = n.data || {};
  n.close();
  if (event.action.startsWith("answer:") && data.answer) {
    const option = data.answer.options[Number(event.action.slice("answer:".length))];
    event.waitUntil(answer(n.title, data, option));
  } else {
    event.waitUntil(open(data.url || "/"));
  }
});

// Answer with the owner's session (or token); if that does not work -- signed out, the question
// changed or is gone -- open the question instead.
async function answer(title, data, option) {
  try {
    const res = await fetch("/api/decisions/" + encodeURIComponent(data.answer.id) + "/answer", {
      method: "POST",
      headers: await ownerHeaders(true),
      credentials: "same-origin",
      body: JSON.stringify({ revision: data.answer.revision, answer: option }),
    });
    if (res.ok) {
      const tag = "decision:" + data.answer.id;
      await self.registration.showNotification("Answered: " + option, {
        body: title, tag, silent: true, icon: "/icon-192.png", badge: "/badge-96.png",
        data: { url: "/" },
      });
      await new Promise((resolve) => setTimeout(resolve, 4000));
      for (const n of await self.registration.getNotifications({ tag })) n.close();
      return;
    }
  } catch (e) {
    // Opened instead, below.
  }
  await open(data.url || "/");
}

// Show `url` in the page: the one already open, or a new one.
async function open(url) {
  const windows = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
  for (const w of windows) {
    if (new URL(w.url).origin === self.location.origin) {
      await w.focus();
      w.postMessage({ open: url });
      return;
    }
  }
  await self.clients.openWindow(url);
}

// The browser renewed the subscription: tell the server the new one. The old one is forgotten
// when its push service says it is gone.
self.addEventListener("pushsubscriptionchange", (event) => {
  event.waitUntil((async () => {
    const old = event.oldSubscription;
    const sub = event.newSubscription ||
      (old && await self.registration.pushManager.subscribe(old.options));
    if (!sub) return;
    await fetch("/api/notifications/devices", {
      method: "PUT",
      headers: await ownerHeaders(true),
      credentials: "same-origin",
      body: JSON.stringify({ ...sub.toJSON(), label: (await kept("/label")) || "a device" }),
    });
  })());
});
