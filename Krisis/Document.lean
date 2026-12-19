import Krisis.Model

/-!
# Documents

A document is something the owner will need soon — a ticket, a booking, a meeting's link and
passcode, a form to send back — pushed by an agent that found it, so it is at hand when it is
needed rather than dug out of the mail at the last minute. It is needed from `starts`, and is
off the list once `ends` has passed, or, without an end, a grace period after `starts`.

An agent pushes a document under an external id of its own, as it asks a decision: pushing again
updates it, withdrawing takes it back for good. Files (a PDF, a pass) are uploaded beside it,
one request each.
-/

open Lean

namespace Krisis

inductive DocKind where
  | ticket
  | booking
  | meeting
  | form
  | other
  deriving BEq, Repr, Inhabited

def DocKind.name : DocKind → String
  | .ticket => "ticket"
  | .booking => "booking"
  | .meeting => "meeting"
  | .form => "form"
  | .other => "other"

def DocKind.ofName? : String → Option DocKind
  | "ticket" => some .ticket
  | "booking" => some .booking
  | "meeting" => some .meeting
  | "form" => some .form
  | "other" => some .other
  | _ => none

/-- What a link does when the owner taps it. -/
inductive LinkKind where
  /-- Adds a pass to a wallet: a Google Wallet save link, or an Apple Wallet `.pkpass`. -/
  | wallet
  /-- A PDF somewhere else. -/
  | pdf
  /-- Joins an online meeting; may come with a passcode. -/
  | meeting
  /-- Any other page: the booking, the programme, a form to fill in. -/
  | web
  deriving BEq, Repr, Inhabited

def LinkKind.name : LinkKind → String
  | .wallet => "wallet"
  | .pdf => "pdf"
  | .meeting => "meeting"
  | .web => "web"

def LinkKind.ofName? : String → Option LinkKind
  | "wallet" => some .wallet
  | "pdf" => some .pdf
  | "meeting" => some .meeting
  | "web" => some .web
  | _ => none

structure DocLink where
  kind : LinkKind
  url : String
  /-- What the button says instead of the kind's own words, e.g. "Add to Apple Wallet". -/
  label : Option String := none
  /-- A meeting's passcode, shown beside its link. -/
  passcode : Option String := none
  deriving BEq, Repr, Inhabited

/-- What an agent says about a document when it pushes it, or pushes it again. -/
structure Pushed where
  kind : DocKind
  title : String
  /-- Plain text: seat, booking code, what to bring. -/
  note : String := ""
  /-- Where: a venue's or a station's address, one line. -/
  place : String := ""
  /-- Where the agent found it, e.g. a mail's Message-ID or a notification id. -/
  origin : Option String := none
  links : Array DocLink := #[]
  /-- When it is needed, in seconds since the epoch. -/
  starts : Int
  ends : Option Int := none
  /-- How long before `starts` the owner wants to be reminded, in seconds. Kept for the
      notifications to come; nothing acts on it yet. -/
  remind : Array Nat := #[]
  deriving BEq, Repr, Inhabited

inductive DocStatus where
  | active
  | withdrawn
  deriving BEq, Repr, Inhabited

def DocStatus.name : DocStatus → String
  | .active => "active"
  | .withdrawn => "withdrawn"

def DocStatus.ofName? : String → Option DocStatus
  | "active" => some .active
  | "withdrawn" => some .withdrawn
  | _ => none

/-- A file of a document, without its bytes. -/
structure DocFile where
  name : String
  type : String
  size : Nat
  deriving BEq, Repr, Inhabited

structure Document where
  id : String
  source : String
  externalId : String
  pushed : Pushed
  files : Array DocFile := #[]
  /-- Bumped whenever what the owner sees changes, files included. -/
  revision : Nat
  status : DocStatus
  pushedAt : Int
  updatedAt : Int
  deriving Repr, Inhabited

/-! ## When it is shown -/

/-- How long a document without an end stays on the list after it starts. -/
def graceSeconds : Int := 6 * 3600

/-- When it is off the list: at its end, or a grace period after it starts. -/
def Pushed.hideAt (p : Pushed) : Int := p.ends.getD (p.starts + graceSeconds)

/-- Whether the owner sees it now. -/
def Document.shown (d : Document) (now : Int) : Bool :=
  d.status == .active && now < d.pushed.hideAt

/-! ## Validation

As for decisions: what an agent writes is untrusted, bounded, plain text, links `https` only. -/

def maxNote : Nat := 5000
def maxPlace : Nat := 300
def maxOrigin : Nat := 500
def maxLinks : Nat := 10
def maxLabel : Nat := 100
def maxPasscode : Nat := 100
def maxReminders : Nat := 5
/-- A reminder is at most this long before the start. -/
def maxRemind : Nat := 30 * 86400
/-- The longest a document stays on the list once it starts: an agent cannot pin one there for
    good. -/
def maxSpan : Int := 90 * 86400
/-- How far ahead a document may start, so that none waits under "Later" for years. -/
def maxAhead : Int := 365 * 86400

def DocLink.validate (l : DocLink) : Except String Unit := do
  if !validLink l.url then throw "a link is an https URL"
  if let some t := l.label then
    if t.trimAscii.isEmpty || t.length > maxLabel || !plainLine t then
      throw s!"a link's label is one line of plain text, up to {maxLabel} characters"
  if let some p := l.passcode then
    if l.kind != .meeting then throw "only a meeting link has a passcode"
    if p.isEmpty || p.length > maxPasscode || !plainLine p then
      throw s!"a passcode is one line of plain text, up to {maxPasscode} characters"

def Pushed.validate (p : Pushed) : Except String Pushed := do
  if p.title.trimAscii.isEmpty then throw "a document needs a title"
  if p.title.length > maxTitle then throw s!"the title is longer than {maxTitle} characters"
  if !plainLine p.title then throw "the title is one line of plain text"
  if p.note.length > maxNote then throw s!"the note is longer than {maxNote} characters"
  if !plainText p.note then throw "the note is plain text: no control or format characters"
  if p.place.length > maxPlace || !plainLine p.place then
    throw s!"the place is one line of plain text, up to {maxPlace} characters"
  if let some o := p.origin then
    if o.length > maxOrigin || !plainLine o then
      throw s!"the origin is one line of plain text, up to {maxOrigin} characters"
  if p.links.size > maxLinks then throw s!"more than {maxLinks} links"
  for l in p.links do l.validate
  if p.starts < 0 || p.starts ≥ maxTime then
    throw "'starts' is seconds since 1970, and not that far off"
  if let some e := p.ends then
    if e < p.starts then throw "'ends' is not before 'starts'"
  if p.hideAt - p.starts > maxSpan then throw "a document is needed for at most 90 days"
  if p.remind.size > maxReminders then throw s!"more than {maxReminders} reminders"
  if p.remind.any (· > maxRemind) then throw "a reminder is at most 30 days before the start"
  if p.remind.any (fun r => (p.remind.filter (· == r)).size > 1) then
    throw "two reminders are the same"
  pure p

/-- Checks that need the time it is pushed at: it starts at most `maxAhead` from now. A past one
    is the store's to judge, since updating a document to the past is fine but pushing a new one
    is not. -/
def Pushed.validateAt (p : Pushed) (now : Int) : Except String Unit := do
  if p.starts > now + maxAhead then throw "a document starts at most a year from now"

/-! ## Files

Only what the owner opens with one tap, each checked by its first bytes as well as its type:
served from krisis's own origin, a file must be what it says it is. -/

/-- The largest file taken. -/
def maxFileBytes : Nat := 10 * 1024 * 1024
def maxFiles : Nat := 5
def maxFileName : Nat := 100

/-- The file types taken, and how each one starts. -/
def fileTypes : List (String × ByteArray) := [
  ("application/pdf", "%PDF-".toUTF8),
  ("image/png", ByteArray.mk #[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
  ("image/jpeg", ByteArray.mk #[0xff, 0xd8, 0xff]),
  -- An Apple Wallet pass is a ZIP archive.
  ("application/vnd.apple.pkpass", ByteArray.mk #[0x50, 0x4b, 0x03, 0x04])]

/-- A file's name: letters, digits and `. _ -`, not starting with a dot. -/
def validFileName (s : String) : Bool :=
  !s.isEmpty && s.length ≤ maxFileName && !s.startsWith "." &&
    s.all fun c => c.isAlphanum || c == '.' || c == '_' || c == '-'

/-- The media type of a `Content-Type` header, without its parameters, in lower case. -/
def mediaType (header : String) : String :=
  ((header.splitOn ";").headD "").trimAscii.toString.toLower

/-- Whether these bytes may be kept as a file of this type. -/
def checkFile (type : String) (bytes : ByteArray) : Except String Unit := do
  let some (_, magic) := fileTypes.find? (·.1 == type)
    | throw s!"a file is one of {", ".intercalate (fileTypes.map (·.1))}"
  if bytes.size > maxFileBytes then throw s!"a file is at most {maxFileBytes} bytes"
  if bytes.size < magic.size || (bytes.extract 0 magic.size).toList != magic.toList then
    throw s!"this is not a {type} file"

/-! ## JSON -/

def DocLink.ofJson (j : Json) : Except String DocLink := do
  let kindName ← j.getObjValAs? String "kind"
  let some kind := LinkKind.ofName? kindName
    | throw "a link's 'kind' is wallet, pdf, meeting or web"
  let url ← j.getObjValAs? String "url"
  let label : Option String ← optField j "label"
  let passcode : Option String ← optField j "passcode"
  pure { kind, url, label, passcode }

def DocLink.toJson (l : DocLink) : Json :=
  Json.mkObj [("kind", l.kind.name), ("url", l.url), ("label", Lean.toJson l.label),
    ("passcode", Lean.toJson l.passcode)]

def Pushed.ofJson (j : Json) : Except String Pushed := do
  let kindName ← j.getObjValAs? String "kind"
  let some kind := DocKind.ofName? kindName
    | throw "'kind' is ticket, booking, meeting, form or other"
  let title ← j.getObjValAs? String "title"
  let note : Option String ← optField j "note"
  let place : Option String ← optField j "place"
  let origin : Option String ← optField j "origin"
  let links : Option (Array Json) ← optField j "links"
  let links ← (links.getD #[]).mapM DocLink.ofJson
  let starts ← j.getObjValAs? Int "starts" |>.mapError (fun _ =>
    "'starts' is when it is needed, in seconds since 1970")
  let ends : Option Int ← optField j "ends"
  let remind : Option (Array Nat) ← optField j "remind"
  pure { kind, title, note := note.getD "", place := place.getD "", origin, links, starts, ends
         remind := remind.getD #[] }

def DocFile.toJson (docId : String) (f : DocFile) : Json :=
  Json.mkObj [("name", f.name), ("type", f.type), ("size", f.size),
    ("url", s!"/api/upcoming/{docId}/files/{f.name}")]

def Document.toJson (d : Document) (now : Int) : Json :=
  let p := d.pushed
  Json.mkObj [
    ("id", d.id), ("source", d.source), ("external_id", d.externalId),
    ("kind", p.kind.name), ("title", p.title), ("note", p.note), ("place", p.place),
    ("origin", Lean.toJson p.origin), ("links", Json.arr (p.links.map DocLink.toJson)),
    ("starts", p.starts), ("ends", Lean.toJson p.ends), ("hide_at", p.hideAt),
    ("remind", Lean.toJson p.remind), ("files", Json.arr (d.files.map (DocFile.toJson d.id))),
    ("revision", d.revision), ("status", d.status.name), ("shown", d.shown now),
    ("pushed_at", d.pushedAt), ("updated_at", d.updatedAt)]

end Krisis
