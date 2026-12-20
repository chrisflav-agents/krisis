// The way back from an approval, as the page reads its address: `node --test tests/`.
"use strict";
const test = require("node:test");
const assert = require("node:assert");
const { returnTarget } = require("../static/return.js");

test("the decision named in the query", () => {
  assert.strictEqual(returnTarget("?decision=d1", ""), "decisions/d1");
});

test("the query wins over the fragment kleis appends", () => {
  assert.strictEqual(returnTarget("?decision=d1", "#approval=ab12:approved"), "decisions/d1");
});

test("kleis's fragment alone: the approval by kleis's id", () => {
  assert.strictEqual(returnTarget("", "#approval=ab12:approved"), "approvals/ab12");
  assert.strictEqual(returnTarget("", "#approval=ab12:denied"), "approvals/ab12");
});

test("an id holding colons keeps them; the status is after the last", () => {
  assert.strictEqual(returnTarget("", "#approval=ns:ab12:approved"), "approvals/ns%3Aab12");
});

test("an approval without a status", () => {
  assert.strictEqual(returnTarget("", "#approval=ab12"), "approvals/ab12");
});

test("an approval without an id is nothing", () => {
  assert.strictEqual(returnTarget("", "#approval=:approved"), null);
  assert.strictEqual(returnTarget("", "#approval="), null);
});

test("the return of earlier links", () => {
  assert.strictEqual(returnTarget("", "#decision-d1"), "decisions/d1");
});

test("ids are encoded into the path", () => {
  assert.strictEqual(returnTarget("?decision=a%2Fb", ""), "decisions/a%2Fb");
  assert.strictEqual(returnTarget("", "#decision-a%2F..%2Fb"), "decisions/a%2F..%2Fb");
});

test("anything else is the list", () => {
  assert.strictEqual(returnTarget("", ""), null);
  assert.strictEqual(returnTarget("", "#settings"), null);
  assert.strictEqual(returnTarget("", "#decision=d1"), null);
  assert.strictEqual(returnTarget("", "#document=x"), null);
  assert.strictEqual(returnTarget("?other=1", "#decision-"), null);
});
