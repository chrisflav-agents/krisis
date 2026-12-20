// The open list, and what is upcoming. Everything an asker wrote is set as text (textContent),
// never as HTML, and every link shown is one the server only accepts as https, or one of its own
// for a document's file.
"use strict";

const tokenKey = "krisis-owner-token";
const labelKey = "krisis-device-label";
const $ = (id) => document.getElementById(id);

function token() {
  return localStorage.getItem(tokenKey);
}

// The service worker acts for the page -- it answers from a notification, keeps files for when
// there is no network -- so it is given what the page signs in with, where that is a token. It
// cannot read the page's storage, only the caches the two share.
async function share(name, value) {
  if (!window.caches) return;
  const cache = await caches.open("krisis-auth");
  if (value === null) await cache.delete(name);
  else await cache.put(name, new Response(value));
}

function setToken(value) {
  localStorage.setItem(tokenKey, value);
  share("/token", value).catch(() => {});
}

function forgetToken() {
  localStorage.removeItem(tokenKey);
  share("/token", null).catch(() => {});
}

// No network: the list cannot be had, and what is upcoming is as the device kept it.
let offline = false;

// Signed in through the identity provider, the session is a cookie the browser sends by itself;
// a token, where there is no sign-in, goes in the header.
async function api(method, path, body) {
  const headers = body === undefined ? {} : { "Content-Type": "application/json" };
  if (token()) headers.Authorization = "Bearer " + token();
  let res;
  try {
    res = await fetch("/api/" + path, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
    });
  } catch (e) {
    offline = true;
    throw new Error("no network");
  }
  const data = await res.json().catch(() => ({}));
  // 401: not signed in, or no such token; 403 on the list: a token, but not the owner's. A
  // stored token that no longer works is forgotten, and the request tried once more without it,
  // which a session may answer.
  if (res.status === 401 || (res.status === 403 && (path === "decisions" || path === "upcoming"))) {
    if (token()) {
      forgetToken();
      return api(method, path, body);
    }
    showSignin(data.signIn);
    throw new Error("sign in again");
  }
  if (!res.ok) throw new Error(data.error || res.statusText);
  return data;
}

function showError(e) {
  $("error").textContent = e ? String(e.message || e) : "";
  $("error").hidden = !e;
}

// Where the server names a sign-in, a link to it; else the box for a token.
function showSignin(signIn) {
  if (signIn) {
    $("signin-link").href = signIn;
    $("signin-link").hidden = false;
  } else {
    $("signin").hidden = false;
  }
  $("signout").hidden = true;
  $("settings-link").hidden = true;
  $("settings").hidden = true;
  $("list").replaceChildren();
  $("groups").replaceChildren();
  $("upcoming").hidden = true;
  $("count").textContent = "";
}

function age(seconds) {
  const d = Math.max(0, Date.now() / 1000 - seconds);
  if (d < 3600) return Math.round(d / 60) + " min";
  if (d < 86400) return Math.round(d / 3600) + " h";
  return Math.round(d / 86400) + " d";
}

function when(seconds) {
  return new Date(seconds * 1000).toLocaleString();
}

function render(decision) {
  const li = $("item").content.firstElementChild.cloneNode(true);
  li.querySelector(".kind").textContent = decision.kind;
  li.querySelector(".title").textContent = decision.title;
  const meta = [decision.source, age(decision.asked_at) + " ago"];
  if (decision.due !== null) meta.push("due " + when(decision.due));
  li.querySelector(".meta").textContent = meta.join(" · ");
  li.querySelector(".body").textContent = decision.body;

  if (decision.kind === "approval") {
    const a = li.querySelector(".link");
    if (/^https:\/\//.test(decision.link)) {
      // The link as the asker gave it is what is shown; the one followed also leads back here.
      const href = decision.decide_link || decision.link;
      a.href = /^https:\/\//.test(href) ? href : decision.link;
      a.textContent = decision.link;
      // Installed as an app, the page it is decided at opens in the app's own window, so the way
      // back lands in the app and not in a browser beside it.
      if (standalone()) a.removeAttribute("target");
      const back = "decisions/" + encodeURIComponent(decision.id);
      a.addEventListener("click", () => awaitReturn(back));
    }
    li.querySelector(".approval").hidden = false;
    return li;
  }

  const form = li.querySelector(".answer");
  const options = li.querySelector(".options");
  const text = li.querySelector(".text");
  form.hidden = false;
  if (decision.options.length === 0) {
    options.hidden = true;
    text.hidden = false;
    text.required = true;
  } else {
    for (const option of decision.options) {
      const label = document.createElement("label");
      const input = document.createElement("input");
      input.type = "radio";
      input.name = "option-" + decision.id;
      input.value = option;
      input.required = true;
      label.append(input, " ", option);
      options.append(label);
    }
  }
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const chosen = form.querySelector("input[type=radio]:checked");
    const answer = decision.options.length === 0 ? text.value : chosen && chosen.value;
    try {
      await api("POST", "decisions/" + decision.id + "/answer",
        { revision: decision.revision, answer });
      showError(null);
    } catch (e) {
      showError(e);
    }
    refresh();
  });
  return li;
}

// Documents: what the owner will need soon, grouped by when.

const linkWords = {
  wallet: "Add to Wallet",
  pdf: "Open PDF",
  meeting: "Join meeting",
  web: "Open",
};

function host(url) {
  try {
    return new URL(url).host;
  } catch (e) {
    return url;
  }
}

function linkText(link) {
  if (link.label) return link.label;
  if (link.kind === "wallet" && host(link.url) === "pay.google.com") return "Add to Google Wallet";
  if (link.kind === "web") return host(link.url);
  return linkWords[link.kind] || "Open";
}

function button(text, cls) {
  const a = document.createElement("a");
  a.className = "button " + cls;
  a.rel = "noreferrer noopener";
  a.target = "_blank";
  a.textContent = text;
  return a;
}

// A file is krisis's own. A PDF or a wallet pass, with a token, is fetched with it and opened
// from memory; anything else is opened at its URL, which the service worker answers with the
// token, having been told first that the page opens it (see `openingFor`). The tab is opened at
// the tap, before the fetch, so that no popup blocker stops it, and it is not given the page as
// its opener.
function fileButton(file) {
  const name = file.title || file.name;
  const text = file.type === "application/vnd.apple.pkpass" ? "Add to Apple Wallet"
    : file.type === "application/pdf" ? "Open " + name : "Show " + name;
  const a = button(text, file.type === "application/vnd.apple.pkpass" ? "wallet" : "file");
  a.href = file.url;
  a.addEventListener("click", async (event) => {
    event.preventDefault();
    const tab = window.open("", "_blank");
    if (tab) tab.opener = null;
    try {
      let url = file.url;
      if (openingFor(file, !!token()) === "blob") {
        const res = await fetch(file.url, { headers: { Authorization: "Bearer " + token() } });
        if (!res.ok) throw new Error("the file is gone");
        // Only what the listing promised, as that type: the file may have been replaced since,
        // and a blob takes the origin of this page, without the file's own CSP sandbox.
        const type = blobTypeOf(res.headers.get("Content-Type"));
        if (type === null || type !== blobTypeOf(file.type)) throw new Error("the file has changed; reload");
        url = URL.createObjectURL(new Blob([await res.arrayBuffer()], { type }));
      } else {
        await announceOpening(file.url);
      }
      if (tab) tab.location = url;
      else window.location = url;
    } catch (e) {
      if (tab) tab.close();
      showError(e);
    }
  });
  return a;
}

// Tell the service worker that the page is about to open `url` in a tab: only then does it send
// the token with that navigation, which a link elsewhere could equally start. Waits for its
// answer, a second at most.
function announceOpening(url) {
  const worker = "serviceWorker" in navigator && navigator.serviceWorker.controller;
  if (!worker) return Promise.resolve();
  return new Promise((resolve) => {
    const channel = new MessageChannel();
    channel.port1.onmessage = () => resolve();
    setTimeout(resolve, 1000);
    worker.postMessage({ opening: new URL(url, location.href).pathname }, [channel.port2]);
  });
}

function passcode(code) {
  const p = document.createElement("span");
  p.className = "passcode";
  const value = document.createElement("code");
  value.textContent = code;
  const copy = document.createElement("button");
  copy.type = "button";
  copy.textContent = "Copy";
  copy.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(code);
      copy.textContent = "Copied";
    } catch (e) {
      copy.textContent = "Select it";
    }
  });
  p.append("Passcode ", value, copy);
  return p;
}

function sameDay(a, b) {
  return a.toDateString() === b.toDateString();
}

function clock(date) {
  return date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

function day(date) {
  return date.toLocaleDateString([], { weekday: "short", day: "numeric", month: "short" });
}

// "now, until 18:30", "14:05", "Fri 21 Dec, 09:12 – Sun 23 Dec, 11:00"
function span(doc) {
  const now = new Date();
  const start = new Date(doc.starts * 1000);
  const end = doc.ends === null ? null : new Date(doc.ends * 1000);
  const at = (d) => (sameDay(d, now) ? clock(d) : day(d) + ", " + clock(d));
  if (start <= now) return end ? "now, until " + at(end) : "since " + at(start);
  if (!end) return at(start);
  return at(start) + " – " + (sameDay(start, end) ? clock(end) : at(end));
}

// Today: what has started, or starts before midnight; this week: the next seven days.
function groupOf(doc) {
  const midnight = new Date();
  midnight.setHours(24, 0, 0, 0);
  const start = doc.starts * 1000;
  if (start < midnight.getTime()) return "Today";
  if (start < Date.now() + 7 * 86400 * 1000) return "This week";
  return "Later";
}

function fillActions(actions, doc, files = doc.files) {
  // A pass first: on the way, adding it to the wallet is what is wanted most.
  const links = [...doc.links].sort((a, b) => (b.kind === "wallet") - (a.kind === "wallet"));
  for (const link of links) {
    if (!/^https:\/\//.test(link.url)) continue;
    const a = button(linkText(link), link.kind);
    a.href = link.url;
    actions.append(a);
    if (link.passcode) actions.append(passcode(link.passcode));
  }
  for (const file of files) actions.append(fileButton(file));
}

function renderDocument(doc) {
  const li = $("document").content.firstElementChild.cloneNode(true);
  li.querySelector(".kind").textContent = doc.kind;
  li.querySelector(".title").textContent = doc.title;
  li.querySelector(".title").href = "#document=" + doc.id;
  li.querySelector(".when").textContent = span(doc);
  if (doc.place) {
    li.querySelector(".place").textContent = doc.place;
    li.querySelector(".place").hidden = false;
  }
  fillActions(li.querySelector(".actions"), doc);
  const from = [doc.source, doc.origin].filter(Boolean).join(" · ");
  if (doc.note || from) {
    li.querySelector(".note").textContent = doc.note;
    li.querySelector(".from").textContent = "from " + from;
    const more = li.querySelector(".more");
    more.hidden = false;
    more.dataset.id = "document-" + doc.id;
  }
  return li;
}

function renderUpcoming(docs, open) {
  const groups = new Map();
  for (const doc of docs) {
    const name = groupOf(doc);
    if (!groups.has(name)) {
      const section = $("group").content.firstElementChild.cloneNode(true);
      section.querySelector("h3").textContent = name;
      groups.set(name, section);
    }
    const li = renderDocument(doc);
    const more = li.querySelector(".more");
    more.open = open.has(more.dataset.id);
    groups.get(name).querySelector("ol").append(li);
  }
  $("groups").replaceChildren(...groups.values());
  $("upcoming").hidden = docs.length === 0;
}

let lastUpcoming = [];

async function refresh() {
  offline = false;
  try {
    const [decided, upcoming] = await Promise.allSettled([api("GET", "decisions"),
      api("GET", "upcoming")]);
    // What is upcoming comes from the device when there is no network; the list does not.
    if (upcoming.status === "rejected" && decided.status === "rejected") throw decided.reason;
    const open = new Set(
      [...document.querySelectorAll("details[open]")].map((d) => d.dataset.id));
    if (upcoming.status === "fulfilled") {
      lastUpcoming = upcoming.value.upcoming;
      renderUpcoming(lastUpcoming, open);
    }
    $("offline").hidden = !offline;
    $("signin-link").hidden = true;
    $("signin").hidden = true;
    if (decided.status === "rejected") {
      if (!offline) throw decided.reason;
      $("list").replaceChildren();
      $("empty").hidden = true;
      showError(null);
      route();
      return;
    }
    const { decisions } = decided.value;
    const items = decisions.map((d) => {
      const li = render(d);
      const details = li.querySelector("details");
      details.dataset.id = d.id;
      details.open = open.has(d.id);
      return li;
    });
    $("list").replaceChildren(...items);
    // A session can be ended here; a token is ended by forgetting it.
    const me = await api("GET", "me");
    $("signout").hidden = !me.session;
    $("settings-link").hidden = false;
    $("empty").hidden = decisions.length > 0;
    $("count").textContent = decisions.length ? String(decisions.length) : "";
    document.title = decisions.length ? "(" + decisions.length + ") krisis" : "krisis";
    if (upcoming.status === "fulfilled") closeStale(decisions, lastUpcoming);
    syncDevice().catch(() => {});
    showError(null);
    route();
  } catch (e) {
    $("offline").hidden = !offline;
    showError(e);
  }
}

// Notifications of what is no longer waiting or upcoming are taken down; so is the digest, once
// the page that shows it all has been seen.
async function closeStale(decisions, upcoming) {
  const reg = await registration();
  if (!reg) return;
  const live = new Set([...decisions.map((d) => "decision:" + d.id),
    ...upcoming.map((d) => "document:" + d.id)]);
  for (const n of await reg.getNotifications()) {
    if (n.tag === "digest" || (/^(decision|document):/.test(n.tag) && !live.has(n.tag))) {
      n.close();
    }
  }
}

// Where the page is: the list, a document opened as its ticket, a decision, or the settings.
function route() {
  const hash = location.hash.slice(1);
  const showSettings = hash === "settings";
  $("settings").hidden = !showSettings || $("settings-link").hidden;
  $("lists").hidden = showSettings && !$("settings-link").hidden;
  if (showSettings && !$("settings").hidden) loadSettings();
  if (hash.startsWith("document=")) {
    const doc = lastUpcoming.find((d) => d.id === hash.slice("document=".length));
    if (doc) openTicket(doc);
  } else if ($("ticket").open) {
    $("ticket").close();
  }
  const back = returnTarget(location.search, location.hash);
  if (back) {
    history.replaceState(null, "", location.pathname);
    returned(back);
  } else if (hash.startsWith("decision=")) {
    const details = [...document.querySelectorAll("#list details")]
      .find((d) => d.dataset.id === hash.slice("decision=".length));
    if (details) {
      details.open = true;
      details.scrollIntoView({ block: "start" });
    }
  }
}

// Back from deciding an approval at its link (`?decision=<id>`, kleis's `#approval=<its id>:...`;
// see return.js), read at `path`: `decisions/<id>` or `approvals/<kleis's id>`. The asker reports
// it decided once the page it was decided at has told it, which may take a moment: until then it
// is shown as waiting for confirmation, and looked at again every few seconds for a while.
const returnKey = "krisis-returning";
const pollEvery = 2000;
const pollFor = 60000;
let returning = null;

const statusWords = {
  open: "waiting for confirmation",
  resolved: "decided",
  withdrawn: "withdrawn",
  expired: "expired",
  answered: "answered",
};

// Opening the link is remembered for a while, so that coming back to this page some other way
// -- the tab it was opened from, the app brought to the front -- shows it all the same.
function awaitReturn(path) {
  try {
    localStorage.setItem(returnKey, JSON.stringify({ path, at: Date.now() }));
  } catch (e) {
    // Without storage the return link still does it.
  }
}

function pendingReturn() {
  try {
    const r = JSON.parse(localStorage.getItem(returnKey));
    if (r && typeof r.path === "string" && Date.now() - r.at < 15 * 60000) return r.path;
  } catch (e) {
    // Nothing usable kept.
  }
  localStorage.removeItem(returnKey);
  return null;
}

function showReturned(decision, still, first) {
  const p = $("returned");
  const state = statusWords[decision.status] || decision.status;
  p.textContent = decision.title + ": " + state + (still ? "…" : ".");
  p.hidden = false;
  for (const li of document.querySelectorAll("#list .returned")) li.classList.remove("returned");
  const details = [...document.querySelectorAll("#list details")]
    .find((d) => d.dataset.id === decision.id);
  if (details) details.closest("li").classList.add("returned");
  if (first) (details || p).scrollIntoView({ block: details ? "center" : "nearest" });
}

async function returned(path) {
  if (returning === path) return;
  returning = path;
  localStorage.removeItem(returnKey);
  const until = Date.now() + pollFor;
  try {
    for (let first = true; ; first = false) {
      const decision = await api("GET", path);
      const still = decision.status === "open" && Date.now() < until;
      if (decision.status !== "open") await refresh();
      showReturned(decision, still, first);
      if (!still) break;
      await new Promise((resolve) => setTimeout(resolve, pollEvery));
      if (returning !== path) return;
    }
  } catch (e) {
    // Signed out meanwhile: shown once signed in again.
    if (e.message === "sign in again") awaitReturn(path);
    else showError(e);
  }
  if (returning === path) returning = null;
}

// A document as a ticket: what it is, its files shown in place, one tab each, the first open --
// a scan code large, to be scanned off the screen -- and its buttons. Its files come from the
// device when they are kept there (the service worker answers for them, with the token if the
// page signs in with one).
function openTicket(doc) {
  const t = $("ticket");
  t.querySelector(".kind").textContent = doc.kind;
  t.querySelector(".title").textContent = doc.title;
  t.querySelector(".when").textContent = span(doc);
  t.querySelector(".place").textContent = doc.place;
  t.querySelector(".place").hidden = !doc.place;
  t.querySelector(".note").textContent = doc.note;
  const { tabs, buttons } = tabsFor(doc.files);
  const list = t.querySelector(".tabs");
  list.replaceChildren(...tabs.map((tab, i) => {
    const b = document.createElement("button");
    b.type = "button";
    b.setAttribute("role", "tab");
    b.textContent = tab.label;
    b.addEventListener("click", () => showTab(tabs, i));
    b.addEventListener("keydown", (event) => {
      const step = event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
      if (!step) return;
      const next = (i + step + tabs.length) % tabs.length;
      showTab(tabs, next);
      list.children[next].focus();
    });
    return b;
  }));
  // One file needs no tabs.
  list.hidden = tabs.length < 2;
  t.querySelector(".panel").hidden = tabs.length === 0;
  if (tabs.length) showTab(tabs, 0);
  else {
    t.querySelector(".panel").replaceChildren();
    keepAwake(false);
  }
  const actions = t.querySelector(".actions");
  actions.replaceChildren();
  fillActions(actions, doc, buttons);
  if (!t.open) t.showModal();
}

function showTab(tabs, index) {
  const t = $("ticket");
  [...t.querySelector(".tabs").children].forEach((b, i) => {
    b.setAttribute("aria-selected", String(i === index));
    b.tabIndex = i === index ? 0 : -1;
  });
  const tab = tabs[index];
  t.querySelector(".panel").replaceChildren(...filePanel(tab));
  t.querySelector(".panel").setAttribute("aria-label", tab.label);
  const code = tab.renderer === "code";
  t.querySelector(".hint").hidden = !code;
  keepAwake(code);
}

// What shows a file in place: nothing of it is ever set as markup of the page's. An image runs
// nothing in an <img>; a frame shows a PDF in the browser's own viewer, or HTML sandboxed, both
// served as exactly their type, HTML with a CSP sandbox besides.
function filePanel(tab) {
  const { file, renderer } = tab;
  if (renderer === "code" || renderer === "image") {
    const img = document.createElement("img");
    img.src = file.url;
    img.alt = tab.label;
    img.className = renderer;
    if (renderer === "image") return [img];
    const ground = document.createElement("div");
    ground.className = "code-ground";
    ground.append(img);
    return [ground];
  }
  if (renderer === "pdf" || renderer === "html") {
    const frame = document.createElement("iframe");
    frame.className = renderer;
    frame.title = tab.label;
    frame.referrerPolicy = "no-referrer";
    // HTML: no scripts, no forms, no popups. `allow-same-origin` only lets the service worker
    // answer for the frame (with the token, or offline), which it does not for an opaque one;
    // the file's own CSP sandbox still makes it an origin of its own, and nothing runs in it.
    if (renderer === "html") frame.setAttribute("sandbox", "allow-same-origin");
    frame.src = file.url;
    // A PDF in a frame shows its first page only on some phones: the whole of it in a tab.
    return renderer === "pdf" ? [frame, fileButton(file)] : [frame];
  }
  const pre = document.createElement("pre");
  pre.className = "text";
  pre.textContent = "…";
  const headers = token() ? { Authorization: "Bearer " + token() } : {};
  fetch(file.url, { headers })
    .then((res) => (res.ok ? res.text() : Promise.reject(new Error(res.status))))
    .then((text) => { pre.textContent = text; })
    .catch(() => { pre.textContent = "The file could not be loaded."; });
  return [pre];
}

// The screen kept on while a code is shown, where the browser can (the Screen Wake Lock API);
// the browser lets go of it when the page is hidden, so it is asked for again when it is back.
let wakeLock = null;
let wantAwake = false;

async function keepAwake(on) {
  wantAwake = on;
  if (!on) {
    if (wakeLock) wakeLock.release().catch(() => {});
    wakeLock = null;
    return;
  }
  if (!("wakeLock" in navigator) || (wakeLock && !wakeLock.released)) return;
  try {
    wakeLock = await navigator.wakeLock.request("screen");
    if (!wantAwake) keepAwake(false);
  } catch (e) {
    // Not allowed now (hidden, low battery): the hint still says what to do.
  }
}

document.addEventListener("visibilitychange", () => {
  if (!document.hidden && wantAwake && $("ticket").open) keepAwake(true);
});

$("ticket").querySelector(".close").addEventListener("click", () => $("ticket").close());
$("ticket").addEventListener("close", () => {
  keepAwake(false);
  // A frame of a closed ticket shows nothing and should hold nothing.
  $("ticket").querySelector(".panel").replaceChildren();
  if (location.hash.startsWith("#document=")) history.replaceState(null, "", location.pathname);
});

// Push.

async function registration() {
  if (!("serviceWorker" in navigator)) return null;
  return (await navigator.serviceWorker.getRegistration()) || null;
}

function b64url(buffer) {
  return btoa(String.fromCharCode(...new Uint8Array(buffer)))
    .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function unb64url(s) {
  const raw = atob(s.replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

// A device's id at the server: the SHA-256 of its endpoint.
async function deviceId(endpoint) {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(endpoint));
  return [...new Uint8Array(hash)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function guessLabel() {
  const ua = navigator.userAgent;
  const device = /iPhone/.test(ua) ? "iPhone" : /iPad/.test(ua) ? "iPad"
    : /Android/.test(ua) ? "Android" : /Mac/.test(ua) ? "Mac"
    : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "Device";
  const browser = /Firefox\//.test(ua) ? "Firefox" : /Edg\//.test(ua) ? "Edge"
    : /Chrome\//.test(ua) ? "Chrome" : /Safari\//.test(ua) ? "Safari" : "";
  return browser ? device + ", " + browser : device;
}

function standalone() {
  return navigator.standalone === true || matchMedia("(display-mode: standalone)").matches;
}

// This device's subscription, if the browser has one.
async function subscription() {
  const reg = await registration();
  if (!reg || !reg.pushManager) return null;
  return reg.pushManager.getSubscription();
}

function pushSupported() {
  return "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
}

let notifications = null;

async function subscribe() {
  if (!notifications.push) {
    throw new Error("this server sends no push messages: it has no VAPID key configured");
  }
  if (await Notification.requestPermission() !== "granted") {
    throw new Error("notifications are blocked for this site: allow them in the browser");
  }
  const reg = await navigator.serviceWorker.ready;
  let sub = await reg.pushManager.getSubscription();
  // A subscription under another key (the server's was replaced) is of no use any more.
  if (sub && sub.options.applicationServerKey &&
      b64url(sub.options.applicationServerKey) !== notifications.public_key) {
    await sub.unsubscribe();
    sub = null;
  }
  if (!sub) {
    sub = await reg.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: unb64url(notifications.public_key),
    });
  }
  const label = $("device-label").value.trim() || guessLabel();
  localStorage.setItem(labelKey, label);
  share("/label", label).catch(() => {});
  await api("PUT", "notifications/devices", { ...sub.toJSON(), label });
}

async function unsubscribe() {
  const sub = await subscription();
  if (!sub) return;
  try {
    await api("DELETE", "notifications/devices/" + await deviceId(sub.endpoint));
  } catch (e) {
    // Not known there: let go of it here all the same.
  }
  await sub.unsubscribe();
}

// Once a page load, a device that was notified is subscribed again under the server's key if
// that was replaced. One removed from the list stays removed.
let synced = false;

async function syncDevice() {
  if (synced || !pushSupported() || Notification.permission !== "granted") return;
  synced = true;
  const sub = await subscription();
  if (!sub) return;
  notifications = await api("GET", "notifications");
  const key = sub.options.applicationServerKey;
  if (notifications.push && key && b64url(key) !== notifications.public_key) {
    $("device-label").value = localStorage.getItem(labelKey) || guessLabel();
    await subscribe();
  }
}

// Settings.

const modeWords = [["immediate", "at once"], ["digest", "in the digest"], ["muted", "never"]];
const topics = ["question", "approval", "document"];
const docKinds = ["ticket", "booking", "meeting", "form", "other"];

function modeSelect(value, inherit) {
  const select = document.createElement("select");
  const choices = inherit ? [["", "as above"], ...modeWords] : modeWords;
  for (const [v, text] of choices) {
    const o = document.createElement("option");
    o.value = v;
    o.textContent = text;
    select.append(o);
  }
  select.value = value;
  return select;
}

function modeRow(name, cells) {
  const tr = document.createElement("tr");
  const th = document.createElement("th");
  th.scope = "row";
  th.textContent = name;
  tr.append(th);
  for (const select of cells) {
    const td = document.createElement("td");
    td.append(select);
    tr.append(td);
  }
  return tr;
}

function sourceMode(settings, source, topic) {
  const rule = settings.sources.find((r) => r.source === source && r.kind === topic) ||
    settings.sources.find((r) => r.source === source && !r.kind);
  return rule ? rule.mode : "";
}

function fillSettings(n) {
  const s = n.settings;
  const rows = [modeRow("All", topics.map((t) => {
    const select = modeSelect(s.kinds[t], false);
    select.dataset.topic = t;
    return select;
  }))];
  rows[0].append(document.createElement("td"));
  for (const source of n.sources) {
    const row = modeRow(source, topics.map((t) => {
      const select = modeSelect(sourceMode(s, source, t), true);
      select.dataset.topic = t;
      select.dataset.source = source;
      return select;
    }));
    const urgent = document.createElement("input");
    urgent.type = "checkbox";
    urgent.checked = !s.refuse_urgent.includes(source);
    urgent.dataset.source = source;
    urgent.setAttribute("aria-label", `urgent questions from ${source}`);
    const td = document.createElement("td");
    td.append(urgent);
    row.append(td);
    rows.push(row);
  }
  $("modes").querySelector("tbody").replaceChildren(...rows);
  $("digest-at").value = s.digest_at.join(", ");
  $("quiet-on").checked = s.quiet !== null;
  if (s.quiet) {
    $("quiet-from").value = s.quiet.from;
    $("quiet-until").value = s.quiet.until;
  }
  // Until the owner saves a zone, the device's is offered.
  const deviceZone = Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  $("time-zone").value = s.time_zone === "UTC" ? deviceZone : s.time_zone;
  $("leads").replaceChildren(...docKinds.map((k) => {
    const label = document.createElement("label");
    const input = document.createElement("input");
    input.type = "number";
    input.min = "0";
    input.max = String(30 * 24 * 60);
    input.value = String(s.lead_minutes[k]);
    input.dataset.kind = k;
    label.append(k + " ", input, " min");
    return label;
  }));
  $("pin-today").checked = s.pin_today;
  $("morning").value = s.morning;
}

function readSettings() {
  const kinds = {};
  const sources = [];
  for (const select of $("modes").querySelectorAll("select")) {
    if (!select.dataset.source) kinds[select.dataset.topic] = select.value;
    else if (select.value) {
      sources.push({ source: select.dataset.source, kind: select.dataset.topic,
        mode: select.value });
    }
  }
  // A source no longer listed keeps its refusal.
  const listed = new Set();
  const refuseUrgent = [];
  for (const input of $("modes").querySelectorAll("input[type=checkbox]")) {
    listed.add(input.dataset.source);
    if (!input.checked) refuseUrgent.push(input.dataset.source);
  }
  for (const source of notifications.settings.refuse_urgent) {
    if (!listed.has(source)) refuseUrgent.push(source);
  }
  const leads = {};
  for (const input of $("leads").querySelectorAll("input")) {
    leads[input.dataset.kind] = Math.max(0, Math.round(Number(input.value) || 0));
  }
  return {
    kinds,
    sources,
    digest_at: $("digest-at").value.split(/[,\s]+/).filter(Boolean)
      .map((t) => (/^\d:\d\d$/.test(t) ? "0" + t : t)),
    quiet: $("quiet-on").checked
      ? { from: $("quiet-from").value, until: $("quiet-until").value } : null,
    time_zone: $("time-zone").value.trim() || "UTC",
    lead_minutes: leads,
    pin_today: $("pin-today").checked,
    morning: $("morning").value || "07:00",
    refuse_urgent: refuseUrgent,
  };
}

async function showDevice() {
  const sub = pushSupported() ? await subscription() : null;
  const own = sub ? await deviceId(sub.endpoint) : null;
  const known = own && notifications.devices.some((d) => d.id === own);
  const blocked = pushSupported() && Notification.permission === "denied";
  $("device-status").textContent = !notifications.push
    ? "This server sends no push messages: it has no VAPID key configured."
    : !pushSupported() ? "This browser cannot be notified here."
    : blocked ? "Notifications are blocked for this site; allow them in the browser's settings."
    : known ? "This device is notified." : "This device is not notified.";
  $("install-hint").hidden = pushSupported() || standalone() ||
    !/iPhone|iPad/.test(navigator.userAgent);
  $("push-enable").hidden = !!known;
  $("push-enable").disabled = !notifications.push || !pushSupported() || blocked;
  $("push-disable").hidden = !known;
  $("push-test").hidden = !known;
  $("device-label").value = localStorage.getItem(labelKey) || guessLabel();
  $("devices").replaceChildren(...notifications.devices.map((d) => {
    const li = document.createElement("li");
    const remove = document.createElement("button");
    remove.type = "button";
    remove.textContent = "Remove";
    remove.addEventListener("click", () => act(async () => {
      await api("DELETE", "notifications/devices/" + d.id);
      if (d.id === own) await sub.unsubscribe();
    }));
    li.append(d.label + (d.id === own ? " (this device)" : "") + " ", remove);
    return li;
  }));
}

async function loadSettings() {
  try {
    notifications = await api("GET", "notifications");
    fillSettings(notifications);
    await showDevice();
    showError(null);
  } catch (e) {
    showError(e);
  }
}

// Do something for the settings, then show them as they now are.
async function act(what) {
  $("push-result").textContent = "";
  try {
    await what();
    showError(null);
  } catch (e) {
    showError(e);
  }
  await loadSettings();
}

$("push-enable").addEventListener("click", () => act(subscribe));
$("push-disable").addEventListener("click", () => act(unsubscribe));
$("push-test").addEventListener("click", async () => {
  try {
    const r = await api("POST", "notifications/test");
    $("push-result").textContent = r.devices.map((d) => d.label + ": " + d.result).join("; ");
  } catch (e) {
    showError(e);
  }
});

$("settings-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  $("saved").textContent = "";
  try {
    notifications = await api("PUT", "notifications/settings", readSettings());
    fillSettings(notifications);
    $("saved").textContent = "Saved";
    showError(null);
  } catch (e) {
    showError(e);
  }
});

$("signin").addEventListener("submit", (event) => {
  event.preventDefault();
  setToken($("token").value);
  $("token").value = "";
  $("signin").hidden = true;
  refresh();
});

// Signing out leaves nothing of the owner's on the device: no notifications to it, no documents
// kept for it.
$("signout").addEventListener("click", async () => {
  try {
    if (pushSupported()) await unsubscribe();
  } catch (e) {
    // Signed out either way.
  }
  try {
    await api("DELETE", "session");
  } catch (e) {
    // Signed out either way: the page forgets the session below.
  }
  if (window.caches) {
    await caches.delete("krisis-documents");
    await caches.delete("krisis-auth");
  }
  showSignin("/login");
});

// Kept current while shown, except while a decision is open: rebuilding the list would throw
// away an answer being written. Server-sent events replace this later.
function refreshIfIdle() {
  if (!document.hidden) {
    const path = pendingReturn();
    if (path) {
      returned(path);
      return;
    }
  }
  if (!document.hidden && !document.querySelector("details[open]") && $("settings").hidden &&
      !$("ticket").open) {
    refresh();
  }
}

if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("/sw.js").catch(() => {});
  // A notification tapped while the page is open: show what it is about here.
  navigator.serviceWorker.addEventListener("message", (event) => {
    if (event.data && typeof event.data.open === "string" && event.data.open.startsWith("/")) {
      location.hash = new URL(event.data.open, location.origin).hash;
      refresh();
    }
  });
}
if (token()) share("/token", token()).catch(() => {});
window.addEventListener("hashchange", route);

refresh();
setInterval(refreshIfIdle, 15000);
document.addEventListener("visibilitychange", refreshIfIdle);
