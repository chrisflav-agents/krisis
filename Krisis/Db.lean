import SQLite
import Krisis.Document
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
    PRIMARY KEY (document, name)
  );
  -- The owner's sessions, by the SHA-256 of the cookie's token.
  CREATE TABLE IF NOT EXISTS session (
    hash TEXT PRIMARY KEY,
    sub TEXT NOT NULL,
    expires INTEGER NOT NULL
  );
"

def schemaVersion : Nat := 2

def connect (path : System.FilePath) : IO Conn := do
  let db ← SQLite.openWith path .readWriteCreate (busyTimeoutMs := 10000)
  db.exec "PRAGMA journal_mode = WAL"
  db.exec "PRAGMA secure_delete = ON"
  db.exec schemaSql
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
deriving SQLite.Row, Inhabited

private def Row.toDecision (r : Row) : IO Decision := do
  let some kind := Kind.ofName? r.kind | throw (IO.userError s!"{r.id}: unknown kind {r.kind}")
  let some status := Status.ofName? r.status
    | throw (IO.userError s!"{r.id}: unknown status {r.status}")
  let options ← IO.ofExcept (Json.parse r.options >>= fromJson? (α := Array String))
  return {
    id := r.id, source := r.source, externalId := r.externalId
    asked := { kind, title := r.title, body := r.body, options, link := r.link
               due := r.due.map (·.toInt), expires := r.expires.map (·.toInt) }
    revision := r.revision.toInt.toNat, status, answer := r.answer
    askedAt := r.askedAt.toInt, updatedAt := r.updatedAt.toInt }

private def columns : String :=
  "id, source, external_id, kind, title, body, options, link, due, expires, revision, status, \
   answer, asked_at, updated_at"

def get? (db : Conn) (id : String) : IO (Option Decision) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at FROM decision WHERE id = {id}"
    as Row).toArray
  rows[0]?.mapM Row.toDecision

def find? (db : Conn) (source externalId : String) : IO (Option Decision) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at FROM decision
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
          due, expires, revision, status, answer, asked_at, updated_at)
        VALUES ({id}, {source}, {externalId}, {a.kind.name}, {a.title}, {a.body}, {options},
          {a.link}, {a.due.map i64}, {a.expires.map i64}, 1, 'open', NULL, {i64 now}, {i64 now})"
      pure (.ok { id, source, externalId, asked := a, revision := 1, status := .open
                  askedAt := now, updatedAt := now })
    | some d =>
      if d.asked.kind != a.kind then return .otherKind d
      if d.status != .open || d.asked == a then return .ok d
      let revision := if d.asked.sameContent a then d.revision else d.revision + 1
      db exec!"UPDATE decision SET title = {a.title}, body = {a.body}, options = {options},
          link = {a.link}, due = {a.due.map i64}, expires = {a.expires.map i64},
          revision = {i64 revision}, updated_at = {i64 now}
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
    expires, revision, status, answer, asked_at, updated_at FROM decision
    WHERE status = 'open' ORDER BY due IS NULL, due, asked_at" as Row).toArray
  rows.mapM Row.toDecision

/-- An asker's own decisions, newest first. -/
def ofSource (db : Conn) (source : String) (now : Int) (limit : Nat := 200) :
    IO (Array Decision) := do
  let _ ← expireDue db now
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, body, options, link, due,
    expires, revision, status, answer, asked_at, updated_at FROM decision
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

private def filesOf (db : Conn) (id : String) : IO (Array DocFile) := do
  let rows ← (← db query!"SELECT name, type, size FROM document_file WHERE document = {id}
    ORDER BY name" as (String × String × Int64)).toArray
  pure (rows.map fun (name, type, size) => { name, type, size := size.toInt.toNat })

private def DocRow.toDocument (db : Conn) (r : DocRow) : IO Document := do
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
    files := ← filesOf db r.id
    revision := r.revision.toInt.toNat, status
    pushedAt := r.pushedAt.toInt, updatedAt := r.updatedAt.toInt }

def getDoc? (db : Conn) (id : String) : IO (Option Document) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document WHERE id = {id}"
    as DocRow).toArray
  rows[0]?.mapM (DocRow.toDocument db)

def findDoc? (db : Conn) (source externalId : String) : IO (Option Document) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document
    WHERE source = {source} AND external_id = {externalId}" as DocRow).toArray
  rows[0]?.mapM (DocRow.toDocument db)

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

/-- How many bytes of files an agent keeps, but for the one file named. -/
private def bytesOf (db : Conn) (source id name : String) : IO Nat := do
  let n ← (← db query!"SELECT coalesce(sum(f.size), 0) FROM document_file f
    JOIN document d ON d.id = f.document
    WHERE d.source = {source} AND NOT (f.document = {id} AND f.name = {name})"
    as Int64).toArray
  pure n[0]!.toInt.toNat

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
    match ← findDoc? db source externalId with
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
    let some d ← findDoc? db source externalId | return .notFound
    if d.status == .withdrawn then return .conflict d "it is withdrawn already"
    db exec!"DELETE FROM document_file WHERE document = {d.id}"
    db exec!"UPDATE document SET status = 'withdrawn', updated_at = {i64 now} WHERE id = {d.id}"
    return .ok { d with status := .withdrawn, files := #[], updatedAt := now }

/-- Delete the files of documents that have been off the list for `keepFilesSeconds`. It goes
    through the files, of which there are few, not the documents, which only ever grow. -/
def purgeFiles (db : Conn) (now : Int) : IO Unit :=
  db exec!"DELETE FROM document_file WHERE (SELECT hide_at FROM document
    WHERE id = document_file.document) <= {i64 (now - keepFilesSeconds)}"

/-- Add a file to a document on the list, or replace the one of that name. The type and bytes
    are checked by the caller (`checkFile`). -/
def putFile (db : Conn) (source externalId name type : String) (bytes : ByteArray) (now : Int)
    (maxBytes : Nat := maxBytesPerSource) : IO DocOutcome := withTransaction db do
  -- Files of past documents count against `maxBytes` only until they are purged.
  purgeFiles db now
  let some d ← findDoc? db source externalId | return .notFound
  if d.status == .withdrawn then return .conflict d "it is withdrawn"
  if !d.shown now then return .conflict d "it is off the list"
  if !d.files.any (·.name == name) && d.files.size ≥ maxFiles then
    return .conflict d s!"a document has at most {maxFiles} files"
  if (← bytesOf db source d.id name) + bytes.size > maxBytes then return .full
  db exec!"INSERT INTO document_file (document, name, type, size, data)
    VALUES ({d.id}, {name}, {type}, {Int64.ofNat bytes.size}, {bytes})
    ON CONFLICT (document, name) DO UPDATE SET type = excluded.type, size = excluded.size,
      data = excluded.data"
  touch db d.id now
  return .ok (← getDoc? db d.id).get!

def deleteFile (db : Conn) (source externalId name : String) (now : Int) : IO DocOutcome :=
  withTransaction db do
    let some d ← findDoc? db source externalId | return .notFound
    if !d.files.any (·.name == name) then return .notFound
    db exec!"DELETE FROM document_file WHERE document = {d.id} AND name = {name}"
    touch db d.id now
    return .ok (← getDoc? db d.id).get!

/-- What the owner will need: active documents not yet past, soonest first. -/
def upcoming (db : Conn) (now : Int) : IO (Array Document) := do
  purgeFiles db now
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document
    WHERE status = 'active' AND hide_at > {i64 now} ORDER BY starts, pushed_at" as DocRow).toArray
  rows.mapM (DocRow.toDocument db)

/-- An agent's own documents, newest first, past and withdrawn ones included. -/
def docsOfSource (db : Conn) (source : String) (limit : Nat := 200) : IO (Array Document) := do
  let rows ← (← db query!"SELECT id, source, external_id, kind, title, note, place, origin, links,
    starts, ends, remind, revision, status, pushed_at, updated_at FROM document
    WHERE source = {source} ORDER BY pushed_at DESC, rowid DESC LIMIT {Int64.ofNat limit}"
    as DocRow).toArray
  rows.mapM (DocRow.toDocument db)

/-- A file of an active document, for the owner: its type and bytes. -/
def fileOf? (db : Conn) (id name : String) : IO (Option (String × ByteArray)) := do
  let rows ← (← db query!"SELECT f.type, f.data FROM document_file f
    JOIN document d ON d.id = f.document
    WHERE f.document = {id} AND f.name = {name} AND d.status = 'active'"
    as (String × ByteArray)).toArray
  pure rows[0]?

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

end Krisis.Db
