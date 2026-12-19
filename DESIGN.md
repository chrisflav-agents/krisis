# krisis: what is waiting for a decision

krisis keeps one list for one person, its owner: every question that waits for the owner to
decide it, from whoever asks — a request held somewhere until the owner approves it, a question
from an agent working for them — and, beside it, the documents the owner will need soon (§7). It is the place to look to know what needs
the owner, so it has one duty above all others: **the list is true**. Something on it is still
undecided; something decided, withdrawn or expired is not on it.

It is not an inbox, a tracker or a chat. A notification is done when it is read; a decision is
done when the one who asked says so, or when the owner has answered it. That difference is the
whole reason krisis is a service of its own.

## 1. A decision

| field | |
| --- | --- |
| `id` | krisis's own, random |
| `source`, `external_id` | who asked, and their name for it; unique together, so asking again is idempotent |
| `kind` | `approval` (decided elsewhere, at its link) or `question` (answered here) |
| `title` | one line |
| `body` | what the asker says about it, plain text with links; rendered escaped |
| `options` | for a question: the answers to choose from, or none for free text |
| `link` | for an approval: where it is decided; `https` only, shown in full |
| `asked_at`, `due`, `expires` | when; `due` orders the list, `expires` ends it |
| `status` | `open`, `answered`, `resolved`, `withdrawn`, `expired` |
| `answer` | the owner's, for a question: an option or text |

```
open ──the owner answers (question)──▶ answered ──asker reads it──▶ resolved
  ├──asker reports it decided (approval)────────────────────────────▶ resolved
  ├──asker withdraws──────────────────────────────────────────────────▶ withdrawn
  └──expires passes───────────────────────────────────────────────────▶ expired
```

The list shows `open`, ordered by `due` and then age. `answered` is off the list at once: the
answer is the decision, whether or not the asker has picked it up yet.

## 2. Keeping it true

Every asker reports state, not events: "this is open", "this is decided", with the same
`(source, external_id)` each time. A report repeated, late or out of order cannot put back
something already closed — the transitions above only move forward — and a source that reports
its whole open set lets krisis close anything it no longer lists. That reconciliation is what
keeps the list true when a report is lost.

- **Approvals.** Whatever holds the request is the truth: krisis lists it and links to the
  page where it is decided, and krisis never approves anything. The holder, or a small job
  beside it, reports its pending set every so often and krisis closes the rest.
- **Questions.** An agent asks with a token of its own; krisis knows the asker from the token.
  An agent sees and withdraws only its own, and cannot answer anything.

## 3. Answers getting back

An agent reads its decision's state and answer (`GET /api/asked/<external_id>`) when it next
looks. Telling it sooner is for later; polling first.

## 4. The owner

- One page, phone first: the open list; a question opens to its body, its options and a text
  box; an approval opens to its summary and a button to the page where it is decided. Below it,
  what is upcoming (§7), each with its buttons.
- The page refreshes the list every 15 s while it is open.
- The owner signs in through an OpenID Connect provider: krisis keeps no password. Where there
  is no provider, the owner is a token the page asks for once and keeps in the browser.
- Later: the page updates when the list changes (server-sent events), and a count for a badge
  elsewhere.

## 5. Trust

What an agent writes is untrusted text: shown as text, never as markup; bounded; one line for
titles and options; no control characters, and none of the invisible or direction-changing ones
that make text show something other than what it says. An agent can only add to the list —
at most 50 open at once — and take back its own; only the owner answers.

A document is bounded the same way: its links are `https`, and its files are of four types,
each checked by its first bytes, served as exactly that type and never as a page of krisis's.
An agent has at most 50 documents on the list, 5 files of 10 MiB each to a document, and
200 MiB of files over all its documents. A new document must not be past already, and one moved
back onto the list must find a place there, so moving documents into the past and back does not
get round the 50; files go only onto documents on the list. An image or pass is served with
`Content-Security-Policy: sandbox; default-src 'none'`, so even one that slipped through runs
nothing and loads nothing. A PDF is served without it, because browsers show PDFs with a
built-in viewer that the sandbox turns off; it still goes out as exactly `application/pdf` after
its first bytes are checked, with `nosniff`, never in a frame, and without a referrer.

An approval is shown with krisis's own words about a security key, so it is the one thing that
must not come from just anyone: an asker lists approvals only if the configuration gives it an
`approvalOrigin`, and only with links under it. Agents ask questions. Approvals are never
decided here, so a compromised krisis can mislead but cannot approve.

The page is three fixed files; no request path is ever joined onto a directory.

Signing in is the authorization code flow with PKCE. `/login` makes a fresh `state`, `nonce`
and code verifier and keeps them in the browser, in an `HttpOnly` cookie for ten minutes, so
there is nothing on the server for strangers' sign-ins to crowd out; `/callback` reads them
back, only in that browser and only for that `state`, then exchanges the code at the provider's
token endpoint. The ID token that comes back is read, not verified: it arrives over TLS in
answer to krisis's own request (OpenID Connect Core §3.1.3.7), so what is checked is that it is
meant for this sign-in — issuer, audience, expiry, nonce, the level of the sign-in when one is
required — and that its `sub` is one of the configured owners, now as well as when the session
began. The session is a random token in an `HttpOnly`, `SameSite=Strict` cookie, kept only as a
hash; a change made with it must carry the page's own `Origin`. Over TLS both cookies are
`__Host-` ones, which no sibling site can set.

## 6. The API

An asker's request carries `Authorization: Bearer <token>`, and so may the owner's; the
configuration holds only SHA-256 hashes of the tokens (`krisis new-token`). The owner's page
uses the session cookie instead. A request without either is a 401, which names `/login` when
there is a provider.

An asker — its name is the `source` of what it asks:

| | |
| --- | --- |
| `PUT /api/asked/<external_id>` | ask, or ask again: `kind`, `title`, `body`, `options`, `link`, `due`, `expires` |
| `GET /api/asked/<external_id>` | its state, and the answer once there is one |
| `POST /api/asked/<external_id>/resolve` | decided (an approval), or answer picked up (a question) |
| `DELETE /api/asked/<external_id>` | withdraw |
| `GET /api/asked` | its own, newest first |
| `PUT /api/asked` | `{"open": [external ids]}`: everything else of its that is open is resolved |
| `PUT /api/documents/<external_id>` | push a document, or push it again to update it (§7) |
| `PUT /api/documents/<external_id>/files/<name>` | add or replace a file: the bytes, with their `Content-Type` |
| `DELETE /api/documents/<external_id>/files/<name>` | remove a file |
| `GET /api/documents/<external_id>` | one of its documents, `shown` saying whether the owner sees it |
| `DELETE /api/documents/<external_id>` | withdraw, for good; its files are deleted |
| `GET /api/documents` | its own, newest first, past and withdrawn ones included |

The owner:

| | |
| --- | --- |
| `GET /api/decisions` | what is waiting |
| `GET /api/decisions/<id>` | one decision |
| `POST /api/decisions/<id>/answer` | `{"revision": n, "answer": "…"}`; 409 if the question changed |
| `GET /api/upcoming` | the documents not yet past, soonest first |
| `GET /api/upcoming/<id>/files/<name>` | a document's file |
| `DELETE /api/session` | sign out |

Signing in: `GET /login` sends the browser to the provider; the provider sends it back to
`GET /callback`, which is `<publicOrigin>/callback`, the redirect URI to register.

An asker cannot read the list, what is upcoming, or answer; the owner cannot ask or push. A refused transition is a 409
with the decision as it now stands.

## 7. Documents

An agent that finds something the owner will need — a train or flight ticket, a boarding pass,
a hotel booking, an invitation with a meeting link and passcode, a form to sign and send back —
pushes it, so it is at hand on the way rather than dug out of the mail at the last minute. The
owner's page shows it under **Upcoming**, grouped into today, this week and later, with one tap
to add it to the wallet, open the PDF or join the meeting.

| field | |
| --- | --- |
| `id` | krisis's own, random |
| `source`, `external_id` | which agent pushed it, and its name for it; unique together |
| `kind` | `ticket`, `booking`, `meeting`, `form` or `other` |
| `title` | one line |
| `starts`, `ends` | when it is needed, seconds since 1970; `ends` is optional |
| `place` | where, one line: a station, a venue's address |
| `note` | plain text: seat, booking code, what to bring |
| `origin` | where the agent found it, one line: a mail's Message-ID, a notification's id |
| `links` | up to 10 of `{"kind", "url", "label"?, "passcode"?}`, each `https` |
| `files` | up to 5, uploaded on their own: PDF, PNG, JPEG or an Apple Wallet `.pkpass` |
| `remind` | seconds before `starts` the owner wants to hear of it: kept for notifications, which are for later |
| `status` | `active` or `withdrawn` |
| `revision` | bumped whenever it changes, its files included |

A link's `kind` says what tapping it does: `wallet` adds a pass to a wallet (a Google Wallet save
link, or an Apple Wallet pass somewhere else), `pdf` opens one, `meeting` joins a meeting and may
carry its `passcode`, `web` opens any other page. `label` replaces the button's own words.

A document is on the list from when it is pushed until its `ends`, or six hours after its
`starts` without one — `hide_at` says when. It starts at most a year after it is pushed, and is
off the list at most 90 days after it starts; a new one already past is a 400. Pushing again
replaces what it says (a changed ticket, a moved meeting) and keeps its files; a document that
is past comes back if its new time is not, and if the agent has a place for it on the list
(else a 429). Files are added only while it is on the list. Withdrawing is final, as closing is
for a decision: a push that arrives after it, late or repeated, is a 409, and the agent pushes
under a new external id. A past document's files are deleted 30 days after it is off the list,
and are then gone from its `files` in the agent's listing too; its record stays, so the agent
can still read what became of it.

An agent pushing a ticket with a wallet link and a PDF:

```sh
TOKEN=…   # the agent's token
K=https://decisions.example.org
curl -X PUT "$K/api/documents/db-ice597-2026-12-21" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{
    "kind": "ticket",
    "title": "ICE 597 Bonn → München",
    "starts": 1797836400, "ends": 1797850800,
    "place": "Bonn Hbf, platform 2",
    "note": "Coach 7, seat 45. Booking code Q7XK2P.",
    "origin": "mail:<4711@bahn.de>",
    "links": [{"kind": "wallet", "url": "https://pay.google.com/gp/v/save/eyJhbGciOiJSUzI1NiJ9…"}],
    "remind": [3600]
  }'
curl -X PUT "$K/api/documents/db-ice597-2026-12-21/files/ticket.pdf" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/pdf' \
  --data-binary @ticket.pdf
```

A meeting's link: `{"kind": "meeting", "url": "https://teams.microsoft.com/l/meetup-join/…",
"passcode": "a1B2c3"}`. Each answers with the document as it now stands; a file's `url` is where
the owner opens it. `scripts/documents.sh` runs this against a local krisis.

## 8. Configuration

A JSON file, `--config` (default `config.json`):

```json
{
  "host": "127.0.0.1",
  "port": 8095,
  "dbPath": "krisis.db",
  "staticDir": "static",
  "publicOrigin": "https://decisions.example.org",
  "oidc": {
    "issuer": "https://id.example.org",
    "clientId": "krisis",
    "clientSecretFile": "/run/secrets/krisis-client",
    "owners": ["<the owner's sub at the provider>"],
    "acr": ["phr", "phrh"],
    "sessionHours": 12
  },
  "ownerTokenHash": "<sha-256 hex>",
  "askers": [
    { "name": "approvals", "tokenHash": "<sha-256 hex>",
      "approvalOrigin": "https://approvals.example.org" },
    { "name": "assistant", "tokenHash": "<sha-256 hex>" }
  ]
}
```

The owner needs a way in: `oidc` (with `publicOrigin`), `ownerTokenHash`, or both. Within
`oidc`, `issuer`, `clientId` and `owners` are required; without `clientSecretFile` the client is
a public one, held to PKCE alone. `acr` lists the sign-in levels accepted, each as the provider
writes it in its ID tokens and stronger ones included, since a provider may sign in at more than
was asked: they are asked of the provider as `acr_values` and required of the ID token, since a
request that only asks can be edited on its way through the browser. A sign-in by anyone not among the `owners` is refused with
their `sub`, which is how the first owner finds theirs. Each hash comes from its own
`krisis new-token`, which prints a token and its hash; no two principals may share a token. Every
asker may push documents.