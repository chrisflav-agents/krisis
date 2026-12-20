// Where coming back from deciding an approval leads: the decision to show, as the API path it
// is read at, or null. Kept apart from app.js so that it can be tested without a page.
//
// - `?decision=<id>`: the return krisis asks for. kleis keeps a return's path and query, not its
//   fragment, and appends its own `#approval=...`; the query names the decision.
// - `#approval=<kleis's id>:<status>`: what kleis appends. kleis's id is the decision's external
//   id under the asker that lists approvals; ids may hold `:`, so the status is after the last.
// - `#decision-<id>`: the return of earlier links.
"use strict";

function returnTarget(search, hash) {
  const id = new URLSearchParams(search).get("decision");
  if (id) return "decisions/" + encodeURIComponent(id);
  if (hash.startsWith("#decision-") && hash.length > "#decision-".length) {
    return "decisions/" + encodeURIComponent(decoded(hash.slice("#decision-".length)));
  }
  if (hash.startsWith("#approval=")) {
    const rest = decoded(hash.slice("#approval=".length));
    const colon = rest.lastIndexOf(":");
    const ext = colon < 0 ? rest : rest.slice(0, colon);
    if (ext) return "approvals/" + encodeURIComponent(ext);
  }
  return null;
}

function decoded(s) {
  try {
    return decodeURIComponent(s);
  } catch (e) {
    return s;
  }
}

if (typeof module === "object") module.exports = { returnTarget };
