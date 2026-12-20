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
| `urgency` | `normal` (the default) or `urgent`: an urgent one is notified at once (§9) |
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
- **Back from an approval.** The page an approval is decided at need not be a dead end. The
  link the page follows (the owner's `decide_link`, the asker's `link` shown in full beside it)
  carries `return=<publicOrigin>/?decision=<id>`, percent-encoded, after the link's own query
  and before its fragment; a link that already names a `return` keeps its own, and without a
  `publicOrigin` the link is followed as the asker gave it. kleis's approval page
  (`/.kleis/approve/<id>`) sends the owner there once it is decided, if kleis is configured for
  krisis's origin. kleis keeps a return's path and query but not its fragment, and appends its
  own, `#approval=<kleis's id>:<status>`: so the decision is named in the query, and the page
  also understands kleis's fragment alone — kleis's id is the decision's `external_id` under the
  asker that lists approvals, looked up by `GET /api/approvals/<external_id>`. The `#decision-<id>`
  of earlier links still works. Opened at any of these, the page fetches that decision, marks it
  in the list and says what became of it. The asker resolves an approval only once kleis has
  told it, so an approval still open is shown as "waiting for confirmation" and looked at every
  2 s for a minute. Following the link is also remembered on the device for a quarter of an
  hour, so that coming back without the return — another tab, the app brought to the front, a
  "Back to" link with no fragment — shows the same. Reading the address is `static/return.js`,
  tested with `node --test tests/*.test.js`.
- Installed as an app, the link opens in the app's own window rather than a browser tab, so the
  return lands back in the app (on iOS the only way to keep it there); the manifest's
  `launch_handler` (`navigate-existing`) lets Chrome bring a return opened elsewhere into the
  app already running.
- It installs as an app on a phone (a web app manifest and a service worker: Chrome on Android,
  Safari from iOS 16.4 by Add to Home Screen) and notifies the owner's devices (§9). Without a
  network it still shows what is upcoming, with the files, as the device last saw it; the list
  of decisions needs the network. A document opens as its ticket, its files shown in place (§7):
  one tab each when it has several, the first open, a scan code as large as the screen allows.
- The owner signs in through an OpenID Connect provider: krisis keeps no password. Where there
  is no provider, the owner is a token the page asks for once and keeps in the browser.
- Later: the page updates when the list changes (server-sent events), and a count for a badge
  elsewhere.

## 5. Trust

What an agent writes is untrusted text: shown as text, never as markup; bounded; one line for
titles and options; no control characters, and none of the invisible or direction-changing ones
that make text show something other than what it says. An agent can only add to the list —
at most 50 open at once — and take back its own; only the owner answers.

A document is bounded the same way: its links are `https`, and its files are of seven types,
served as exactly that type and never as a page of krisis's. What a file is, is read off its
bytes rather than taken from the agent: a PDF, a PNG, a JPEG or an Apple Wallet pass by its first
bytes, whatever type the agent names (it may name none); plain text, HTML or an SVG image only as
the agent names it, and only if it is UTF-8 text without control characters (an SVG with an
`<svg` in it), since bytes do not tell plain text from HTML. An agent has at most 50 documents on
the list, 5 files of 10 MiB each to a document, 20 reusable files of 10 MiB each, and 200 MiB of
files over all its documents and reusable files. A new document must not be past already, and
one moved back onto the list must find a place there, so moving documents into the past and back
does not get round the 50; files go only onto documents on the list.

Every file goes out with `X-Content-Type-Options: nosniff`, without a referrer, framed by
krisis's own page at most (`X-Frame-Options: SAMEORIGIN`, `frame-ancestors 'self'`), which shows
it in place. Any but a PDF is served with `Content-Security-Policy: sandbox; default-src 'none';
style-src 'unsafe-inline'; img-src data:; frame-ancestors 'self'`: it runs nothing, loads nothing
but images inline in it, and is an origin of its own, so even HTML or an SVG made to attack the
page can do no more than look wrong; its own styles stay, so a mail looks as it was written. The
page shows an image or an SVG as an `<img>`, which runs nothing anyway, and HTML in a frame
sandboxed without scripts, forms or popups besides (`allow-same-origin` alone, so that the
service worker can answer for it); plain text it sets as text. A PDF is served
without the sandbox, because browsers show PDFs with a built-in viewer that the sandbox turns
off; it still goes out as exactly `application/pdf` after its first bytes are checked, with
`frame-ancestors 'self'` as its whole CSP.

Signed in with a token, the page opens a file in a tab one of two ways. A PDF or a wallet pass
it fetches with the token and opens from memory (a `blob:` URL). That URL is krisis's own origin
and keeps none of the file's headers, so nothing else is ever opened that way: HTML, an SVG or
text opened from memory could run as krisis itself. Every other file the page opens at its URL,
which the service worker answers with the token and the server's headers, the sandbox among
them. No tab the page opens gets it as its opener. The service worker sends the token with what
krisis's pages fetch and with their frames (only krisis's pages may frame a file, and browsers
keep other sites' frames from its caches), but with a tab only when the page has told it, just
before, that it opens that file: a link on another site to a file's URL gets no token.

An approval is shown with krisis's own words about a security key, so it is the one thing that
must not come from just anyone: an asker lists approvals only if the configuration gives it an
`approvalOrigin`, and only with links under it. Agents ask questions. Approvals are never
decided here, so a compromised krisis can mislead but cannot approve.

The page is a fixed list of files; no request path is ever joined onto a directory.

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
| `PUT /api/asked/<external_id>` | ask, or ask again: `kind`, `title`, `body`, `options`, `link`, `due`, `expires`, `urgency` |
| `GET /api/asked/<external_id>` | its state, and the answer once there is one |
| `POST /api/asked/<external_id>/resolve` | decided (an approval), or answer picked up (a question) |
| `DELETE /api/asked/<external_id>` | withdraw |
| `GET /api/asked` | its own, newest first |
| `PUT /api/asked` | `{"open": [external ids]}`: everything else of its that is open is resolved |
| `PUT /api/documents/<external_id>` | push a document, or push it again to update it (§7) |
| `PUT /api/documents/<external_id>/files/<name>` | add or replace a file: the bytes, with their `Content-Type`, and `?title=…&kind=code` if it has a title or is a scan code; or, as JSON, `{"reusable": "<name>"}` (with a `title` and `kind` of its own, if it should not show the reusable file's), or `{"title", "kind"}` alone to describe the file of that name anew, what is left out back to none and `file` |
| `DELETE /api/documents/<external_id>/files/<name>` | remove a file |
| `GET /api/documents/<external_id>` | one of its documents, `shown` saying whether the owner sees it |
| `DELETE /api/documents/<external_id>` | withdraw, for good; its files are deleted |
| `GET /api/documents` | its own, newest first, past and withdrawn ones included |
| `PUT /api/files/<name>` | keep a reusable file, or replace it everywhere it is shown: the bytes, with their `Content-Type`, and `?title=…&kind=code&expires=<seconds since 1970>` as wanted (§7) |
| `GET /api/files` | its reusable files, by name |
| `GET /api/files/<name>` | one of them, without its bytes |
| `DELETE /api/files/<name>` | delete it; the documents showing it no longer do |

The owner:

| | |
| --- | --- |
| `GET /api/decisions` | what is waiting; an approval also has its `decide_link`, the link leading back here (§4) |
| `GET /api/decisions/<id>` | one decision, whatever its state, with its `decide_link` |
| `GET /api/approvals/<external_id>` | the approval kleis knows by this id: the one under this `external_id` from an asker with an `approvalOrigin`, as above; 404 for a question, or an id under an asker that asks questions only |
| `POST /api/decisions/<id>/answer` | `{"revision": n, "answer": "…"}`; 409 if the question changed |
| `GET /api/upcoming` | the documents not yet past, soonest first |
| `GET /api/upcoming/<id>/files/<name>` | a document's file |
| `GET /api/notifications` | the notification settings, the devices notified, the askers' names, and the VAPID public key a device subscribes with |
| `PUT /api/notifications/settings` | the settings (§9) |
| `PUT /api/notifications/devices` | subscribe a device: the browser's `PushSubscription` as JSON (`endpoint`, `keys.p256dh`, `keys.auth`) and a `label` |
| `DELETE /api/notifications/devices/<id>` | stop notifying a device; its id is the SHA-256 of its endpoint, in hex |
| `POST /api/notifications/test` | a message to every device, and what each push service said |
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
| `files` | up to 5, uploaded on their own, or the agent's reusable files (below): PDF, PNG, JPEG, SVG, plain text, HTML or an Apple Wallet `.pkpass`; each has a `name`, `type`, `size`, `title`, `kind` (`file`, or `code` for a scan code), `reusable` (the reusable file it shows) and `url` |
| `remind` | seconds before `starts` the owner wants to hear of it (§9); none: the owner's lead time for the kind |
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

**Files, shown.** The owner opens a document as its ticket and sees its files there rather than
as downloads: one tab for each file the page can show, in the order the files were added, the
first open; each tab is labelled by the file's `title`, else "PDF", "Text" or "Mail" for those
types, else its name without the extension. An image is shown as large as the page; a PDF in the
browser's own viewer, in a frame, with a button to open it whole (a phone may show only a frame's
first page); plain text as text; HTML in a sandboxed frame. A wallet pass stays a button. Which
file gets which, and the tabs' labels, is `static/files.js`, tested with `node --test`.

**Scan codes.** A QR, Aztec or PDF417 code is an image (PNG, JPEG or SVG) the agent marks
`kind: "code"`: it is shown centred, as large as the screen allows, black on white with a quiet
zone around it in a dark theme too, scaled without smoothing, and the page keeps the screen on
while it is shown (the Screen Wake Lock API, where the browser has it). No page can turn up the
brightness; a line under the code says so. krisis does not draw codes from a payload: the agent
sends the image it has, as the issuer drew it.

**Reusable files.** A file an agent needs on many documents — a railcard's code with every train
ticket — is kept once (`PUT /api/files/<name>`), with a title, a kind and, if it has one, when it
`expires`, at most three years ahead. A document shows it under a name of its own by reference
(`{"reusable": "<name>"}`), with its own title and kind if given, else the reusable file's. It is
the agent's alone: no other agent's document can show it, or read, replace or delete it.
Replacing it replaces it on every document showing it, each at its next revision; deleting it,
or its expiring, takes it off them. It counts once against the agent's bytes, as one of the
document's 5 files where it is shown.

```sh
curl -X PUT "$K/api/files/bahncard?title=BahnCard&kind=code&expires=1830297600" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: image/png' --data-binary @bahncard.png
curl -X PUT "$K/api/documents/db-ice597-2026-12-21/files/ticket.png?title=Ticket&kind=code" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: image/png' --data-binary @aztec.png
curl -X PUT "$K/api/documents/db-ice597-2026-12-21/files/bahncard" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"reusable": "bahncard"}'
```

A title is one line of plain text, up to 40 characters, percent-encoded in the query.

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
  "push": {
    "vapidKeyFile": "/run/secrets/krisis-vapid",
    "subject": "mailto:owner@example.org",
    "proxy": "http://proxy.internal:3128",
    "caFile": "/etc/ssl/proxy-ca.pem",
    "allowedHosts": ["fcm.googleapis.com", "updates.push.services.mozilla.com",
                     "*.push.apple.com", "*.notify.windows.com"]
  },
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

`push` is optional: without it, nothing is notified, and the page says so. See §9 for what it
takes.

## 9. Notifications

The owner hears of what needs them on their phone: a question asked, an approval waiting, a
document's reminder, and the day's documents kept in the notification shade until they are
past. They are Web Push messages to the page installed as an app; there is no native app.

**When.** Something becomes worth telling — a decision is asked, a document's reminder is due,
the morning of a document's day comes — and is recorded once as a notice, with when it goes
out. The owner's settings (on the page, under Notifications) say when:

- per kind (questions, approvals, documents), and per source, or per source and kind, which
  come first: **at once**, **in the digest**, or **never**;
- the digest's times of day (none: every hour): what waits for it comes as one notification;
- quiet hours, in the owner's time zone (a name from the tz database, summer time included):
  what comes at once waits for their end, and a digest time within them is skipped;
- an **urgent** question comes at once, whatever the digest and quiet hours say; "never" still
  silences its source or kind, so an agent cannot get round a mute by calling everything urgent;
- a source gets at most three urgent notifications an hour (`Notify.maxUrgentPerWindow`); beyond
  that its urgent questions are told as any other, digest and quiet hours included, so an agent
  cannot keep the phone ringing through the night either. The owner can refuse a source urgency
  altogether (the "Urgent" box of its row, `refuse_urgent` in the settings); it is allowed by
  default;
- a document's reminder comes its own `remind` seconds before it starts, or the owner's lead
  time for its kind (a ticket an hour, a meeting ten minutes, a booking or a form a day); a hold
  never makes it late for what it is about: one that quiet hours would hold past the document's
  start comes when it is due;
- on the day a document is needed, from the morning (07:00 by default) or its start if earlier,
  its notification stays (`requireInteraction`) until it is past; a tap opens it as its ticket.

Each thing has one notification, tagged with its id, so a reminder replaces the morning's pin
and an update replaces what it updates. A notice about something that closed or moved before
it went out is dropped; a document moved to another time is reminded of anew. More than three
decisions at once come as one, urgent ones apart; more than three urgent ones at once come as
one urgent notification. The page, when it is opened, takes down the
notifications of what is no longer waiting, and the digest; the service worker takes down a
document's when it shows another after the document is past.

**Answering from a notification.** A question with up to three options carries them as buttons
where the platform shows buttons (Chrome on Android shows two); the service worker posts the
answer with the owner's session — or token, which the page shares with it — naming the revision
the notification showed, so a question that changed meanwhile is not answered blind. If that
does not work, the question opens on the page. Without buttons, a tap opens it.

**Devices.** On the page, "Notify this device" asks the browser for permission and a push
subscription under krisis's VAPID key, and sends it to the server with a name for the device;
the page lists the devices notified, and any of them can be removed. A device whose push
service answers 404 or 410 has unsubscribed and is forgotten. Signing out on a device stops
notifying it, and lets go of the documents kept on it. On an iPhone or iPad, the page must be
added to the home screen and opened from there before it can be notified (iOS 16.4 or later).

**Messages.** Each message is encrypted for its device (RFC 8291: ECDH on P-256 with a fresh
key, HKDF, one AES-128-GCM record of the `aes128gcm` coding, RFC 8188), padded to a multiple of
128 bytes, and signed for the push service with a VAPID token (RFC 8292, ES256, valid 12 hours).
All of it is krisis's own Lean, tested against the RFCs' examples (RFC 4231, 5869, 6979, 8188,
8291); ECDSA nonces are deterministic (RFC 6979). The arithmetic is not constant-time: what that
could leak is the VAPID key, by timing signatures that only krisis decides to make. A message
says no more than its notification: a title, the first line of the body, a time and a place;
the push service sees only its size. One that reaches no device for a reason that may pass is
tried again for an hour.

**What the operator configures.**

- A VAPID key: `krisis new-vapid-key` prints a private key — put it, and only it, in the file
  `push.vapidKeyFile` names, readable by krisis alone (it warns at startup if the file's group
  or others may read it) — and its public key. A PEM EC key from
  `openssl ecparam -name prime256v1 -genkey -noout` works too, or one in PKCS #8; a key on any
  other curve is refused. Never commit it. Replacing it
  orphans every subscription: each device subscribes again when the page is next opened there.
- `push.subject`: a `mailto:` or `https:` URL the push services can reach the operator at.
- Outbound HTTPS from the server to the push services, through `curl`, in `Krisis.PushOut`
  alone: `fcm.googleapis.com` (Chrome, Android), `updates.push.services.mozilla.com`
  (Firefox), `*.push.apple.com` (Safari), `*.notify.windows.com` (Edge). Those are the
  `allowedHosts` by default (compared regardless of case), and endpoints at any other host, on
  a port other than 443, or with `{}[]` in them are refused, so a subscription cannot make
  krisis post elsewhere, nor many times (curl runs with `--globoff` besides). Logs name an
  endpoint's host only: the rest of its URL addresses the device. Through a proxy: `push.proxy` (as curl's `--proxy`; without
  it curl still honours `https_proxy`), and `push.caFile` if the proxy intercepts TLS.
- The tz database on the server (`/usr/share/zoneinfo`, or `TZDIR`), for the owner's time zone;
  without it only `UTC` can be chosen.
- `publicOrigin` over `https`: browsers grant push and service workers to secure origins only.

