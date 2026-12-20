import Krisis.Encoding
import Krisis.Json

/-!
# Decisions

A decision is something waiting for the owner: an `approval`, decided elsewhere (at its link),
or a `question`, answered here. Its status only moves forward (`Status.step`), which is what
lets an asker report state as often, as late and in whatever order it likes: a report can close
a decision, never reopen one.
-/

open Lean

namespace Krisis

inductive Kind where
  | approval
  | question
  deriving BEq, Repr, Inhabited

def Kind.name : Kind → String
  | .approval => "approval"
  | .question => "question"

def Kind.ofName? : String → Option Kind
  | "approval" => some .approval
  | "question" => some .question
  | _ => none

inductive Status where
  | «open»
  | answered
  | resolved
  | withdrawn
  | expired
  deriving BEq, Repr, Inhabited

def Status.name : Status → String
  | .open => "open"
  | .answered => "answered"
  | .resolved => "resolved"
  | .withdrawn => "withdrawn"
  | .expired => "expired"

def Status.ofName? : String → Option Status
  | "open" => some .open
  | "answered" => some .answered
  | "resolved" => some .resolved
  | "withdrawn" => some .withdrawn
  | "expired" => some .expired
  | _ => none

/-- Whether a decision in this status is on the list. -/
def Status.waiting : Status → Bool
  | .open => true
  | _ => false

/-- What can happen to a decision. -/
inductive Event where
  /-- The owner answers a question. -/
  | answer
  /-- The asker says it is decided (an approval) or that it has the answer (a question). -/
  | resolve
  /-- The asker takes it back. -/
  | withdraw
  /-- Its `expires` passed. -/
  | expire
  deriving BEq, Repr

/-- The one transition function. `none`: the event does not apply, and nothing changes. An
    answered question can still be resolved — the asker picking the answer up — but nothing
    else happens to it: it is off the list, and the answer stands. -/
def Status.step (kind : Kind) : Status → Event → Option Status
  | .open, .answer => if kind == .question then some .answered else none
  | .open, .resolve => some .resolved
  | .open, .withdraw => some .withdrawn
  | .open, .expire => some .expired
  | .answered, .resolve => some .resolved
  | _, _ => none

/-- How soon the owner should hear of a decision. An urgent one is notified at once, whatever
    the owner's digest and quiet hours say; only muting its source or kind silences it. A
    source's urgency is capped and can be refused by the owner (`Notify.Settings.admitUrgent`):
    an agent saying so is not enough. -/
inductive Urgency where
  | normal
  | urgent
  deriving BEq, Repr, Inhabited

def Urgency.name : Urgency → String
  | .normal => "normal"
  | .urgent => "urgent"

def Urgency.ofName? : String → Option Urgency
  | "normal" => some .normal
  | "urgent" => some .urgent
  | _ => none

/-- What an asker says about a decision when it asks, or asks again. -/
structure Asked where
  kind : Kind
  title : String
  body : String := ""
  options : Array String := #[]
  link : Option String := none
  due : Option Int := none
  expires : Option Int := none
  urgency : Urgency := .normal
  deriving BEq, Repr, Inhabited

structure Decision where
  id : String
  source : String
  externalId : String
  asked : Asked
  /-- Bumped whenever the asker changes what an open decision says; an answer names the
      revision it answers, so it cannot land on a question that changed under it. -/
  revision : Nat
  status : Status
  answer : Option String := none
  askedAt : Int
  updatedAt : Int
  deriving Repr, Inhabited

/-! ## Validation

What an asker writes is untrusted: bounded, and links `https` only. Rendering escapes it. -/

def maxTitle : Nat := 200
def maxBody : Nat := 20000
def maxOptions : Nat := 10
def maxOption : Nat := 200
def maxAnswer : Nat := 10000
def maxExternalId : Nat := 200

/-- Times are seconds since the epoch, and stored as 64-bit integers: anything outside this
    range is refused rather than wrapped. 2^40 seconds is beyond the year 36000. -/
def maxTime : Int := 2 ^ 40

def validExternalId (s : String) : Bool :=
  !s.isEmpty && s.length ≤ maxExternalId && s != "." && s != ".." &&
    s.all fun c => c.isAlphanum || c == '.' || c == '_' || c == ':' || c == '-'

/-- An `https` URL with a host and no whitespace or control characters. -/
def validLink (s : String) : Bool :=
  s.startsWith "https://" && s.length ≤ 2000 && s.length > 8 &&
    s.all fun c => c.toNat > 0x20 && c.toNat != 0x7f

/-- Characters that make text show something other than what it says: control characters,
    and the invisible and direction-changing format characters (soft hyphen, zero-width
    characters, bidirectional embeddings, overrides and isolates, word joiners, the BOM). -/
def deceptive (c : Char) : Bool :=
  let n := c.toNat
  n < 0x20 || (0x7f ≤ n && n ≤ 0x9f) || n == 0xad || (0x200b ≤ n && n ≤ 0x200f) ||
    (0x202a ≤ n && n ≤ 0x202e) || (0x2060 ≤ n && n ≤ 0x2069) || n == 0xfeff

/-- One line of plain text: no deceptive character at all. -/
def plainLine (s : String) : Bool := !s.any deceptive

/-- Plain text over several lines: line breaks and tabs, and no other deceptive character. -/
def plainText (s : String) : Bool := !s.any fun c => deceptive c && c != '\n' && c != '\t'

def Asked.validate (a : Asked) : Except String Asked := do
  if a.title.trimAscii.isEmpty then throw "a decision needs a title"
  if a.title.length > maxTitle then throw s!"the title is longer than {maxTitle} characters"
  if !plainLine a.title then throw "the title is one line of plain text"
  if a.body.length > maxBody then throw s!"the body is longer than {maxBody} characters"
  if !plainText a.body then throw "the body is plain text: no control or format characters"
  if a.options.size > maxOptions then throw s!"more than {maxOptions} options"
  if a.options.any (fun o => o.trimAscii.isEmpty || o.length > maxOption || !plainLine o) then
    throw s!"an option is one line of plain text, up to {maxOption} characters"
  if a.options.any (fun o => (a.options.filter (· == o)).size > 1) then
    throw "two options are the same"
  for t in [a.due, a.expires] do
    if let some t := t then
      if t < 0 || t ≥ maxTime then throw "a time is seconds since 1970, and not that far off"
  match a.kind, a.link with
  | .approval, none => throw "an approval links to where it is decided"
  | .approval, some _ =>
    if !a.options.isEmpty then throw "an approval is decided at its link, not by options"
  | .question, _ => pure ()
  if let some l := a.link then
    if !validLink l then throw "a link is an https URL"
  pure a

/-- Whether two askings say the same thing. Only what the owner reads and answers counts: a
    changed `due`, `expires` or `urgency` moves the decision in the list without making an
    answer to it stale. -/
def Asked.sameContent (a b : Asked) : Bool :=
  a.kind == b.kind && a.title == b.title && a.body == b.body && a.options == b.options &&
    a.link == b.link

/-- Whether `answer` answers a question with these options: one of them, or — with none —
    any text within bounds. -/
def validAnswer (options : Array String) (answer : String) : Bool :=
  if options.isEmpty then
    !answer.trimAscii.isEmpty && answer.length ≤ maxAnswer && plainText answer
  else options.contains answer

/-! ## JSON -/

def Asked.ofJson (j : Json) : Except String Asked := do
  let kindName ← j.getObjValAs? String "kind"
  let some kind := Kind.ofName? kindName | throw s!"'kind' is approval or question"
  let title ← j.getObjValAs? String "title"
  let body : Option String ← optField j "body"
  let options : Option (Array String) ← optField j "options"
  let link : Option String ← optField j "link"
  let due : Option Int ← optField j "due"
  let expires : Option Int ← optField j "expires"
  let urgency : Option String ← optField j "urgency"
  let urgency ← match urgency with
    | none => pure .normal
    | some u => match Urgency.ofName? u with
      | some u => pure u
      | none => throw "'urgency' is normal or urgent"
  pure { kind, title, body := body.getD "", options := options.getD #[], link, due, expires,
         urgency }

def Decision.toJson (d : Decision) : Json :=
  Json.mkObj [
    ("id", d.id), ("source", d.source), ("external_id", d.externalId),
    ("kind", d.asked.kind.name), ("title", d.asked.title), ("body", d.asked.body),
    ("options", Lean.toJson d.asked.options), ("link", Lean.toJson d.asked.link),
    ("due", Lean.toJson d.asked.due), ("expires", Lean.toJson d.asked.expires),
    ("urgency", d.asked.urgency.name), ("revision", d.revision), ("status", d.status.name),
    ("answer", Lean.toJson d.answer),
    ("asked_at", d.askedAt), ("updated_at", d.updatedAt)]

/-- An approval's link, with the way back to krisis once it is decided there: a `return` query
    parameter naming `<publicOrigin>/?decision=<id>`, percent-encoded, after the link's own query
    and before its fragment. The page deciding it (kleis's approval page) sends the owner back
    only to origins it is configured for, and keeps the return's path and query but not its
    fragment: the decision is named in the query. A link that already names a `return` keeps
    its own. -/
def returnLink (link publicOrigin id : String) : String :=
  let (base, fragment) := match link.splitOn "#" with
    | [] => ("", "")
    | b :: rest => (b, if rest.isEmpty then "" else "#" ++ "#".intercalate rest)
  let query := ((base.splitOn "?").drop 1 |> "?".intercalate)
  if (query.splitOn "&").any (·.startsWith "return=") then link
  else
    let sep := if query.isEmpty && !base.endsWith "?" then "?"
      else if base.endsWith "?" || base.endsWith "&" then "" else "&"
    base ++ sep ++ "return=" ++ Encoding.percentEncode s!"{publicOrigin}/?decision={id}" ++ fragment

/-- A decision as the owner's page reads it: an approval's link to decide it at also leads back
    here (`decide_link`), when krisis knows where it is served. -/
def Decision.toOwnerJson (d : Decision) (publicOrigin : Option String) : Json :=
  let decideLink := do
    guard (d.asked.kind == .approval)
    returnLink (← d.asked.link) (← publicOrigin) d.id
  d.toJson.setObjVal! "decide_link" (Lean.toJson (decideLink <|> d.asked.link))

end Krisis
