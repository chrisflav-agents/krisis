// The open list, and what is upcoming. Everything an asker wrote is set as text (textContent),
// never as HTML, and every link shown is one the server only accepts as https, or one of its own
// for a document's file.
"use strict";

const tokenKey = "krisis-owner-token";
const $ = (id) => document.getElementById(id);

function token() {
  return localStorage.getItem(tokenKey);
}

// Signed in through the identity provider, the session is a cookie the browser sends by itself;
// a token, where there is no sign-in, goes in the header.
async function api(method, path, body) {
  const headers = body === undefined ? {} : { "Content-Type": "application/json" };
  if (token()) headers.Authorization = "Bearer " + token();
  const res = await fetch("/api/" + path, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const data = await res.json().catch(() => ({}));
  // 401: not signed in, or no such token; 403 on the list: a token, but not the owner's. A
  // stored token that no longer works is forgotten, and the request tried once more without it,
  // which a session may answer.
  if (res.status === 401 || (res.status === 403 && (path === "decisions" || path === "upcoming"))) {
    if (token()) {
      localStorage.removeItem(tokenKey);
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
      a.href = decision.link;
      a.textContent = decision.link;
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

// A file is krisis's own: signed in, the session cookie goes with the link; with a token, the
// file is fetched with it and opened from memory. The tab is opened at the tap, before the
// fetch, so that no popup blocker stops it.
function fileButton(file) {
  const text = file.type === "application/vnd.apple.pkpass" ? "Add to Apple Wallet"
    : file.type === "application/pdf" ? "Open " + file.name : "Show " + file.name;
  const a = button(text, file.type === "application/vnd.apple.pkpass" ? "wallet" : "file");
  a.href = file.url;
  a.addEventListener("click", async (event) => {
    if (!token()) return;
    event.preventDefault();
    const tab = window.open("", "_blank");
    try {
      const res = await fetch(file.url, { headers: { Authorization: "Bearer " + token() } });
      if (!res.ok) throw new Error("the file is gone");
      const url = URL.createObjectURL(await res.blob());
      if (tab) tab.location = url;
      else window.location = url;
    } catch (e) {
      if (tab) tab.close();
      showError(e);
    }
  });
  return a;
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

function renderDocument(doc) {
  const li = $("document").content.firstElementChild.cloneNode(true);
  li.querySelector(".kind").textContent = doc.kind;
  li.querySelector(".title").textContent = doc.title;
  li.querySelector(".when").textContent = span(doc);
  if (doc.place) {
    li.querySelector(".place").textContent = doc.place;
    li.querySelector(".place").hidden = false;
  }
  const actions = li.querySelector(".actions");
  // A pass first: on the way, adding it to the wallet is what is wanted most.
  const links = [...doc.links].sort((a, b) => (b.kind === "wallet") - (a.kind === "wallet"));
  for (const link of links) {
    if (!/^https:\/\//.test(link.url)) continue;
    const a = button(linkText(link), link.kind);
    a.href = link.url;
    actions.append(a);
    if (link.passcode) actions.append(passcode(link.passcode));
  }
  for (const file of doc.files) actions.append(fileButton(file));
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

async function refresh() {
  try {
    const [{ decisions }, { upcoming }] =
      await Promise.all([api("GET", "decisions"), api("GET", "upcoming")]);
    const open = new Set(
      [...document.querySelectorAll("details[open]")].map((d) => d.dataset.id));
    const items = decisions.map((d) => {
      const li = render(d);
      const details = li.querySelector("details");
      details.dataset.id = d.id;
      details.open = open.has(d.id);
      return li;
    });
    $("list").replaceChildren(...items);
    renderUpcoming(upcoming, open);
    $("signin-link").hidden = true;
    $("signin").hidden = true;
    // A session can be ended here; a token is ended by forgetting it.
    const me = await api("GET", "me");
    $("signout").hidden = !me.session;
    $("empty").hidden = decisions.length > 0;
    $("count").textContent = decisions.length ? String(decisions.length) : "";
    document.title = decisions.length ? "(" + decisions.length + ") krisis" : "krisis";
  } catch (e) {
    showError(e);
  }
}

$("signin").addEventListener("submit", (event) => {
  event.preventDefault();
  localStorage.setItem(tokenKey, $("token").value);
  $("token").value = "";
  $("signin").hidden = true;
  refresh();
});

$("signout").addEventListener("click", async () => {
  try {
    await api("DELETE", "session");
  } catch (e) {
    // Signed out either way: the page forgets the session below.
  }
  showSignin("/login");
});

// Kept current while shown, except while a decision is open: rebuilding the list would throw
// away an answer being written. Server-sent events replace this later.
function refreshIfIdle() {
  if (!document.hidden && !document.querySelector("details[open]")) refresh();
}

refresh();
setInterval(refreshIfIdle, 15000);
document.addEventListener("visibilitychange", refreshIfIdle);
