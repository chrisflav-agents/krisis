// A document's files as the ticket shows them: `node --test tests/*.test.js`.
"use strict";
const test = require("node:test");
const assert = require("node:assert");
const { rendererFor, tabLabel, tabsFor } = require("../static/files.js");

test("each type has its renderer", () => {
  assert.strictEqual(rendererFor({ type: "image/png" }), "image");
  assert.strictEqual(rendererFor({ type: "image/jpeg" }), "image");
  assert.strictEqual(rendererFor({ type: "image/svg+xml" }), "image");
  assert.strictEqual(rendererFor({ type: "application/pdf" }), "pdf");
  assert.strictEqual(rendererFor({ type: "text/plain; charset=utf-8" }), "text");
  assert.strictEqual(rendererFor({ type: "text/html" }), "html");
});

test("a wallet pass, or a type the page does not know, stays a download", () => {
  assert.strictEqual(rendererFor({ type: "application/vnd.apple.pkpass" }), "download");
  assert.strictEqual(rendererFor({ type: "application/zip" }), "download");
  assert.strictEqual(rendererFor({}), "download");
});

test("an image marked as a code is shown as one", () => {
  assert.strictEqual(rendererFor({ type: "image/png", kind: "code" }), "code");
  assert.strictEqual(rendererFor({ type: "image/svg+xml", kind: "code" }), "code");
});

test("only an image is a code", () => {
  assert.strictEqual(rendererFor({ type: "application/pdf", kind: "code" }), "pdf");
});

test("a tab is labelled by the title, else the type, else the name", () => {
  assert.strictEqual(tabLabel({ name: "bc.png", title: "BahnCard", type: "image/png" }),
    "BahnCard");
  assert.strictEqual(tabLabel({ name: "ticket.pdf", type: "application/pdf" }), "PDF");
  assert.strictEqual(tabLabel({ name: "seat_plan.png", type: "image/png" }), "seat plan");
  assert.strictEqual(tabLabel({ name: "README", type: "image/png" }), "README");
});

test("one tab per file shown in place, in the order they came, the rest buttons", () => {
  const files = [
    { name: "ticket.png", title: "Ticket", type: "image/png", kind: "code" },
    { name: "pass.pkpass", type: "application/vnd.apple.pkpass" },
    { name: "bahncard.png", title: "BahnCard", type: "image/png", kind: "code" },
    { name: "ticket.pdf", type: "application/pdf" },
  ];
  const { tabs, buttons } = tabsFor(files);
  assert.deepStrictEqual(tabs.map((t) => [t.label, t.renderer]),
    [["Ticket", "code"], ["BahnCard", "code"], ["PDF", "pdf"]]);
  assert.deepStrictEqual(buttons.map((f) => f.name), ["pass.pkpass"]);
  assert.strictEqual(tabs[0].file, files[0]);
});

test("two tabs alike are told apart", () => {
  const { tabs } = tabsFor([
    { name: "a.pdf", type: "application/pdf" },
    { name: "b.pdf", type: "application/pdf" },
  ]);
  assert.deepStrictEqual(tabs.map((t) => t.label), ["PDF", "PDF 2"]);
});

test("no files, no tabs", () => {
  assert.deepStrictEqual(tabsFor([]), { tabs: [], buttons: [] });
  assert.deepStrictEqual(tabsFor(undefined), { tabs: [], buttons: [] });
});
