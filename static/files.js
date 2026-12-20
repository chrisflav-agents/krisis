// A document's files as the ticket shows them: one tab each for those the page can show in
// place, the first open; the rest stay buttons. Kept apart from app.js so that it can be tested
// without a page.
//
// What shows a file in place, by its type (the server checked the type against the bytes):
// - a scan code (`kind: "code"`, an image): large, centred, on white, the screen kept on;
// - an image: an <img>, which runs nothing, an SVG's scripts included;
// - a PDF: the browser's own viewer, in a frame;
// - plain text: fetched and set as text;
// - HTML: in a frame sandboxed without scripts, served sandboxed besides;
// - anything else (a wallet pass): a button, as before.
"use strict";

const imageTypes = ["image/png", "image/jpeg", "image/svg+xml"];

function rendererFor(file) {
  const type = String(file.type || "").split(";")[0].trim().toLowerCase();
  if (imageTypes.includes(type)) return file.kind === "code" ? "code" : "image";
  if (type === "application/pdf") return "pdf";
  if (type === "text/plain") return "text";
  if (type === "text/html") return "html";
  return "download";
}

const typeWords = {
  "application/pdf": "PDF",
  "text/plain": "Text",
  "text/html": "Mail",
};

// A tab's label: the file's title, else what its type is for a PDF, a text or a mail, else its
// name without the extension. Two alike are told apart by a number.
function tabLabel(file) {
  if (file.title) return file.title;
  const type = String(file.type || "").split(";")[0].trim().toLowerCase();
  if (typeWords[type]) return typeWords[type];
  const name = String(file.name || "");
  const dot = name.lastIndexOf(".");
  const base = dot > 0 ? name.slice(0, dot) : name;
  return base.replace(/[-_]+/g, " ").trim() || "File";
}

// The tabs of a document, in the order its files came, and the files left as buttons.
function tabsFor(files) {
  const tabs = [];
  const buttons = [];
  const seen = new Map();
  for (const file of files || []) {
    const renderer = rendererFor(file);
    if (renderer === "download") {
      buttons.push(file);
      continue;
    }
    let label = tabLabel(file);
    const n = (seen.get(label) || 0) + 1;
    seen.set(label, n);
    if (n > 1) label += " " + n;
    tabs.push({ file, label, renderer });
  }
  return { tabs, buttons };
}

// How a file's button opens it in a tab. With a token, a PDF or a wallet pass is fetched with it
// and opened from memory, as a `blob:` URL; that URL is krisis's own origin and keeps none of the
// file's headers, so nothing else ever is: HTML, SVG or text opened that way could run as krisis
// itself. Every other file, and every file without a token (the session cookie goes along), is
// navigated to: the service worker answers it with the token and the server's headers, the CSP
// sandbox among them.
const blobTypes = ["application/pdf", "application/vnd.apple.pkpass"];

// The bare media type of a `Content-Type`, if it is one a file may be opened from memory as
// (a PDF or a wallet pass); else null.
function blobTypeOf(contentType) {
  const type = String(contentType || "").split(";")[0].trim().toLowerCase();
  return blobTypes.includes(type) ? type : null;
}

function openingFor(file, withToken) {
  const type = String(file.type || "").split(";")[0].trim().toLowerCase();
  return withToken && blobTypes.includes(type) ? "blob" : "navigate";
}

if (typeof module === "object") {
  module.exports = { rendererFor, tabLabel, tabsFor, openingFor, blobTypeOf };
}
