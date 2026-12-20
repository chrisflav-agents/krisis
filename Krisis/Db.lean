import SQLite
import Krisis.Notify
import Krisis.Util

/-!
# Storage

Decisions in `decision`, documents in `document` with their files in `document_file`; both
unique on `(source, external_id)`. For decisions: Every change of status is a
compare-and-set on the status (and, for an answer, the revision) it was decided from, so two
writers racing — an asker withdrawing while the owner answers — cannot both win: the loser
finds the row moved and gets a conflict.
-/

open Lean

namespace Krisis.Db

abbrev Conn := SQLite

def schemaSql : String := "
  CREATE TABLE IF NOT EXISTS decision (
    id TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    external_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    -- A JSON array of strings.
    options TEXT NOT NULL,
    link TEXT,
    due INTEGER,
    expires INTEGER,
    revision INTEGER NOT NULL,
    status TEXT NOT NULL,
    answer TEXT,
    asked_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    urgency TEXT NOT NULL DEFAULT 'normal',
    UNIQUE (source, external_id)
  );
  CREATE INDEX IF NOT EXISTS decision_waiting ON decision (status, due, asked_at);
  CREATE TABLE IF NOT EXISTS document (
    id TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    external_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    title TEXT NOT NULL,
    note TEXT NOT NULL,
    place TEXT NOT NULL,
    origin TEXT,
    -- A JSON array of links.
    links TEXT NOT NULL,
    starts INTEGER NOT NULL,
    ends INTEGER,
    -- When it is off the list: `ends`, or `starts` and a grace period.
    hide_at INTEGER NOT NULL,
    -- A JSON array of seconds before `starts`.
    remind TEXT NOT NULL,
    revision INTEGER NOT NULL,
    status TEXT NOT NULL,
    pushed_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE (source, external_id)
  );
  CREATE INDEX IF NOT EXISTS document_upcoming ON document (status, hide_at, starts);
  CREATE TABLE IF NOT EXISTS document_file (
    document TEXT NOT NULL,
    name TEXT NOT NULL,
    type TEXT NOT NULL,
    size INTEGER NOT NULL,
    data BLOB NOT NULL,
    -- The tab's label, and `file` or `code`; NULL for a reusable file's, which has its own.
    title TEXT,
    kind TEXT,
    -- The name of the agent's reusable file it shows (then `data` is empty), or NULL.
    ref TEXT,
    PRIMARY KEY (document, name)
  );
  -- Files an agent keeps to show on many of its documents: a railcard's code.
  CREATE TABLE IF NOT EXISTS reusable_file (
    source TEXT NOT NULL,
    name TEXT NOT NULL,
    type TEXT NOT NULL,
    size INTEGER NOT NULL,
    data BLOB NOT NULL,
    title TEXT,
    kind TEXT NOT NULL,
    expires INTEGER,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (source, name)
  );
  -- The owner's sessions, by the SHA-256 of the cookie's token.
  CREATE TABLE IF NOT EXISTS session (
    hash TEXT PRIMARY KEY,
    sub TEXT NOT NULL,
    expires INTEGER NOT NULL
  );
  -- The owner's devices, as their browsers subscribed them to push messages.
  CREATE TABLE IF NOT EXISTS push_subscription (
    endpoint TEXT PRIMARY KEY,
    -- base64url, as the browser gives them.
    p256dh TEXT NOT NULL,
    auth TEXT NOT NULL,
    label TEXT NOT NULL,
    created_at INTEGER NOT NULL
  );
  -- The owner's settings, one JSON document each: `notifications`.
  CREATE TABLE IF NOT EXISTS setting (
    name TEXT PRIMARY KEY,
    value TEXT NOT NULL
  );
  -- What the owner is told of, once each (`Notify.Notice`): when it goes out, and whether it
  -- has. `deliver_at` NULL is never (muted). `urgent`: it was let be urgent.
  CREATE TABLE IF NOT EXISTS notice (
    key TEXT PRIMARY KEY,
    ref TEXT NOT NULL,
    due_at INTEGER NOT NULL,
    deliver_at INTEGER,
    digest INTEGER NOT NULL,
    sent_at INTEGER,
    source TEXT NOT NULL DEFAULT '',
    urgent INTEGER NOT NULL DEFAULT 0
  );
  CREATE INDEX IF NOT EXISTS notice_pending ON notice (sent_at, deliver_at);
"

def schemaVersion : Nat := 4

/-- What a database of an earlier version lacks: `CREATE TABLE IF NOT EXISTS` adds tables, not
    columns. -/
def migrate (db : Conn) : IO Unit := do
  let cols ← (← db query!"SELECT name FROM pragma_table_info('decision')" as String).toArray
  if !cols.contains "urgency" then
    db.exec "ALTER TABLE decision ADD COLUMN urgency TEXT NOT NULL DEFAULT 'normal'"
  let cols ← (← db query!"SELECT name FROM pragma_table_info('notice')" as String).toArray
  if !cols.contains "urgent" then
    db.exec "ALTER TABLE notice ADD COLUMN source TEXT NOT NULL DEFAULT ''"
    db.exec "ALTER TABLE notice ADD COLUMN urgent INTEGER NOT NULL DEFAULT 0"
  let cols ← (← db query!"SELECT name FROM pragma_table_info('document_file')" as String).toArray
  if !cols.contains "ref" then
    db.exec "ALTER TABLE document_file ADD COLUMN title TEXT"
    db.exec "ALTER TABLE document_file ADD COLUMN kind TEXT"
    db.exec "ALTER TABLE document_file ADD COLUMN ref TEXT"

def connect (path : System.FilePath) : IO Conn := do
  let db ← SQLite.openWith path .readWriteCreate (busyTimeoutMs := 10000)
  db.exec "PRAGMA journal_mode = WAL"
  db.exec "PRAGMA secure_delete = ON"
  db.exec schemaSql
  migrate db
  db.exec s!"PRAGMA user_version = {schemaVersion}"
  pure db

def withTransaction (db : Conn) (act : IO α) : IO α := do
  db.exec "BEGIN IMMEDIATE"
  try
    let r ← act
    db.exec "COMMIT"
    pure r
  catch e =>
    try db.exec "ROLLBACK" catch _ => pure ()
    throw e

private def i64 (n : Int) : Int64 := Int64.ofInt n

private structure Row where
  id : String
  source : String
  externalId : String
  kind : String
  title : String
  body : String
  options : String
  link : Option String
  due : Option Int64
  expires : Option Int64
  revision : Int64
  status : String
  answer : Option String
  askedAt : Int64
  updatedAt : Int64
  urgency : String
deriving SQLite.Row, Inhabited

private def Row.toDecision (r : Row) : IO Decision := do
  let some kind := Kind.ofName? r.kind | throw (IO.userError s!"{r.id}: unknown kind {r.kind}")
  let some status := Status.ofName? r.status
    | throw (IO.userError s!"{r.id}: unknown status {r.status}")
  let options ← IO.ofExcept (Json.parse r.options >>= fromJson? (α := Array String))
  return {
    id := r.id, source := r.source, externalId := r.externalId
    asked := { kind, title := r.title, body := r.body, options, link := r.link
               due := r.due.map (·.toInt), expires := r.expires.map (·.toInt)
               urgency := (Urgency.ofName? r.urgency).getD .normal }
    revision := r.revision.toInt.toNat, status, answer := r.answer
    askedAt := r.askedAt.toInt, updatedAt := r.updatedAt.toInt }

def get? (db : Conn) (id : String) : IO (Option Decision) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at, urgency FROM decision WHERE id = {id}"
    as Row).toArray
  rows[0]?.mapM Row.toDecision

def find? (db : Conn) (source externalId : String) : IO (Option Decision) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at, urgency FROM decision
    WHERE source = {source} AND external_id = {externalId}" as Row).toArray
  rows[0]?.mapM Row.toDecision

/-- What a change came to. -/
inductive Outcome where
  | ok (d : Decision)
  | notFound
  /-- It did not apply: the status (or the revision) is not what it had to be. -/
  | conflict (d : Decision) (why : String)

/-- Close every open decision whose `expires` has passed. Run before anything reads the list,
    so an expired decision is never shown as waiting. -/
def expireDue (db : Conn) (now : Int) : IO Nat := do
  let rows ← (← db query!"UPDATE decision SET status = 'expired', updated_at = {i64 now}
    WHERE status = 'open' AND expires IS NOT NULL AND expires <= {i64 now}
    RETURNING id" as String).toArray
  pure rows.size

/-- The most decisions one asker may have open at once: an agent cannot bury the list. -/
def maxOpenPerSource : Nat := 50

/-- What asking came to. -/
inductive Asking where
  | ok (d : Decision)
  /-- It was asked before as the other kind; nothing changed. -/
  | otherKind (d : Decision)
  /-- The asker has `maxOpenPerSource` decisions open already. -/
  | full

/-- Ask, or ask again. A new `(source, externalId)` is a new open decision. An open one takes
    what it is asked now, its revision bumped if what the owner reads changed. A closed one
    stays closed — expired ones included, which are closed before anything is looked up:
    asking again is how an asker that lost track learns what became of it, not a way back onto
    the list. -/
def ask (db : Conn) (source externalId : String) (a : Asked) (now : Int) : IO Asking :=
  withTransaction db do
    let _ ← expireDue db now
    let options := (toJson a.options).compress
    match ← find? db source externalId with
    | none =>
      let n ← (← db query!"SELECT count(*) FROM decision
        WHERE source = {source} AND status = 'open'" as Int64).toArray
      if n[0]!.toInt ≥ maxOpenPerSource then return .full
      let id ← randomId
      db exec!"INSERT INTO decision (id, source, external_id, kind, title, body, options, link,
          due, expires, revision, status, answer, asked_at, updated_at, urgency)
        VALUES ({id}, {source}, {externalId}, {a.kind.name}, {a.title}, {a.body}, {options},
          {a.link}, {a.due.map i64}, {a.expires.map i64}, 1, 'open', NULL, {i64 now}, {i64 now},
          {a.urgency.name})"
      pure (.ok { id, source, externalId, asked := a, revision := 1, status := .open
                  askedAt := now, updatedAt := now })
    | some d =>
      if d.asked.kind != a.kind then return .otherKind d
      if d.status != .open || d.asked == a then return .ok d
      let revision := if d.asked.sameContent a then d.revision else d.revision + 1
      db exec!"UPDATE decision SET title = {a.title}, body = {a.body}, options = {options},
          link = {a.link}, due = {a.due.map i64}, expires = {a.expires.map i64},
          urgency = {a.urgency.name}, revision = {i64 revision}, updated_at = {i64 now}
        WHERE id = {d.id} AND status = 'open'"
      pure (.ok { d with asked := a, revision, updatedAt := now })

/-- Apply an event to a decision, from the status it is in now — after closing what has
    expired, so that nothing past its `expires` is answered, withdrawn or resolved. -/
def apply (db : Conn) (id : String) (event : Event) (now : Int)
    (answer : Option String := none) (revision : Option Nat := none) : IO Outcome :=
  withTransaction db do
    let _ ← expireDue db now
    let some d ← get? db id | return .notFound
    if let some r := revision then
      if r != d.revision then
        return .conflict d s!"the question changed: it is at revision {d.revision}, not {r}"
    let some next := d.status.step d.asked.kind event
      | return .conflict d s!"a {d.asked.kind.name} that is {d.status.name} cannot take this"
    let answer := if event == .answer then answer else d.answer
    let rows ← (← db query!"UPDATE decision SET status = {next.name}, answer = {answer},
        updated_at = {i64 now}
      WHERE id = {id} AND status = {d.status.name} AND revision = {i64 d.revision}
      RETURNING id" as String).toArray
    if rows.isEmpty then return .conflict d "it changed meanwhile"
    return .ok { d with status := next, answer, updatedAt := now }

/-- What is waiting: the open decisions, soonest due first, then oldest. -/
def waiting (db : Conn) (now : Int) : IO (Array Decision) := do
  let _ ← expireDue db now
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at, urgency FROM decision
    WHERE status = 'open' ORDER BY due IS NULL, due, asked_at" as Row).toArray
  rows.mapM Row.toDecision

/-- An asker's own decisions, newest first. -/
def ofSource (db : Conn) (source : String) (now : Int) (limit : Nat := 200) :
    IO (Array Decision) := do
  let _ ← expireDue db now
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at, urgency FROM decision
    WHERE source = {source} ORDER BY asked_at DESC, rowid DESC LIMIT {Int64.ofNat limit}"
    as Row).toArray
  rows.mapM Row.toDecision

/-- An asker reports everything it still has open: any open decision of its that is not among
    them is resolved. This is what puts the list right after a report was lost. Returns the ids
    it closed. -/
def reconcile (db : Conn) (source : String) (stillOpen : Array String) (now : Int) :
    IO (Array String) := withTransaction db do
  let _ ← expireDue db now
  let open_ ← (← db query!"SELECT id, external_id FROM decision
    WHERE source = {source} AND status = 'open'" as (String × String)).toArray
  let gone := open_.filter fun (_, ext) => !stillOpen.contains ext
  for (id, _) in gone do
    db exec!"UPDATE decision SET status = 'resolved', updated_at = {i64 now}
      WHERE id = {id} AND status = 'open'"
  pure (gone.map (·.1))

/-! ## Documents

What an agent pushes and the owner will need soon. Withdrawn is final, as closed is for a
decision: a push that arrives after the withdrawal, late or repeated, does not bring it back.
A withdrawn document's files are deleted at once, and a past one's a while after it is off the
list; the row stays, so the agent can still learn what became of it. -/

private structure DocRow where
  id : String
  source : String
  externalId : String
  kind : String
  title : String
  note : String
  place : String
  origin : Option String
  links : String
  starts : Int64
  ends : Option Int64
  remind : String
  revision : Int64
  status : String
  pushedAt : Int64
  updatedAt : Int64
deriving SQLite.Row, Inhabited

/-- A document's files, in the order they were added; a reusable one as it now is, and only
    until it expires. -/
private def filesOf (db : Conn) (id : String) (now : Int) : IO (Array DocFile) := do
  let rows ← (← db query!"SELECT f.name, coalesce(r.type, f.type), coalesce(r.size, f.size),
      coalesce(f.title, r.title), coalesce(f.kind, r.kind, 'file'), f.ref
    FROM document_file f JOIN document d ON d.id = f.document
    LEFT JOIN reusable_file r ON r.source = d.source AND r.name = f.ref
    WHERE f.document = {id}
      AND (f.ref IS NULL OR (r.name IS NOT NULL AND (r.expires IS NULL OR r.expires > {i64 now})))
    ORDER BY f.rowid"
    as (String × String × Int64 × Option String × String × Option String)).toArray
  pure (rows.map fun (name, type, size, title, kind, reusable) =>
    { name, type, size := size.toInt.toNat, title, kind := (FileKind.ofName? kind).getD .file
      reusable })

private def DocRow.toDocument (db : Conn) (now : Int) (r : DocRow) : IO Document := do
  let some kind := DocKind.ofName? r.kind | throw (IO.userError s!"{r.id}: unknown kind {r.kind}")
  let some status := DocStatus.ofName? r.status
    | throw (IO.userError s!"{r.id}: unknown status {r.status}")
  let links ← IO.ofExcept (Json.parse r.links >>= fromJson? (α := Array Json) >>=
    (·.mapM DocLink.ofJson))
  let remind ← IO.ofExcept (Json.parse r.remind >>= fromJson? (α := Array Nat))
  return {
    id := r.id, source := r.source, externalId := r.externalId
    pushed := { kind, title := r.title, note := r.note, place := r.place, origin := r.origin
                links, starts := r.starts.toInt, ends := r.ends.map (·.toInt), remind }
    files := ← filesOf db r.id now
    revision := r.revision.toInt.toNat, status
    pushedAt := r.pushedAt.toInt, updatedAt := r.updatedAt.toInt }

def getDoc? (db : Conn) (id : String) (now : Int) : IO (Option Document) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document WHERE id = {id}"
    as DocRow).toArray
  rows[0]?.mapM (DocRow.toDocument db now)

def findDoc? (db : Conn) (source externalId : String) (now : Int) : IO (Option Document) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document
    WHERE source = {source} AND external_id = {externalId}" as DocRow).toArray
  rows[0]?.mapM (DocRow.toDocument db now)

/-- The most documents one agent may have on the list at once. -/
def maxShownPerSource : Nat := 50

/-- The most bytes of files one agent may keep, over all its documents. -/
def maxBytesPerSource : Nat := 200 * 1024 * 1024

/-- How long a past document's files are kept after it is off the list. -/
def keepFilesSeconds : Int := 30 * 86400

/-- How many documents an agent has on the list now. -/
private def shownOf (db : Conn) (source : String) (now : Int) : IO Nat := do
  let n ← (← db query!"SELECT count(*) FROM document
    WHERE source = {source} AND status = 'active' AND hide_at > {i64 now}" as Int64).toArray
  pure n[0]!.toInt.toNat

/-- How many bytes of files an agent keeps, its reusable ones included, but for the one file
    named: a document's (`id`, `name`), or a reusable one (`"" `, `name`). -/
private def bytesOf (db : Conn) (source id name : String) : IO Nat := do
  let n ← (← db query!"SELECT coalesce(sum(f.size), 0) FROM document_file f
    JOIN document d ON d.id = f.document
    WHERE d.source = {source} AND NOT (f.document = {id} AND f.name = {name})"
    as Int64).toArray
  let r ← (← db query!"SELECT coalesce(sum(size), 0) FROM reusable_file
    WHERE source = {source} AND NOT ({id} = '' AND name = {name})" as Int64).toArray
  pure (n[0]!.toInt.toNat + r[0]!.toInt.toNat)

/-- What pushing came to. -/
inductive Pushing where
  | ok (d : Document)
  /-- It was withdrawn; nothing changed. -/
  | withdrawn (d : Document)
  /-- The agent has `maxShownPerSource` documents on the list already. -/
  | full
  /-- A new one that would never be on the list. -/
  | past

/-- Push, or push again. A new `(source, externalId)` is a new document; an active one takes
    what it is pushed now — a changed ticket, a moved meeting — its revision bumped if anything
    changed; a withdrawn one stays withdrawn. A new one must not be past already, and one that
    is new or comes back on the list must find a place there. -/
def push (db : Conn) (source externalId : String) (p : Pushed) (now : Int) : IO Pushing :=
  withTransaction db do
    let links := (Json.arr (p.links.map DocLink.toJson)).compress
    let remind := (toJson p.remind).compress
    match ← findDoc? db source externalId now with
    | none =>
      if p.hideAt ≤ now then return .past
      if (← shownOf db source now) ≥ maxShownPerSource then return .full
      let id ← randomId
      db exec!"INSERT INTO document (id, source, external_id, kind, title, note, place, origin,
          links, starts, ends, hide_at, remind, revision, status, pushed_at, updated_at)
        VALUES ({id}, {source}, {externalId}, {p.kind.name}, {p.title}, {p.note}, {p.place},
          {p.origin}, {links}, {i64 p.starts}, {p.ends.map i64}, {i64 p.hideAt}, {remind}, 1,
          'active', {i64 now}, {i64 now})"
      pure (.ok { id, source, externalId, pushed := p, revision := 1, status := .active
                  pushedAt := now, updatedAt := now })
    | some d =>
      if d.status == .withdrawn then return .withdrawn d
      if d.pushed == p then return .ok d
      -- One that comes back on the list takes a place there.
      if !d.shown now && p.hideAt > now && (← shownOf db source now) ≥ maxShownPerSource then
        return .full
      let revision := d.revision + 1
      db exec!"UPDATE document SET kind = {p.kind.name}, title = {p.title}, note = {p.note},
          place = {p.place}, origin = {p.origin}, links = {links}, starts = {i64 p.starts},
          ends = {p.ends.map i64}, hide_at = {i64 p.hideAt}, remind = {remind},
          revision = {i64 revision}, updated_at = {i64 now}
        WHERE id = {d.id} AND status = 'active'"
      pure (.ok { d with pushed := p, revision, updatedAt := now })

/-- What a change to a document came to. -/
inductive DocOutcome where
  | ok (d : Document)
  | notFound
  /-- It is withdrawn or off the list, or has too many files already. -/
  | conflict (d : Document) (why : String)
  /-- The agent keeps `maxBytesPerSource` of files already. -/
  | full

private def touch (db : Conn) (id : String) (now : Int) : IO Unit :=
  db exec!"UPDATE document SET revision = revision + 1, updated_at = {i64 now} WHERE id = {id}"

/-- Take a document back, for good; its files go with it. -/
def withdrawDoc (db : Conn) (source externalId : String) (now : Int) : IO DocOutcome :=
  withTransaction db do
    let some d ← findDoc? db source externalId now | return .notFound
    if d.status == .withdrawn then return .conflict d "it is withdrawn already"
    db exec!"DELETE FROM document_file WHERE document = {d.id}"
    db exec!"UPDATE document SET status = 'withdrawn', updated_at = {i64 now} WHERE id = {d.id}"
    return .ok { d with status := .withdrawn, files := #[], updatedAt := now }

/-- Documents showing a reusable file that is about to go take the next revision, and stop
    showing it. -/
private def dropReferences (db : Conn) (source name : String) (now : Int) : IO Unit := do
  db exec!"UPDATE document SET revision = revision + 1, updated_at = {i64 now}
    WHERE source = {source} AND id IN (SELECT document FROM document_file WHERE ref = {name})"
  db exec!"DELETE FROM document_file WHERE ref = {name}
    AND document IN (SELECT id FROM document WHERE source = {source})"

/-- Delete the files of documents that have been off the list for `keepFilesSeconds`, and
    reusable files that have expired. It goes through the files, of which there are few, not the
    documents, which only ever grow. -/
def purgeFiles (db : Conn) (now : Int) : IO Unit := do
  db exec!"DELETE FROM document_file WHERE (SELECT hide_at FROM document
    WHERE id = document_file.document) <= {i64 (now - keepFilesSeconds)}"
  let expired ← (← db query!"SELECT source, name FROM reusable_file WHERE expires <= {i64 now}"
    as (String × String)).toArray
  for (source, name) in expired do
    dropReferences db source name now
    db exec!"DELETE FROM reusable_file WHERE source = {source} AND name = {name}"

/-- The checks a file must pass to be added to a document: it is on the list, and has room. -/
private def admitFile (d : Document) (name : String) (now : Int) : Option String :=
  if d.status == .withdrawn then some "it is withdrawn"
  else if !d.shown now then some "it is off the list"
  else if !d.files.any (·.name == name) && d.files.size ≥ maxFiles then
    some s!"a document has at most {maxFiles} files"
  else none

/-- Add a file to a document on the list, or replace the one of that name. The type, bytes and
    description are checked by the caller (`checkFile`, `FileMeta.validate`). -/
def putFile (db : Conn) (source externalId name type : String) (bytes : ByteArray) (now : Int)
    (info : FileMeta := {}) (maxBytes : Nat := maxBytesPerSource) : IO DocOutcome :=
  withTransaction db do
  -- Files of past documents count against `maxBytes` only until they are purged.
  purgeFiles db now
  let some d ← findDoc? db source externalId now | return .notFound
  if let some why := admitFile d name now then return .conflict d why
  if (← bytesOf db source d.id name) + bytes.size > maxBytes then return .full
  db exec!"INSERT INTO document_file (document, name, type, size, data, title, kind, ref)
    VALUES ({d.id}, {name}, {type}, {Int64.ofNat bytes.size}, {bytes}, {info.title},
      {info.kind.name}, NULL)
    ON CONFLICT (document, name) DO UPDATE SET type = excluded.type, size = excluded.size,
      data = excluded.data, title = excluded.title, kind = excluded.kind, ref = NULL"
  touch db d.id now
  return .ok (← getDoc? db d.id now).get!

/-- What showing a reusable file on a document came to. -/
inductive RefOutcome where
  | doc (o : DocOutcome)
  /-- The agent keeps no reusable file of that name (or it has expired). -/
  | noReusable
  /-- The description does not fit the file, e.g. a PDF as a scan code. -/
  | invalid (why : String)

/-- Show the agent's reusable file `ref` on a document, as its file `name`. The description, if
    given, is the document's own; else the reusable file's is shown. -/
def putRef (db : Conn) (source externalId name ref : String) (info : Option FileMeta)
    (now : Int) : IO RefOutcome := withTransaction db do
  purgeFiles db now
  let some d ← findDoc? db source externalId now | return .doc .notFound
  let types ← (← db query!"SELECT type FROM reusable_file WHERE source = {source} AND name = {ref}"
    as String).toArray
  let some type := types[0]? | return .noReusable
  if let some i := info then
    if let .error e := i.validate type then return .invalid e
  if let some why := admitFile d name now then return .doc (.conflict d why)
  db exec!"INSERT INTO document_file (document, name, type, size, data, title, kind, ref)
    VALUES ({d.id}, {name}, {type}, 0, {ByteArray.empty}, {info.bind (·.title)},
      {info.map (·.kind.name)}, {ref})
    ON CONFLICT (document, name) DO UPDATE SET type = excluded.type, size = 0,
      data = excluded.data, title = excluded.title, kind = excluded.kind, ref = excluded.ref"
  touch db d.id now
  return .doc (.ok (← getDoc? db d.id now).get!)

/-- Change how a document's file is described: its tab's label, whether it is a scan code. -/
def describeFile (db : Conn) (source externalId name : String) (info : FileMeta) (now : Int) :
    IO RefOutcome := withTransaction db do
  let some d ← findDoc? db source externalId now | return .doc .notFound
  let some f := d.files.find? (·.name == name) | return .doc .notFound
  if let .error e := info.validate f.type then return .invalid e
  if d.status == .withdrawn then return .doc (.conflict d "it is withdrawn")
  db exec!"UPDATE document_file SET title = {info.title}, kind = {info.kind.name}
    WHERE document = {d.id} AND name = {name}"
  touch db d.id now
  return .doc (.ok (← getDoc? db d.id now).get!)

def deleteFile (db : Conn) (source externalId name : String) (now : Int) : IO DocOutcome :=
  withTransaction db do
    let some d ← findDoc? db source externalId now | return .notFound
    if !d.files.any (·.name == name) then return .notFound
    db exec!"DELETE FROM document_file WHERE document = {d.id} AND name = {name}"
    touch db d.id now
    return .ok (← getDoc? db d.id now).get!

/-- What the owner will need: active documents not yet past, soonest first. -/
def upcoming (db : Conn) (now : Int) : IO (Array Document) := do
  purgeFiles db now
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document
    WHERE status = 'active' AND hide_at > {i64 now} ORDER BY starts, pushed_at" as DocRow).toArray
  rows.mapM (DocRow.toDocument db now)

/-- An agent's own documents, newest first, past and withdrawn ones included. -/
def docsOfSource (db : Conn) (source : String) (now : Int) (limit : Nat := 200) : IO (Array Document) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document
    WHERE source = {source} ORDER BY pushed_at DESC, rowid DESC LIMIT {Int64.ofNat limit}"
    as DocRow).toArray
  rows.mapM (DocRow.toDocument db now)

/-- A file of an active document, for the owner: its type and bytes; a reusable one's as it
    now is, unless it has expired. -/
def fileOf? (db : Conn) (id name : String) (now : Int) : IO (Option (String × ByteArray)) := do
  let rows ← (← db query!"SELECT coalesce(r.type, f.type),
      CASE WHEN f.ref IS NULL THEN f.data ELSE r.data END
    FROM document_file f JOIN document d ON d.id = f.document
    LEFT JOIN reusable_file r ON r.source = d.source AND r.name = f.ref
    WHERE f.document = {id} AND f.name = {name} AND d.status = 'active'
      AND (f.ref IS NULL OR (r.name IS NOT NULL AND (r.expires IS NULL OR r.expires > {i64 now})))"
    as (String × ByteArray)).toArray
  pure rows[0]?

/-! ## Reusable files -/

private def reusableRows (db : Conn) (source : String) (name : Option String) :
    IO (Array Reusable) := do
  let rows ← (← db query!"SELECT name, type, size, title, kind, expires, updated_at
    FROM reusable_file WHERE source = {source} AND ({name} IS NULL OR name = {name})
    ORDER BY name"
    as (String × String × Int64 × Option String × String × Option Int64 × Int64)).toArray
  pure (rows.map fun (name, type, size, title, kind, expires, updatedAt) =>
    { name, type, size := size.toInt.toNat
      info := { title, kind := (FileKind.ofName? kind).getD .file }
      expires := expires.map (·.toInt), updatedAt := updatedAt.toInt })

/-- An agent's reusable files, by name; expired ones are gone. -/
def reusableOf (db : Conn) (source : String) (now : Int) : IO (Array Reusable) := do
  purgeFiles db now
  reusableRows db source none

def findReusable? (db : Conn) (source name : String) (now : Int) : IO (Option Reusable) := do
  purgeFiles db now
  return (← reusableRows db source (some name))[0]?

/-- What keeping a reusable file came to. -/
inductive KeepOutcome where
  | ok (r : Reusable)
  /-- The agent keeps `maxReusable` of them already. -/
  | tooMany
  /-- The agent keeps `maxBytesPerSource` of files already. -/
  | full

/-- Keep a reusable file, or replace the one of that name: every document showing it shows the
    new one, at its next revision. -/
def putReusable (db : Conn) (source name type : String) (bytes : ByteArray) (info : FileMeta)
    (expires : Option Int) (now : Int) (maxBytes : Nat := maxBytesPerSource) :
    IO KeepOutcome := withTransaction db do
  purgeFiles db now
  let kept ← reusableRows db source none
  if !kept.any (·.name == name) && kept.size ≥ maxReusable then return .tooMany
  if (← bytesOf db source "" name) + bytes.size > maxBytes then return .full
  db exec!"INSERT INTO reusable_file (source, name, type, size, data, title, kind, expires,
      updated_at)
    VALUES ({source}, {name}, {type}, {Int64.ofNat bytes.size}, {bytes}, {info.title},
      {info.kind.name}, {expires.map i64}, {i64 now})
    ON CONFLICT (source, name) DO UPDATE SET type = excluded.type, size = excluded.size,
      data = excluded.data, title = excluded.title, kind = excluded.kind,
      expires = excluded.expires, updated_at = excluded.updated_at"
  db exec!"UPDATE document SET revision = revision + 1, updated_at = {i64 now}
    WHERE source = {source} AND id IN (SELECT document FROM document_file WHERE ref = {name})"
  return .ok (← reusableRows db source (some name))[0]!

/-- Delete a reusable file; the documents showing it stop showing it. -/
def deleteReusable (db : Conn) (source name : String) (now : Int) : IO Bool :=
  withTransaction db do
    if (← reusableRows db source (some name)).isEmpty then return false
    dropReferences db source name now
    db exec!"DELETE FROM reusable_file WHERE source = {source} AND name = {name}"
    return true

/-! ## Sessions -/

def createSession (db : Conn) (hash sub : String) (expires : Int) : IO Unit := do
  db exec!"INSERT INTO session (hash, sub, expires) VALUES ({hash}, {sub}, {i64 expires})"

/-- Whose a live session is; ended ones are cleared on the way. -/
def sessionOwner? (db : Conn) (hash : String) (now : Int) : IO (Option String) := do
  db exec!"DELETE FROM session WHERE expires <= {i64 now}"
  let rows ← (← db query!"SELECT sub FROM session WHERE hash = {hash}" as String).toArray
  pure rows[0]?

def endSession (db : Conn) (hash : String) : IO Unit := do
  db exec!"DELETE FROM session WHERE hash = {hash}"

/-! ## Notifications -/

def notificationSettings (db : Conn) : IO Notify.Settings := do
  let rows ← (← db query!"SELECT value FROM setting WHERE name = 'notifications'"
    as String).toArray
  match rows[0]? with
  | none => pure {}
  | some v => IO.ofExcept (Json.parse v >>= Notify.Settings.ofJson)

def setNotificationSettings (db : Conn) (s : Notify.Settings) : IO Unit := do
  let v := s.toJson.compress
  db exec!"INSERT INTO setting (name, value) VALUES ('notifications', {v})
    ON CONFLICT (name) DO UPDATE SET value = excluded.value"

/-- A device's subscription, as stored. -/
structure Device where
  endpoint : String
  p256dh : String
  auth : String
  label : String
  createdAt : Int64
deriving SQLite.Row, Inhabited

/-- The most devices the owner subscribes. -/
def maxDevices : Nat := 20

def devices (db : Conn) : IO (Array Device) := do
  (← db query!"SELECT endpoint, p256dh, auth, label, created_at FROM push_subscription
    ORDER BY created_at" as Device).toArray

/-- Subscribe a device, or take its new keys; false if there are `maxDevices` already. -/
def subscribe (db : Conn) (d : Device) : IO Bool := withTransaction db do
  let n ← (← db query!"SELECT count(*) FROM push_subscription WHERE endpoint != {d.endpoint}"
    as Int64).toArray
  if n[0]!.toInt ≥ maxDevices then return false
  db exec!"INSERT INTO push_subscription (endpoint, p256dh, auth, label, created_at)
    VALUES ({d.endpoint}, {d.p256dh}, {d.auth}, {d.label}, {d.createdAt})
    ON CONFLICT (endpoint) DO UPDATE SET p256dh = excluded.p256dh, auth = excluded.auth,
      label = excluded.label"
  return true

def unsubscribe (db : Conn) (endpoint : String) : IO Unit :=
  db exec!"DELETE FROM push_subscription WHERE endpoint = {endpoint}"

/-- The keys of notices already known, among these. -/
def knownNotices (db : Conn) (keys : Array String) : IO (Array String) := do
  let mut known := #[]
  for k in keys do
    let rows ← (← db query!"SELECT key FROM notice WHERE key = {k}" as String).toArray
    if !rows.isEmpty then known := known.push k
  return known

/-- A flag as its column holds it. (Written inline as `if … then 1 else 0`, it was stored as 0
    either way.) -/
private def flag (b : Bool) : Int64 := if b then 1 else 0

/-- Record a notice: to go out at `deliverAt` (in a digest or not), or, muted, never. -/
def addNotice (db : Conn) (n : Notify.Notice) (deliver : Option (Int × Bool)) (now : Int) :
    IO Unit := do
  match deliver with
  | some (at_, digest) =>
    db exec!"INSERT OR IGNORE INTO notice (key, ref, due_at, deliver_at, digest, sent_at, source,
        urgent)
      VALUES ({n.key}, {n.ref}, {i64 n.dueAt}, {i64 at_}, {flag digest}, NULL, {n.source},
        {flag n.urgent})"
  | none =>
    db exec!"INSERT OR IGNORE INTO notice (key, ref, due_at, deliver_at, digest, sent_at, source,
        urgent)
      VALUES ({n.key}, {n.ref}, {i64 n.dueAt}, NULL, 0, {i64 now}, {n.source}, 0)"

/-- The sources of the urgent notices due since `since`, one entry each. -/
def recentUrgent (db : Conn) (since : Int) : IO (Array String) := do
  (← db query!"SELECT source FROM notice WHERE urgent = 1 AND due_at > {i64 since}"
    as String).toArray

/-- The notices due by `now` and not yet sent: key, what it is about, whether for a digest,
    when it was to go out, and whether it is urgent. -/
def dueNotices (db : Conn) (now : Int) : IO (Array (String × String × Bool × Int × Bool)) := do
  let rows ← (← db query!"SELECT key, ref, digest, deliver_at, urgent FROM notice
    WHERE sent_at IS NULL AND deliver_at <= {i64 now} ORDER BY deliver_at, key"
    as (String × String × Int64 × Int64 × Int64)).toArray
  pure (rows.map fun (k, r, d, a, u) => (k, r, d != 0, a.toInt, u != 0))

def markSent (db : Conn) (keys : Array String) (now : Int) : IO Unit := do
  for k in keys do
    db exec!"UPDATE notice SET sent_at = {i64 now} WHERE key = {k}"

/-- Forget notices of what is long closed or past: an open decision's or a shown document's are
    kept, so that it is not told of again. -/
def forgetNotices (db : Conn) (now : Int) : IO Unit :=
  db exec!"DELETE FROM notice WHERE sent_at IS NOT NULL AND sent_at < {i64 (now - 30 * 86400)}
    AND ref NOT IN (SELECT id FROM decision WHERE status = 'open')
    AND ref NOT IN (SELECT id FROM document WHERE status = 'active' AND hide_at > {i64 now})"

end Krisis.Db
