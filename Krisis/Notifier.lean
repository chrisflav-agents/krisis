import Std.Sync.Mutex
import Krisis.Db
import Krisis.PushOut

/-!
# The notifier

Every half minute: find what has become worth telling the owner (`discover`) and record it as a
notice, with when it goes out by the owner's settings; then send what is due, grouped
(`Notify.Settings.plan`), to every device the owner subscribed. A notice about something that
closed or moved meanwhile is dropped. A message that reached no device for a reason that may
pass -- the push service busy, no connection -- is tried again on the next round, for an hour.

Without a device, or without push configured, notices are spent all the same: subscribing a
device later does not bring a flood of old news.
-/

namespace Krisis.Notifier

/-- The settings' time zone, from the system's time zone database. -/
def zoneOf (name : String) : IO Notify.Zone := do
  if name == "UTC" then return .utc
  let rules ← Std.Time.Database.defaultGetZoneRules name
  return ⟨fun t => (rules.timezoneAt
    (Std.Time.Timestamp.ofSecondsSinceUnixEpoch (.ofInt t))).offset.second.val⟩

/-- Record what has become due by `now`: decisions asked, documents' reminders and pins. -/
def discover (db : Db.Conn) (s : Notify.Settings) (z : Notify.Zone) (now : Int) : IO Nat := do
  let decisions ← Db.waiting db now
  let docs ← Db.upcoming db now
  let notices := decisions.map (Notify.decisionNotice · now) ++
    docs.flatMap (s.documentNotices z · now)
  let known ← Db.knownNotices db (notices.map (·.key))
  let fresh := s.admitUrgent (← Db.recentUrgent db (now - Notify.urgentWindow))
    (notices.filter (!known.contains ·.key))
  for n in fresh do Db.addNotice db n (s.deliverAt z n now) now
  return fresh.size

/-- The notices due by `now`, with what each is about as it now stands, and the keys of those
    about something no longer there: a decision closed, a document past, withdrawn or moved. -/
def collect (db : Db.Conn) (now : Int) : IO (Array Notify.DueNotice × Array String) := do
  let mut due := #[]
  let mut stale := #[]
  for (key, ref, digest, deliverAt, urgent) in ← Db.dueNotices db now do
    let current : Option Notify.Due ← match key.splitOn ":" with
      | ["decision", _] => do
        let d ← Db.get? db ref
        pure (d.filter (·.status == .open) |>.map .decision)
      | kind :: _ :: starts :: _ => do
        let d ← Db.getDoc? db ref now
        pure <| d.filter (fun d => d.shown now && toString d.pushed.starts == starts &&
          (kind == "pin" || now < d.pushed.starts)) |>.map (.document · (kind == "pin"))
      | _ => pure none
    match current with
    | some c => due := due.push { key, digest, due := c, deliverAt, urgent }
    | none => stale := stale.push key
  return (due, stale)

/-- How long a message that reached no device is tried again. -/
def retrySeconds : Int := 3600

/-- One round: what is due is planned under the lock, and sent outside it. `send` is true when
    the message reached a device, or there was none to reach. -/
def tick (db : Std.Mutex Db.Conn) (send : Notify.Message → IO Bool) (now : Int) : IO Unit := do
  let (plan, due) ← db.atomically do
    let conn ← get
    let s ← Db.notificationSettings conn
    let z ← try zoneOf s.timeZone catch e =>
      log "notify" s!"time zone {s.timeZone}: {e}; using UTC"
      pure .utc
    let _ ← discover conn s z now
    let (due, stale) ← collect conn now
    Db.markSent conn stale now
    Db.forgetNotices conn now
    return (s.plan z now due, due)
  for (m, keys) in plan do
    let ok ← send m
    let oldest := (due.filter (keys.contains ·.key)).foldl (min · ·.deliverAt) now
    if ok || now - oldest > retrySeconds then
      db.atomically do Db.markSent (← get) keys now

/-- Send a message to every device. True if it reached one, or there is none to reach, or no
    device could take it for a reason that will not pass. A device whose subscription is gone is
    forgotten. -/
def deliver (db : Std.Mutex Db.Conn) (sender : PushOut.Sender) (m : Notify.Message)
    (now : Int) : IO (Bool × Array (String × String)) := do
  let devices ← db.atomically do Db.devices (← get)
  let payload := m.encode WebPush.maxPlaintext
  let mut reached := devices.isEmpty
  let mut again := false
  let mut report := #[]
  for d in devices do
    let (some p256dh, some auth) := (Encoding.unbase64url d.p256dh, Encoding.unbase64url d.auth)
      | continue
    let r ← sender.send { endpoint := d.endpoint, p256dh, auth } payload m.ttl m.urgent now
    match r with
    | .ok =>
      reached := true
      report := report.push (d.label, "sent")
    | .gone =>
      log "notify" s!"{d.label}: the subscription is gone; forgetting it"
      db.atomically do Db.unsubscribe (← get) d.endpoint
      report := report.push (d.label, "gone, forgotten")
    | .failed a why =>
      log "notify" s!"{d.label}: {why}"
      again := again || a
      report := report.push (d.label, why)
  return (reached || !again, report)

/-- Round after round, for as long as the server runs. -/
def run (db : Std.Mutex Db.Conn) (sender : Option PushOut.Sender) : IO Unit := do
  while true do
    try
      let now ← nowSeconds
      tick db (fun m => match sender with
        | some s => (·.1) <$> deliver db s m now
        | none => pure true) now
    catch e =>
      log "notify" s!"{e}"
    IO.sleep 30000

end Krisis.Notifier
