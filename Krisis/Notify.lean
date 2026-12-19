import Krisis.Document

/-!
# Notifications: what to tell the owner, and when

Something becomes worth a notification -- a decision is asked, a document's reminder is due, a
document is needed today -- and the owner's settings say when they hear of it:

- **immediately**, unless it is quiet hours, when it waits for their end;
- **in a digest**, at the next of the owner's digest times that is not in quiet hours, together
  with whatever else waits for it;
- or **never** (muted).

Settings go by kind (`Topic`) and can be overridden for one source, or for one source and kind.
An urgent decision is told at once whatever the digest and quiet hours say; muting still
silences it. A source gets `maxUrgentPerWindow` urgent notices an `urgentWindow`; beyond that,
and from a source the owner refused urgency, an urgent decision is told as any other. A hold
never makes a document's notice late for what it is about: a reminder that quiet hours would
hold past the document's start comes when it is due.

Everything here is pure; the time zone is a function from an instant to its offset, which the
caller reads from the system's time zone database (`Krisis.Notifier`).
-/

open Lean

namespace Krisis.Notify

inductive Mode where
  | immediate
  | digest
  | muted
  deriving BEq, Repr, Inhabited

def Mode.name : Mode → String
  | .immediate => "immediate"
  | .digest => "digest"
  | .muted => "muted"

def Mode.ofName? : String → Option Mode
  | "immediate" => some .immediate
  | "digest" => some .digest
  | "muted" => some .muted
  | _ => none

/-- What a notification is about, as the settings tell them apart. -/
inductive Topic where
  | question
  | approval
  | document
  deriving BEq, Repr, Inhabited

def Topic.name : Topic → String
  | .question => "question"
  | .approval => "approval"
  | .document => "document"

def Topic.ofName? : String → Option Topic
  | "question" => some .question
  | "approval" => some .approval
  | "document" => some .document
  | _ => none

def Topic.all : List Topic := [.question, .approval, .document]

def Topic.ofKind : Kind → Topic
  | .question => .question
  | .approval => .approval

/-- A source's own mode, for one kind or (`topic = none`) all of them. -/
structure SourceRule where
  source : String
  topic : Option Topic := none
  mode : Mode
  deriving BEq, Repr, Inhabited

/-- How long before a document starts its reminder comes, by kind, when the document does not
    say: seconds. -/
def defaultLeads : List (DocKind × Nat) :=
  [(.ticket, 3600), (.booking, 86400), (.meeting, 600), (.form, 86400), (.other, 3600)]

structure Settings where
  modes : List (Topic × Mode) := Topic.all.map (·, .immediate)
  sources : Array SourceRule := #[]
  /-- The times of the digest, minutes after local midnight; none is every hour. -/
  digestAt : Array Nat := #[9 * 60, 13 * 60, 18 * 60]
  /-- Quiet hours, from and until, minutes after local midnight; from after until spans
      midnight. -/
  quiet : Option (Nat × Nat) := none
  /-- An IANA time zone, which digest times and quiet hours are in. -/
  timeZone : String := "UTC"
  leads : List (DocKind × Nat) := defaultLeads
  /-- Whether a document's notifications on the day it is needed stay until it is past. -/
  pinToday : Bool := true
  /-- When the day's documents are pinned, minutes after local midnight. -/
  morning : Nat := 7 * 60
  /-- Sources whose urgent decisions are told as any other. -/
  refuseUrgent : Array String := #[]
  deriving BEq, Repr, Inhabited

def Settings.kindMode (s : Settings) (topic : Topic) : Mode :=
  ((s.modes.find? (·.1 == topic)).map (·.2)).getD .immediate

/-- The mode for a source and kind: the source's rule for the kind, else its rule for all
    kinds, else the kind's. -/
def Settings.modeFor (s : Settings) (source : String) (topic : Topic) : Mode :=
  let rule (t : Option Topic) := s.sources.find? fun r => r.source == source && r.topic == t
  match rule (some topic), rule none with
  | some r, _ => r.mode
  | none, some r => r.mode
  | none, none => s.kindMode topic

/-- The reminders of a document: its own lead times, or its kind's. -/
def Settings.leadsFor (s : Settings) (p : Pushed) : Array Nat :=
  if !p.remind.isEmpty then p.remind
  else #[((s.leads.find? (·.1 == p.kind)).map (·.2)).getD 3600]

/-! ## Local time -/

/-- A time zone: the offset from UTC, in seconds, at an instant. -/
structure Zone where
  offsetAt : Int → Int

def Zone.utc : Zone := ⟨fun _ => 0⟩

def Zone.fixed (offset : Int) : Zone := ⟨fun _ => offset⟩

/-- The local wall-clock time of an instant, in seconds since the local epoch. -/
def Zone.wall (z : Zone) (t : Int) : Int := t + z.offsetAt t

/-- The instant at which the local clock reads `wall`; in a gap of a change to summer time,
    the instant an hour on. -/
def Zone.instant (z : Zone) (wall : Int) : Int :=
  let first := wall - z.offsetAt wall
  wall - z.offsetAt first

/-- Local midnight before `t`, as a wall-clock time. -/
def Zone.dayWall (z : Zone) (t : Int) : Int := let w := z.wall t; w - w % 86400

def Zone.minuteOfDay (z : Zone) (t : Int) : Nat := ((z.wall t % 86400) / 60).toNat

/-- The first instant at or after `t` at which the local clock reads `minute`. -/
def Zone.next (z : Zone) (t : Int) (minute : Nat) : Int :=
  let day := z.dayWall t
  let today := z.instant (day + minute * 60)
  if today ≥ t then today else z.instant (day + 86400 + minute * 60)

def Zone.sameDay (z : Zone) (a b : Int) : Bool := z.dayWall a == z.dayWall b

/-- `HH:MM` local. -/
def Zone.clock (z : Zone) (t : Int) : String :=
  let m := z.minuteOfDay t
  let two (n : Nat) := if n < 10 then s!"0{n}" else toString n
  s!"{two (m / 60)}:{two (m % 60)}"

def Settings.quietAt (s : Settings) (z : Zone) (t : Int) : Bool :=
  match s.quiet with
  | none => false
  | some (f, u) =>
    let m := z.minuteOfDay t
    if f < u then f ≤ m && m < u else if u < f then f ≤ m || m < u else false

/-- When the quiet hours `t` is in end. -/
def Settings.quietEnd (s : Settings) (z : Zone) (t : Int) : Int :=
  match s.quiet with
  | none => t
  | some (_, u) => if s.quietAt z t then z.next t u else t

/-- The next digest at or after `t` that is not in quiet hours; if every one in the coming day
    is, the end of the quiet hours. -/
def Settings.nextDigest (s : Settings) (z : Zone) (t : Int) : Int :=
  let times := if s.digestAt.isEmpty then (List.range 24).toArray.map (· * 60) else s.digestAt
  let candidates := (times.map (z.next t)).qsort (· < ·)
  match candidates.find? (!s.quietAt z ·) with
  | some c => c
  | none => s.quietEnd z (candidates.getD 0 t)

/-! ## Notices -/

/-- Something to tell the owner of, from when it is due. -/
structure Notice where
  /-- What it is, once: a decision's `decision:<id>`, a reminder's
      `remind:<document>:<starts>:<lead>`, a pin's `pin:<document>:<starts>`. -/
  key : String
  /-- The decision's or the document's id. -/
  ref : String
  source : String
  topic : Topic
  /-- When it is due. -/
  dueAt : Int
  urgent : Bool := false
  /-- Holding it never makes it later than this. -/
  deadline : Option Int := none
  deriving BEq, Repr, Inhabited

/-- How many urgent notices a source gets within `urgentWindow`; more are told as any other, so
    that an agent cannot keep the owner's phone ringing through the night. -/
def maxUrgentPerWindow : Nat := 3

/-- Seconds. -/
def urgentWindow : Int := 3600

/-- Whether the owner lets a source's decisions be urgent. -/
def Settings.allowsUrgent (s : Settings) (source : String) : Bool :=
  !s.refuseUrgent.contains source

/-- The notices, those urgent kept urgent only if the owner allows it of their source and the
    source has not had `maxUrgentPerWindow` within the window. `recent`: the sources of the
    urgent notices already in the window, one entry each. -/
def Settings.admitUrgent (s : Settings) (recent : Array String) (notices : Array Notice) :
    Array Notice := Id.run do
  let mut seen := recent
  let mut out := #[]
  for n in notices do
    if !n.urgent then
      out := out.push n
    else if s.allowsUrgent n.source && (seen.filter (· == n.source)).size < maxUrgentPerWindow then
      seen := seen.push n.source
      out := out.push n
    else
      out := out.push { n with urgent := false }
  return out

/-- When a notice goes out, seen at `now`, and whether it goes in a digest; none: never. -/
def Settings.deliverAt (s : Settings) (z : Zone) (n : Notice) (now : Int) :
    Option (Int × Bool) :=
  let start := max n.dueAt now
  match s.modeFor n.source n.topic with
  | .muted => none
  | mode =>
    let (held, digest) :=
      if n.urgent then (start, false)
      else if mode == .digest then (s.nextDigest z start, true)
      else (s.quietEnd z start, false)
    match n.deadline with
    | some d => if held ≥ d then some (start, false) else some (held, digest)
    | none => some (held, digest)

def decisionNotice (d : Decision) (now : Int) : Notice :=
  { key := s!"decision:{d.id}", ref := d.id, source := d.source
    topic := Topic.ofKind d.asked.kind, dueAt := now, urgent := d.asked.urgency == .urgent }

/-- When the day's documents are pinned: the morning of the day it starts, or its start if
    that is earlier. -/
def Settings.pinAt (s : Settings) (z : Zone) (starts : Int) : Int :=
  min (z.instant (z.dayWall starts + s.morning * 60)) starts

/-- A document's notices that are due by `now`: its reminders before it starts, and its pin
    until it is past. -/
def Settings.documentNotices (s : Settings) (z : Zone) (d : Document) (now : Int) :
    Array Notice := Id.run do
  if !d.shown now then return #[]
  let p := d.pushed
  let base : Notice :=
    { key := "", ref := d.id, source := d.source, topic := .document, dueAt := 0 }
  let mut out := #[]
  for lead in s.leadsFor p do
    let dueAt := p.starts - lead
    if dueAt ≤ now && now < p.starts then
      out := out.push { base with key := s!"remind:{d.id}:{p.starts}:{lead}", dueAt
                                  deadline := some p.starts }
  if s.pinToday then
    let dueAt := s.pinAt z p.starts
    if dueAt ≤ now then
      out := out.push
        { base with key := s!"pin:{d.id}:{p.starts}", dueAt, deadline := some p.hideAt }
  return out

/-! ## Messages

What the service worker shows: a notification's title, text, tag and where a tap goes. A tag
is the thing's own, so a newer notification replaces the older one of the same thing. -/

structure Message where
  tag : String
  title : String
  body : String
  /-- Where a tap opens, on the page. -/
  url : String
  /-- When it was due, seconds. -/
  timestamp : Int
  /-- Stays until it is dismissed (or, for a document, until it is past). -/
  requireInteraction : Bool := false
  /-- Alerts again if it replaces one of the same tag. -/
  renotify : Bool := true
  silent : Bool := false
  /-- When the service worker closes it. -/
  hideAt : Option Int := none
  /-- A question answered from the notification: its id, revision and options. -/
  answer : Option (String × Nat × Array String) := none
  /-- `high` for the push service, which wakes a device for it. -/
  urgent : Bool := false
  /-- How long the push service keeps it for a device that is offline, seconds. -/
  ttl : Nat := 86400
  deriving BEq, Repr, Inhabited

/-- Questions with at most this many options are answered from the notification, where the
    platform has buttons. -/
def maxActions : Nat := 3

/-- At most `n` characters, with an ellipsis if cut. -/
def clip (n : Nat) (s : String) : String :=
  if s.length ≤ n then s else (s.take (n - 1)).toString ++ "…"

/-- The first line of a text, clipped. -/
def firstLine (n : Nat) (s : String) : String :=
  clip n (((s.splitOn "\n").find? (!·.trimAscii.isEmpty)).getD "").trimAscii.toString

/-- A decision's notification; urgent if it was asked so and (`admitted`) its notice was let
    be. -/
def ofDecision (d : Decision) (now : Int) (admitted : Bool := true) : Message :=
  let a := d.asked
  let urgent := a.urgency == .urgent && admitted
  let what := match a.kind with
    | .question => if urgent then "urgent question" else "question"
    | .approval => "approval"
  let body := match a.kind, firstLine 300 a.body with
    | .approval, _ => s!"{d.source}: decided at {((a.link.getD "").drop 8).takeWhile (· != '/')}"
    | .question, "" => s!"{d.source} asks"
    | .question, b => s!"{d.source}: {b}"
  let answer := if a.kind == .question && !a.options.isEmpty && a.options.size ≤ maxActions then
      some (d.id, d.revision, a.options) else none
  let ttl := match a.expires with
    | some e => if e > now then (e - now).toNat else 60
    | none => 7 * 86400
  { tag := s!"decision:{d.id}", title := clip 120 a.title, body := s!"{what} · {body}"
    url := s!"/#decision={d.id}", timestamp := now, requireInteraction := urgent, answer, urgent
    ttl := min ttl (28 * 86400) }

/-- `in 10 min`, `in 2 h`, `in 3 days`, or `now`. -/
def inWords (seconds : Int) : String :=
  if seconds ≤ 59 then "now"
  else if seconds < 3600 then s!"in {(seconds + 30) / 60} min"
  else if seconds < 2 * 86400 then s!"in {(seconds + 1800) / 3600} h"
  else s!"in {(seconds + 43200) / 86400} days"

/-- A document's reminder or pin. `pin`: the quiet one of the morning. -/
def Settings.ofDocument (s : Settings) (z : Zone) (d : Document) (now : Int) (pin : Bool) :
    Message :=
  let p := d.pushed
  let today := z.sameDay now p.starts || now ≥ p.starts
  let day := if z.sameDay now p.starts then "" else
    if z.sameDay (now + 86400) p.starts then "tomorrow " else ""
  let whenText := if now ≥ p.starts then s!"now, until {z.clock p.hideAt}"
    else s!"{day}{z.clock p.starts} ({inWords (p.starts - now)})"
  let place := if p.place.isEmpty then "" else s!" · {clip 120 p.place}"
  { tag := s!"document:{d.id}", title := clip 120 p.title, body := s!"{whenText}{place}"
    url := s!"/#document={d.id}", timestamp := now
    requireInteraction := s.pinToday && today, renotify := !pin, silent := pin
    hideAt := some p.hideAt
    ttl := if p.hideAt > now then min (p.hideAt - now).toNat (28 * 86400) else 60 }

/-- One notification for several things. -/
def digestOf (titles : Array String) (now : Int) : Message :=
  let shown := titles.extract 0 8
  let more := if titles.size > shown.size then s!"\n… and {titles.size - shown.size} more" else ""
  { tag := "digest", title := s!"{titles.size} things for you"
    body := "\n".intercalate (shown.map (clip 80 ·)).toList ++ more, url := "/", timestamp := now
    ttl := 86400 }

/-- One urgent notification for several urgent decisions: it wakes the device and stays. -/
def urgentOf (titles : Array String) (now : Int) : Message :=
  let m := digestOf titles now
  { m with tag := "urgent", title := s!"{titles.size} urgent decisions", requireInteraction := true
           urgent := true, ttl := 7 * 86400 }

def Message.toJson (m : Message) : Json :=
  Json.mkObj [
    ("tag", m.tag), ("title", m.title), ("body", m.body), ("url", m.url),
    ("timestamp", m.timestamp), ("requireInteraction", m.requireInteraction),
    ("renotify", m.renotify), ("silent", m.silent), ("hideAt", Lean.toJson m.hideAt),
    ("answer", match m.answer with
      | some (id, revision, options) =>
        Json.mkObj [("id", id), ("revision", revision), ("options", Lean.toJson options)]
      | none => Json.null)]

/-- The message as the device receives it, within `limit` bytes: shortened, and then without
    its buttons, if it has to be. -/
def Message.encode (m : Message) (limit : Nat) : ByteArray := Id.run do
  for cut in [m, { m with body := clip 100 m.body }, { m with body := "", answer := none }] do
    let bytes := cut.toJson.compress.toUTF8
    if bytes.size ≤ limit then return bytes
  return { m with title := clip 40 m.title, body := "", answer := none }.toJson.compress.toUTF8

/-! ## Planning a round -/

/-- What a notice that is due is about, as it now stands. -/
inductive Due where
  | decision (d : Decision)
  /-- A reminder, or (`pin`) the morning's pin. -/
  | document (d : Document) (pin : Bool)
  deriving Inhabited

structure DueNotice where
  key : String
  digest : Bool
  due : Due
  /-- When it was to go out. -/
  deliverAt : Int := 0
  /-- Whether it was let be urgent (`Settings.admitUrgent`). -/
  urgent : Bool := false
  deriving Inhabited

/-- More decisions than this at once, and those that are not urgent come as one. -/
def maxSingles : Nat := 3

/-- The messages of the notices due now, each with the keys it delivers: each document once,
    its reminder before its pin; what waited for a digest together; and a burst of decisions
    as one, the urgent ones as one urgent message. -/
def Settings.plan (s : Settings) (z : Zone) (now : Int) (due : Array DueNotice) :
    Array (Message × Array String) := Id.run do
  let mut out : Array (Message × Array String) := #[]
  let digested := due.filter (·.digest)
  let single := due.filter (!·.digest)
  -- Documents, one message each.
  let docs := single.filterMap fun n => match n.due with
    | .document d pin => some (n.key, d, pin)
    | _ => none
  let mut seen : Array String := #[]
  for (_, d, _) in docs do
    if seen.contains d.id then continue
    seen := seen.push d.id
    let mine := docs.filter (·.2.1.id == d.id)
    let pin := mine.all (·.2.2)
    out := out.push (s.ofDocument z d now pin, mine.map (·.1))
  -- Decisions: urgent ones alone; the rest alone if few, else together.
  let decisions := single.filterMap fun n => match n.due with
    | .decision d => some (n.key, d, n.urgent && d.asked.urgency == .urgent)
    | _ => none
  let urgent := decisions.filter (·.2.2)
  let rest := decisions.filter (!·.2.2)
  if urgent.size > maxSingles then
    out := out.push (urgentOf (urgent.map (·.2.1.asked.title)) now, urgent.map (·.1))
  else
    for (k, d, _) in urgent do out := out.push (ofDecision d now, #[k])
  if rest.size > maxSingles then
    out := out.push (digestOf (rest.map (·.2.1.asked.title)) now, rest.map (·.1))
  else
    for (k, d, _) in rest do out := out.push (ofDecision d now (admitted := false), #[k])
  -- The digest.
  let titleOf : Due → String
    | .decision d => d.asked.title
    | .document d _ => d.pushed.title
  if digested.size == 1 then
    let n := digested[0]!
    let m := match n.due with
      | .decision d => ofDecision d now (admitted := false)
      | .document d pin => s.ofDocument z d now pin
    out := out.push (m, #[n.key])
  else if digested.size > 1 then
    out := out.push (digestOf (digested.map (titleOf ·.due)) now, digested.map (·.key))
  return out

/-! ## Settings as JSON

Times are `HH:MM`, lead times minutes. -/

def parseClock (s : String) : Option Nat :=
  match s.splitOn ":" with
  | [h, m] =>
    if h.length != 2 || m.length != 2 then none else do
    let h ← h.toNat?
    let m ← m.toNat?
    if h < 24 && m < 60 then some (h * 60 + m) else none
  | _ => none

def showClock (m : Nat) : String := Zone.utc.clock (m * 60)

/-- A time zone's name as the tz database spells them: no way out of its directory. -/
def validZoneName (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 64 && !s.startsWith "/" && !(s.splitOn "/").any (· == "..") &&
    s.all fun c => c.isAlphanum || c == '/' || c == '_' || c == '-' || c == '+'

def maxSourceRules : Nat := 200

def Settings.toJson (s : Settings) : Json :=
  Json.mkObj [
    ("kinds", Json.mkObj (Topic.all.map fun t => (t.name, Json.str (s.kindMode t).name))),
    ("sources", Json.arr (s.sources.map fun r => Json.mkObj ([("source", Json.str r.source),
      ("mode", Json.str r.mode.name)] ++
      (r.topic.map (fun t => [("kind", Json.str t.name)])).getD []))),
    ("digest_at", Lean.toJson (s.digestAt.map showClock)),
    ("quiet", match s.quiet with
      | some (f, u) => Json.mkObj [("from", showClock f), ("until", showClock u)]
      | none => Json.null),
    ("time_zone", s.timeZone),
    ("lead_minutes", Json.mkObj (s.leads.map fun (k, l) => (k.name, Json.num (l / 60 : Nat)))),
    ("pin_today", s.pinToday),
    ("morning", showClock s.morning),
    ("refuse_urgent", Lean.toJson s.refuseUrgent)]

def Settings.ofJson (j : Json) : Except String Settings := do
  let d : Settings := {}
  let mode (v : Json) : Except String Mode := do
    let some m := Mode.ofName? (← v.getStr?) | throw "a mode is immediate, digest or muted"
    pure m
  let clock (what : String) (v : Json) : Except String Nat := do
    let some m := parseClock (← v.getStr?) | throw s!"{what} is a time, HH:MM"
    pure m
  let kinds : Option Json ← optField j "kinds"
  let modes ← match kinds with
    | none => pure d.modes
    | some k => Topic.all.mapM fun t => do
      match k.getObjVal? t.name with
      | .ok v => pure (t, ← mode v)
      | .error _ => pure (t, Mode.immediate)
  let sources : Option (Array Json) ← optField j "sources"
  let sources ← (sources.getD #[]).mapM fun r => do
    let source ← r.getObjValAs? String "source"
    let topic : Option String ← optField r "kind"
    let topic ← topic.mapM fun t => match Topic.ofName? t with
      | some t => pure t
      | none => throw "a rule's 'kind' is question, approval or document"
    pure ({ source, topic, mode := ← mode (r.getObjValD "mode") } : SourceRule)
  if sources.size > maxSourceRules then throw s!"at most {maxSourceRules} rules for sources"
  if sources.any (fun r => r.source.isEmpty || r.source.length > 100) then
    throw "a rule names its source"
  let digestAt : Option (Array Json) ← optField j "digest_at"
  let digestAt ← match digestAt with
    | none => pure d.digestAt
    | some ts => ts.mapM (clock "a digest time")
  let digestAt := (digestAt.toList.eraseDups.toArray).qsort (· < ·)
  let quiet : Option Json ← optField j "quiet"
  let quiet ← quiet.mapM fun q => do
    pure (← clock "'quiet.from'" (q.getObjValD "from"),
      ← clock "'quiet.until'" (q.getObjValD "until"))
  let zone : Option String ← optField j "time_zone"
  let zone := zone.getD d.timeZone
  if !validZoneName zone then throw "'time_zone' is a time zone's name, e.g. Europe/Berlin"
  let leads : Option Json ← optField j "lead_minutes"
  let leads ← match leads with
    | none => pure d.leads
    | some l => defaultLeads.mapM fun (k, dflt) => do
      match l.getObjVal? k.name with
      | .ok v =>
        let m ← v.getNat?
        if m * 60 > maxRemind then throw "a lead time is at most 30 days"
        pure (k, m * 60)
      | .error _ => pure (k, dflt)
  let pin : Option Bool ← optField j "pin_today"
  let morning : Option Json ← optField j "morning"
  let morning ← match morning with
    | none => pure d.morning
    | some m => clock "'morning'" m
  let refuse : Option (Array String) ← optField j "refuse_urgent"
  let refuseUrgent := (refuse.getD #[]).toList.eraseDups.toArray
  if refuseUrgent.size > maxSourceRules then
    throw s!"at most {maxSourceRules} sources refused urgency"
  if refuseUrgent.any (fun r => r.isEmpty || r.length > 100) then
    throw "'refuse_urgent' names sources"
  pure { modes, sources, digestAt, quiet, timeZone := zone, leads, pinToday := pin.getD true
         morning, refuseUrgent }

end Krisis.Notify
