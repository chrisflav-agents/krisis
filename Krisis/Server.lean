import Std.Http
import Std.Sync.Mutex
import Krisis.Config
import Krisis.Crypto
import Krisis.Db
import Krisis.Notifier
import Krisis.Oidc

/-!
# HTTP server

Two kinds of principal:

- **the owner**, signed in through the identity provider (a session cookie) or by bearer token:
  reads what is waiting and answers questions, and reads what is upcoming; subscribes devices
  to push messages and says what they are told of;
- **an asker**, by name and bearer token: asks, reads and withdraws its own decisions, reports
  them resolved, and reports the set it still has open; pushes, updates and withdraws the
  documents the owner will need, and their files. Every asker route names an `external_id`, and
  the asker's name is the `source` it is looked up under, so an asker cannot so much as name
  another's decision or document.

Nobody approves anything here: an approval is decided at its link, and krisis only lists it.
-/

open Std.Http Std.Http.Server Std.Async Std.Net Lean

namespace Krisis.Server

structure AppContext where
  config : Config
  db : Std.Mutex Db.Conn
  /-- The provider's endpoints, once discovered. -/
  endpoints : Std.Mutex (Option Oidc.Endpoints)
  /-- Push messages to the owner's devices, when configured. -/
  push : Option PushOut.Sender := none

def AppContext.withDb (ctx : AppContext) (act : Db.Conn → IO α) : IO α :=
  ctx.db.atomically do act (← get)

structure Req where
  method : Method
  segments : List String
  /-- The body as text; empty if it is not UTF-8. -/
  body : String
  bytes : ByteArray := .empty
  header : String → Option String
  /-- A query parameter, percent-decoded. -/
  query : String → Option String := fun _ => none

/-- The token of `Authorization: Bearer <token>`; the scheme is matched without regard to case. -/
def bearerOf (header : String → Option String) : Option String := do
  let h ← header "authorization"
  if (h.take 7).toString.toLower == "bearer " then some (h.drop 7).toString.trimAscii.toString
  else none

/-- The largest request body read: a decision's fields at their limits fit with room to spare. -/
def maxBodyBytes : Nat := 64 * 1024

/-- The largest body of a request to this path: a file upload's is a file's. -/
def bodyLimit : List String → Nat
  | ["documents", _, "files", _] => maxFileBytes
  | ["files", _] => maxFileBytes
  | _ => maxBodyBytes

structure ApiResponse where
  status : Std.Http.Status := .ok
  body : Json := Json.mkObj []
  headers : List (String × String) := []
  /-- A file instead of JSON: its type and bytes. -/
  file : Option (String × ByteArray) := none

inductive ApiError where
  | badRequest (msg : String)
  | unauthorized (msg : String)
  | forbidden (msg : String)
  | notFound (msg : String)
  | conflict (msg : String) (current : Option Decision)
  | docConflict (msg : String) (current : Json)
  | tooMany (msg : String)
  | tooLarge
  | server (msg : String)

def ApiError.toResponse : ApiError → ApiResponse
  | .badRequest m => { status := .badRequest, body := Json.mkObj [("error", m)] }
  | .unauthorized m => { status := .unauthorized, body := Json.mkObj [("error", m)] }
  | .forbidden m => { status := .forbidden, body := Json.mkObj [("error", m)] }
  | .notFound m => { status := .notFound, body := Json.mkObj [("error", m)] }
  | .conflict m d => { status := .conflict
                       body := Json.mkObj [("error", m), ("decision", toJson (d.map (·.toJson)))] }
  | .docConflict m d => { status := .conflict, body := Json.mkObj [("error", m), ("document", d)] }
  | .tooMany m => { status := .tooManyRequests, body := Json.mkObj [("error", m)] }
  | .tooLarge => { status := .payloadTooLarge
                   body := Json.mkObj [("error", s!"a request body is at most {maxBodyBytes} \
                     bytes, a file at most {maxFileBytes}")] }
  | .server m => { status := .internalServerError, body := Json.mkObj [("error", m)] }

abbrev ApiM := ExceptT ApiError IO

def fail (e : ApiError) : ApiM α := throwThe ApiError e
def ok (j : Json) : ApiM ApiResponse := pure { body := j }
def liftIO (act : IO α) : ApiM α := ExceptT.lift act
def AppContext.dbM (ctx : AppContext) (act : Db.Conn → IO α) : ApiM α := liftIO (ctx.withDb act)

def parseJson (body : String) : ApiM Json :=
  match Json.parse body with
  | .ok j => pure j
  | .error e => fail (.badRequest s!"invalid JSON: {e}")

inductive Principal where
  /-- The owner; `session` when by the sign-in cookie rather than a token. -/
  | owner (session : Bool)
  | asker (a : Asker)

def AppContext.secure (ctx : AppContext) : Bool :=
  (ctx.config.publicOrigin.getD "").startsWith "https://"

/-- Over TLS the cookies are `__Host-` ones, which a browser takes only from this very host --
    with `Secure`, `Path=/` and no `Domain` -- so no sibling site under the same domain can set
    one that shadows them. -/
def AppContext.sessionCookie (ctx : AppContext) : String :=
  (if ctx.secure then "__Host-" else "") ++ "krisis_session"

def AppContext.loginCookie (ctx : AppContext) : String :=
  (if ctx.secure then "__Host-" else "") ++ "krisis_login"

/-- The value of a cookie of the request. -/
def cookieOf (header : String → Option String) (name : String) : Option String := do
  let raw ← header "cookie"
  let pair ← (raw.splitOn ";").find? fun p => (p.trimAscii.toString.splitOn "=").head? == some name
  let v := ("=".intercalate ((pair.trimAscii.toString.splitOn "=").drop 1))
  if v.isEmpty then none else some v

/-- A cookie's attributes: the whole site, never to scripts, and over TLS when the page is. -/
def AppContext.cookieAttrs (ctx : AppContext) (sameSite : String) : String :=
  s!"; Path=/; HttpOnly; SameSite={sameSite}" ++ (if ctx.secure then "; Secure" else "")

/-- By bearer token if the request carries one -- a bad one is refused even beside a good
    cookie -- and else by the session cookie. -/
def AppContext.authenticate (ctx : AppContext) (header : String → Option String) :
    IO (Option Principal) := do
  if let some token := bearerOf header then
    let h := Crypto.sha256Hex token
    if some h == ctx.config.ownerTokenHash then return some (.owner false)
    return (ctx.config.askers.find? (·.tokenHash == h)).map .asker
  let some c := ctx.config.oidc | return none
  let some token := cookieOf header ctx.sessionCookie | return none
  let sub ← ctx.withDb (Db.sessionOwner? · (Crypto.sha256Hex token) (← nowSeconds))
  -- An owner taken out of the configuration is signed out with it.
  return if sub.any c.owners.contains then some (.owner true) else none

def decisions (ds : Array Decision) : Json := Json.mkObj [("decisions", toJson (ds.map (·.toJson)))]

def outcome : Db.Outcome → ApiM ApiResponse
  | .ok d => ok d.toJson
  | .notFound => fail (.notFound "no such decision")
  | .conflict d why => fail (.conflict why (some d))

/-! ## Askers -/

def externalId (s : String) : ApiM String :=
  if validExternalId s then pure s
  else fail (.badRequest "an external id is up to 200 letters, digits and . _ : -")

def ask (ctx : AppContext) (asker : Asker) (ext : String) (r : Req) : ApiM ApiResponse := do
  let a ← match Asked.ofJson (← parseJson r.body) >>= Asked.validate with
    | .ok a => pure a
    | .error e => fail (.badRequest e)
  if let .error e := asker.mayAsk a then fail (.forbidden e)
  match ← ctx.dbM (Db.ask · asker.name ext a (← liftIO nowSeconds)) with
  | .ok d => ok d.toJson
  | .otherKind d => fail (.conflict s!"{ext} was asked as {d.asked.kind.name}" (some d))
  | .full => fail (.tooMany s!"{Db.maxOpenPerSource} decisions are open already")

def mine (ctx : AppContext) (source ext : String) : ApiM Decision := do
  let some d ← ctx.dbM (Db.find? · source ext) | fail (.notFound "no such decision")
  pure d

def askerEvent (ctx : AppContext) (source ext : String) (e : Event) : ApiM ApiResponse := do
  let d ← mine ctx source ext
  outcome (← ctx.dbM (Db.apply · d.id e (← liftIO nowSeconds)))

def reconcile (ctx : AppContext) (source : String) (r : Req) : ApiM ApiResponse := do
  let j ← parseJson r.body
  let stillOpen ← match j.getObjValAs? (Array String) "open" with
    | .ok a => pure a
    | .error _ => fail (.badRequest "'open' is the list of external ids still open")
  let closed ← ctx.dbM (Db.reconcile · source stillOpen (← liftIO nowSeconds))
  ok (Json.mkObj [("closed", toJson closed)])

/-! ## Documents, from agents -/

def docOutcome (now : Int) : Db.DocOutcome → ApiM ApiResponse
  | .ok d => ok (d.toJson now)
  | .notFound => fail (.notFound "no such document")
  | .conflict d why => fail (.docConflict why (d.toJson now))
  | .full => fail (.tooMany s!"an agent keeps at most {Db.maxBytesPerSource} bytes of files")

def push (ctx : AppContext) (source ext : String) (r : Req) : ApiM ApiResponse := do
  let p ← match Pushed.ofJson (← parseJson r.body) >>= Pushed.validate with
    | .ok p => pure p
    | .error e => fail (.badRequest e)
  let now ← liftIO nowSeconds
  if let .error e := p.validateAt now then fail (.badRequest e)
  match ← ctx.dbM (Db.push · source ext p now) with
  | .ok d => ok (d.toJson now)
  | .withdrawn d =>
    fail (.docConflict s!"{ext} is withdrawn; push it under a new external id" (d.toJson now))
  | .full => fail (.tooMany s!"{Db.maxShownPerSource} documents are on the list already")
  | .past => fail (.badRequest "it is past already: 'ends', or 'starts' without one, is gone by")

def fileName (s : String) : ApiM String :=
  if validFileName s then pure s
  else fail (.badRequest s!"a file name is up to {maxFileName} letters, digits and . _ -, \
    not starting with a dot")

def refOutcome (now : Int) : Db.RefOutcome → ApiM ApiResponse
  | .doc o => docOutcome now o
  | .noReusable => fail (.notFound "no such reusable file")
  | .invalid why => fail (.badRequest why)

/-- A file's bytes, with their type: what the agent names, checked against what they are. -/
def fileBytes (r : Req) : ApiM String :=
  match checkFile ((r.header "content-type").getD "") r.bytes with
  | .ok type => pure type
  | .error e => fail (.badRequest e)

/-- A file's description from the query, checked for a file of `type`. -/
def fileMeta (r : Req) (type : String) : ApiM FileMeta :=
  match FileMeta.ofQuery r.query >>= fun m => (m.validate type).map fun _ => m with
  | .ok m => pure m
  | .error e => fail (.badRequest e)

/-- `PUT /api/documents/<ext>/files/<name>`: the bytes of a file, described by the query; or, as
    JSON, the agent's reusable file to show under this name (`{"reusable": …}`), or a new
    description of the file of this name (`{"title": …, "kind": …}`). -/
def upload (ctx : AppContext) (source ext name : String) (r : Req) : ApiM ApiResponse := do
  let now ← liftIO nowSeconds
  if mediaType ((r.header "content-type").getD "") == "application/json" then
    let j ← parseJson r.body
    let info ← match FileMeta.ofJson j with
      | .ok m => pure m
      | .error e => fail (.badRequest e)
    let ref : Option String ← match optField (α := String) j "reusable" with
      | .ok v => pure v
      | .error e => fail (.badRequest e)
    let given := (j.getObjVal? "title").isOk || (j.getObjVal? "kind").isOk
    match ref with
    | some ref =>
      let ref ← fileName ref
      let info := if given then some info else none
      refOutcome now (← ctx.dbM (Db.putRef · source ext name ref info now))
    | none => refOutcome now (← ctx.dbM (Db.describeFile · source ext name info now))
  else
    let type ← fileBytes r
    let info ← fileMeta r type
    docOutcome now (← ctx.dbM (Db.putFile · source ext name type r.bytes now info))

def documentRoutes (ctx : AppContext) (source : String) (r : Req) : ApiM ApiResponse := do
  let now ← liftIO nowSeconds
  match r.method, r.segments with
  | .get, ["documents"] =>
    let ds ← ctx.dbM (Db.docsOfSource · source now)
    ok (Json.mkObj [("documents", Json.arr (ds.map (·.toJson now)))])
  | .put, ["documents", e] => push ctx source (← externalId e) r
  | .get, ["documents", e] =>
    let some d ← ctx.dbM (Db.findDoc? · source (← externalId e) now) | fail (.notFound "no such document")
    ok (d.toJson now)
  | .delete, ["documents", e] =>
    docOutcome now (← ctx.dbM (Db.withdrawDoc · source (← externalId e) now))
  | .put, ["documents", e, "files", f] => upload ctx source (← externalId e) (← fileName f) r
  | .delete, ["documents", e, "files", f] =>
    docOutcome now (← ctx.dbM (Db.deleteFile · source (← externalId e) (← fileName f) now))
  | _, _ => fail (.notFound "no such endpoint")

/-- `PUT /api/files/<name>?title=…&kind=…&expires=…`: keep a reusable file. -/
def keepReusable (ctx : AppContext) (source name : String) (r : Req) : ApiM ApiResponse := do
  let type ← fileBytes r
  let info ← fileMeta r type
  let now ← liftIO nowSeconds
  let expires ← match r.query "expires" with
    | none => pure none
    | some e => match e.toInt? with
      | some e => pure (some e)
      | none => fail (.badRequest "'expires' is seconds since 1970")
  if let .error e := validateExpires expires now then fail (.badRequest e)
  match ← ctx.dbM (Db.putReusable · source name type r.bytes info expires now) with
  | .ok f => ok f.toJson
  | .tooMany => fail (.tooMany s!"an agent keeps at most {maxReusable} reusable files")
  | .full => fail (.tooMany s!"an agent keeps at most {Db.maxBytesPerSource} bytes of files")

def reusableRoutes (ctx : AppContext) (source : String) (r : Req) : ApiM ApiResponse := do
  let now ← liftIO nowSeconds
  match r.method, r.segments with
  | .get, ["files"] =>
    let fs ← ctx.dbM (Db.reusableOf · source now)
    ok (Json.mkObj [("files", Json.arr (fs.map (·.toJson)))])
  | .get, ["files", n] =>
    let some f ← ctx.dbM (Db.findReusable? · source (← fileName n) now)
      | fail (.notFound "no such reusable file")
    ok f.toJson
  | .put, ["files", n] => keepReusable ctx source (← fileName n) r
  | .delete, ["files", n] =>
    if ← ctx.dbM (Db.deleteReusable · source (← fileName n) now) then
      ok (Json.mkObj [("deleted", ← fileName n)])
    else fail (.notFound "no such reusable file")
  | _, _ => fail (.notFound "no such endpoint")

def askerRoutes (ctx : AppContext) (asker : Asker) (r : Req) : ApiM ApiResponse := do
  let source := asker.name
  match r.method, r.segments with
  | .get, ["asked"] => ok (decisions (← ctx.dbM (Db.ofSource · source (← liftIO nowSeconds))))
  | .put, ["asked"] => reconcile ctx source r
  | .put, ["asked", e] => ask ctx asker (← externalId e) r
  | .get, ["asked", e] =>
    let ext ← externalId e
    let _ ← ctx.dbM (Db.expireDue · (← liftIO nowSeconds))
    ok (← mine ctx source ext).toJson
  | .delete, ["asked", e] => askerEvent ctx source (← externalId e) .withdraw
  | .post, ["asked", e, "resolve"] => askerEvent ctx source (← externalId e) .resolve
  | _, "documents" :: _ => documentRoutes ctx source r
  | _, "files" :: _ => reusableRoutes ctx source r
  | _, _ => fail (.notFound "no such endpoint")

/-! ## The owner -/

def answer (ctx : AppContext) (id : String) (r : Req) : ApiM ApiResponse := do
  let j ← parseJson r.body
  let some d ← ctx.dbM (Db.get? · id) | fail (.notFound "no such decision")
  let .ok (revision : Nat) := j.getObjValAs? Nat "revision"
    | fail (.badRequest "'revision' is the revision being answered")
  let .ok (text : String) := j.getObjValAs? String "answer"
    | fail (.badRequest "'answer' is required")
  if d.asked.kind == .approval then
    fail (.conflict "an approval is decided at its link" (some d))
  if !validAnswer d.asked.options text then
    fail (.badRequest (if d.asked.options.isEmpty
      then "the answer is empty, too long or not plain text"
      else "the answer is one of the options"))
  outcome (← ctx.dbM (Db.apply · id .answer (← liftIO nowSeconds) text revision))

/-! ## Notifications, for the owner -/

/-- A device's id in the API: the SHA-256 of its endpoint, which is the device's secret. -/
def deviceId (endpoint : String) : String := Crypto.sha256Hex endpoint

def notificationsJson (ctx : AppContext) : ApiM Json := do
  let s ← ctx.dbM Db.notificationSettings
  let devices ← ctx.dbM Db.devices
  pure (Json.mkObj [
    ("push", ctx.push.isSome),
    ("public_key", toJson (ctx.push.map (Encoding.base64url ·.publicKey))),
    ("settings", s.toJson),
    ("devices", Json.arr (devices.map fun d => Json.mkObj [("id", deviceId d.endpoint),
      ("label", d.label), ("created_at", d.createdAt.toInt)])),
    ("sources", toJson (ctx.config.askers.map (·.name)))])

def putSettings (ctx : AppContext) (r : Req) : ApiM ApiResponse := do
  let s ← match Notify.Settings.ofJson (← parseJson r.body) with
    | .ok s => pure s
    | .error e => fail (.badRequest e)
  if let .error e ← liftIO (Notifier.zoneOf s.timeZone).toBaseIO then
    fail (.badRequest s!"no time zone {s.timeZone} here: {e}")
  ctx.dbM (Db.setNotificationSettings · s)
  ok (← notificationsJson ctx)

def maxLabel : Nat := 60

/-- A device the page subscribed: the subscription as the browser gives it (`endpoint`,
    `keys.p256dh`, `keys.auth`), and what the owner calls the device. -/
def subscribeDevice (ctx : AppContext) (r : Req) : ApiM ApiResponse := do
  let some sender := ctx.push | fail (.notFound "push messages are not configured")
  let j ← parseJson r.body
  let field (k : String) : Except String String := j.getObjValAs? String k
  let key (k : String) : Except String String := (j.getObjValD "keys").getObjValAs? String k
  let (.ok endpoint, .ok p256dh, .ok auth) := (field "endpoint", key "p256dh", key "auth")
    | fail (.badRequest "a subscription has 'endpoint' and 'keys' with 'p256dh' and 'auth'")
  let label := ((field "label").toOption.getD "").trimAscii.toString
  let label := if label.isEmpty then "a device" else label
  if label.length > maxLabel || !plainLine label then
    fail (.badRequest s!"a device's label is one line, up to {maxLabel} characters")
  if !sender.allows endpoint then
    fail (.badRequest "the endpoint is not at a push service krisis posts to")
  if ((Encoding.unbase64url p256dh).bind P256.decodePoint).isNone then
    fail (.badRequest "'keys.p256dh' is a P-256 public key, in base64url")
  if (Encoding.unbase64url auth).map (·.size) != some 16 then
    fail (.badRequest "'keys.auth' is 16 bytes, in base64url")
  let added ← ctx.dbM (Db.subscribe · { endpoint, p256dh, auth, label
                                        createdAt := Int64.ofInt (← liftIO nowSeconds) })
  if !added then fail (.tooMany s!"at most {Db.maxDevices} devices are subscribed")
  ok (Json.mkObj [("id", deviceId endpoint), ("label", label)])

def unsubscribeDevice (ctx : AppContext) (id : String) : ApiM ApiResponse := do
  let devices ← ctx.dbM Db.devices
  let some d := devices.find? (deviceId ·.endpoint == id) | fail (.notFound "no such device")
  ctx.dbM (Db.unsubscribe · d.endpoint)
  ok (Json.mkObj [("removed", id)])

/-- A message to every device, to see that they get one. -/
def testMessage (ctx : AppContext) : ApiM ApiResponse := do
  let some sender := ctx.push | fail (.notFound "push messages are not configured")
  let now ← liftIO nowSeconds
  let m : Notify.Message := { tag := "test", title := "krisis", url := "/#settings"
                              body := "Notifications reach this device.", timestamp := now
                              ttl := 600 }
  let (_, report) ← liftIO (Notifier.deliver ctx.db sender m now)
  ok (Json.mkObj [("devices", Json.arr (report.map fun (label, result) =>
    Json.mkObj [("label", label), ("result", result)]))])

def notificationRoutes (ctx : AppContext) (r : Req) : ApiM ApiResponse := do
  match r.method, r.segments with
  | .get, ["notifications"] => ok (← notificationsJson ctx)
  | .put, ["notifications", "settings"] => putSettings ctx r
  | .put, ["notifications", "devices"] => subscribeDevice ctx r
  | .delete, ["notifications", "devices", id] => unsubscribeDevice ctx id
  | .post, ["notifications", "test"] => testMessage ctx
  | _, _ => fail (.notFound "no such endpoint")

/-- The approval kleis sends the owner back from (`#approval=<its id>:<status>`): kleis's id is
    the decision's external id under an asker that lists approvals. Only approvals, and only such
    askers': the id of a question, or one under an agent asking questions, names nothing here.
    Should two such askers use the same id, the one changed last is the one just decided. -/
def approvalOf (ctx : AppContext) (ext : String) : ApiM ApiResponse := do
  let _ ← ctx.dbM (Db.expireDue · (← liftIO nowSeconds))
  let mut found : Option Decision := none
  for a in ctx.config.askers do
    if a.approvalOrigin.isNone then continue
    if let some d ← ctx.dbM (Db.find? · a.name ext) then
      if d.asked.kind == .approval && found.all (·.updatedAt ≤ d.updatedAt) then found := some d
  let some d := found | fail (.notFound "no such approval")
  ok (d.toOwnerJson ctx.config.publicOrigin)

def ownerRoutes (ctx : AppContext) (r : Req) : ApiM ApiResponse := do
  match r.method, r.segments with
  | _, "notifications" :: _ => notificationRoutes ctx r
  | .get, ["decisions"] =>
    let ds ← ctx.dbM (Db.waiting · (← liftIO nowSeconds))
    ok (Json.mkObj [("decisions",
      Json.arr (ds.map (·.toOwnerJson ctx.config.publicOrigin)))])
  | .get, ["decisions", id] =>
    let _ ← ctx.dbM (Db.expireDue · (← liftIO nowSeconds))
    let some d ← ctx.dbM (Db.get? · id) | fail (.notFound "no such decision")
    ok (d.toOwnerJson ctx.config.publicOrigin)
  | .post, ["decisions", id, "answer"] => answer ctx id r
  | .get, ["approvals", e] => approvalOf ctx (← externalId e)
  | .get, ["upcoming"] =>
    let now ← liftIO nowSeconds
    let ds ← ctx.dbM (Db.upcoming · now)
    ok (Json.mkObj [("upcoming", Json.arr (ds.map (·.toJson now)))])
  | .get, ["upcoming", id, "files", name] =>
    let some f ← ctx.dbM (Db.fileOf? · id name (← liftIO nowSeconds))
      | fail (.notFound "no such file")
    -- The name is letters, digits and `. _ -` (`validFileName`): nothing to quote.
    pure { file := some f, headers := [("Content-Disposition", s!"inline; filename=\"{name}\"")] }
  | _, _ => fail (.notFound "no such endpoint")

/-- Who may reach what: the owner the list, an asker its own decisions. -/
def dispatch (ctx : AppContext) (p : Principal) (r : Req) : ApiM ApiResponse := do
  match p, r.method, r.segments with
  | .owner s, .get, ["me"] => ok (Json.mkObj [("role", "owner"), ("session", s)])
  | .asker a, .get, ["me"] => ok (Json.mkObj [("role", "asker"), ("name", a.name)])
  | .owner true, .delete, ["session"] =>
    if let some token := cookieOf r.header ctx.sessionCookie then
      ctx.dbM (Db.endSession · (Crypto.sha256Hex token))
    pure { body := Json.mkObj [("signedOut", true)]
           headers := [("Set-Cookie",
             s!"{ctx.sessionCookie}={ctx.cookieAttrs "Strict"}; Max-Age=0")] }
  | .owner _, _, "asked" :: _ => fail (.forbidden "only an asker asks")
  | .owner _, _, "documents" :: _ => fail (.forbidden "only an agent pushes documents")
  | .owner _, _, "files" :: _ => fail (.forbidden "only an agent keeps reusable files")
  | .asker _, _, "decisions" :: _ => fail (.forbidden "only the owner reads the list")
  | .asker _, _, "approvals" :: _ => fail (.forbidden "only the owner reads the list")
  | .asker _, _, "upcoming" :: _ => fail (.forbidden "only the owner reads what is upcoming")
  | .asker _, _, "notifications" :: _ => fail (.forbidden "only the owner is notified")
  | .owner _, _, _ => ownerRoutes ctx r
  | .asker a, _, _ => askerRoutes ctx a r

def runApi (ctx : AppContext) (p : Principal) (r : Req) : IO ApiResponse := do
  try
    match ← (dispatch ctx p r).run with
    | .ok resp => pure resp
    | .error e => pure e.toResponse
  catch e =>
    log "http" s!"{r.method} /{"/".intercalate r.segments}: {e}"
    pure (ApiError.server "internal error").toResponse

/-! ## Wire -/

def headerValue (r : Request Body.Stream) (name : String) : Option String :=
  (Header.Name.ofString? name).bind (r.line.headers.get? ·) |>.map toString

/-- What a file other than a PDF may do when the browser shows it: nothing. It runs no script,
    loads nothing but images inline in it, and is a unique origin of its own (`sandbox`); its own
    styles stay, so that an HTML mail or an SVG looks as it should. Only krisis's page may frame
    it. -/
def sandboxedFile : String :=
  "sandbox; default-src 'none'; style-src 'unsafe-inline'; img-src data:; frame-ancestors 'self'"

/-- The headers a file of `type` is sent with: exactly the type it was checked to be, text as
    UTF-8, shown in place where the browser can, in a frame of krisis's page at most, running
    nothing of krisis's. A PDF is not sandboxed: browsers show it with a built-in viewer that a
    CSP sandbox turns off, and a phone opening a ticket is what it is for. -/
def fileHeaders (type : String) : List (String × String) :=
  [("Content-Type", if type.startsWith "text/" then type ++ "; charset=utf-8" else type),
   ("Cache-Control", "private, no-store"),
   ("X-Content-Type-Options", "nosniff"),
   ("X-Frame-Options", "SAMEORIGIN"),
   ("Content-Security-Policy",
     if type == "application/pdf" then "frame-ancestors 'self'" else sandboxedFile),
   ("Referrer-Policy", "no-referrer")]

def buildResponse (r : ApiResponse) : Async (Response Body.Full) :=
  if let some (type, bytes) := r.file then
    ((r.headers ++ fileHeaders type).foldl (fun b (k, v) => b.header! k v)
      (Response.withStatus r.status)).fromBytes bytes
  else
  (r.headers.foldl (fun b (k, v) => b.header! k v) (Response.withStatus r.status
    |>.header! "Cache-Control" "no-store"
    |>.header! "X-Content-Type-Options" "nosniff")).json r.body.compress

/-! ## Signing in -/

/-- A caller nobody knows, told where the owner signs in when there is a way. -/
def AppContext.unauthorized (ctx : AppContext) : ApiResponse :=
  let signIn := if ctx.config.oidc.isSome then [("signIn", Json.str "/login")] else []
  { status := .unauthorized
    body := Json.mkObj ([("error", Json.str "sign in, or present a token")] ++ signIn) }

/-- A redirect, with cookies to set. -/
def redirect (location : String) (cookies : List String := []) : Async (Response Body.Full) :=
  (cookies.foldl (fun b c => b.header! "Set-Cookie" c) (Response.withStatus .found
    |>.header! "Location" location
    |>.header! "Cache-Control" "no-store"
    |>.header! "Referrer-Policy" "no-referrer")).text ""

/-- A sign-in that went wrong, said in plain text with the way back. -/
def signInFailed (status : Std.Http.Status) (why : String) (cookies : List String := []) :
    Async (Response Body.Full) :=
  (cookies.foldl (fun b c => b.header! "Set-Cookie" c) <| Response.withStatus status
    |>.header! "Cache-Control" "no-store"
    |>.header! "X-Content-Type-Options" "nosniff"
    |>.header! "Content-Type" "text/plain; charset=utf-8").text
    s!"Signing in did not work: {why}\n\nTry again: /login\n"

/-- The provider's endpoints, discovered once and kept: a provider that moves them needs a
    restart. A failure is not kept, so the next sign-in tries again. -/
def AppContext.endpoints! (ctx : AppContext) (c : OidcConfig) : IO Oidc.Endpoints :=
  ctx.endpoints.atomically do
    if let some e ← get then return e
    let e ← Oidc.discover c
    set (some e)
    return e

/-- `/login`: a new sign-in, kept in this browser, and the browser sent to the provider. -/
def login (ctx : AppContext) (c : OidcConfig) (origin : String) : Async (Response Body.Full) := do
  let e ← try (ctx.endpoints! c : IO _) catch err =>
    log "oidc" s!"discovery: {err}"
    return ← signInFailed .badGateway "the identity provider cannot be reached"
  let p ← (Oidc.newLogin : IO Oidc.Login)
  redirect (Oidc.authorizeUrl c e origin p)
    [s!"{ctx.loginCookie}={p.encode}{ctx.cookieAttrs "Lax"}; Max-Age={Oidc.loginSeconds}"]

/-- An error code as OAuth spells them, and nothing else: the query is anyone's to write, and
    the page that shows it is krisis's. -/
def errorCode (e : String) : String :=
  if !e.isEmpty && e.length ≤ 64 && e.all (fun c => ('a' ≤ c && c ≤ 'z') || c == '_') then e
  else "an error"

/-- `/callback`: the provider's answer, for the sign-in this browser started. The login cookie
    goes either way; the code is good once, at the provider. -/
def callback (ctx : AppContext) (c : OidcConfig) (origin : String)
    (query : String → Option String) (header : String → Option String) :
    Async (Response Body.Full) := do
  let some p := (cookieOf header ctx.loginCookie).bind Oidc.Login.decode
    | signInFailed .badRequest "this sign-in was started in another browser, or long ago"
  -- Spent either way: every answer from here on clears the login cookie.
  let clear := [s!"{ctx.loginCookie}={ctx.cookieAttrs "Lax"}; Max-Age=0"]
  let signInFailed (status : Std.Http.Status) (why : String) := signInFailed status why clear
  if query "state" != some p.state then
    return ← signInFailed .badRequest "this answer is for another sign-in"
  if let some err := query "error" then
    return ← signInFailed .forbidden s!"the identity provider said {errorCode err}"
  let now ← (nowSeconds : IO Int)
  if let some iss := query "iss" then
    if iss != c.issuer then return ← signInFailed .badRequest "the answer is from another issuer"
  let some code := query "code" | signInFailed .badRequest "no code"
  let e ← try (ctx.endpoints! c : IO _) catch err =>
    log "oidc" s!"discovery: {err}"
    return ← signInFailed .badGateway "the identity provider cannot be reached"
  let claims ← try (Oidc.exchange c e origin code p.verifier : IO _) catch err =>
    log "oidc" s!"token: {err}"
    return ← signInFailed .badGateway "the identity provider cannot be reached"
  match claims >>= (Oidc.check c · p.nonce now) with
  | .error why =>
    log "oidc" s!"refused: {why}"
    signInFailed .forbidden why
  | .ok sub =>
    if !c.owners.contains sub then
      log "oidc" s!"refused: {sub} is not an owner"
      return ← signInFailed .forbidden
        s!"the account {sub} is not this list's owner. To make it so, add its `sub` to \
          oidc.owners."
    let token := Encoding.base64url (← (IO.getRandomBytes 32 : IO ByteArray))
    let seconds := (c.sessionHours * 3600 : Nat)
    (ctx.withDb (Db.createSession · (Crypto.sha256Hex token) sub (now + seconds)) : IO Unit)
    log "oidc" s!"{sub} signed in"
    redirect "/" [s!"{ctx.loginCookie}={ctx.cookieAttrs "Lax"}; Max-Age=0",
      s!"{ctx.sessionCookie}={token}{ctx.cookieAttrs "Strict"}; Max-Age={seconds}"]

/-- The page's files, and nothing else: any other path is the page itself. A fixed list, not
    a path joined onto a directory, so no decoded segment (`%2F`, `..`, an absolute path) can
    name another file. -/
def staticFile : List String → String
  | ["app.js"] => "app.js"
  | ["return.js"] => "return.js"
  | ["files.js"] => "files.js"
  | ["style.css"] => "style.css"
  | ["sw.js"] => "sw.js"
  | ["manifest.webmanifest"] => "manifest.webmanifest"
  | ["icon-192.png"] => "icon-192.png"
  | ["icon-512.png"] => "icon-512.png"
  | ["icon-maskable-512.png"] => "icon-maskable-512.png"
  | ["apple-touch-icon.png"] => "apple-touch-icon.png"
  | ["badge-96.png"] => "badge-96.png"
  | _ => "index.html"

def contentTypeOf (name : String) : String :=
  if name.endsWith ".html" then "text/html; charset=utf-8"
  else if name.endsWith ".js" then "text/javascript; charset=utf-8"
  else if name.endsWith ".css" then "text/css; charset=utf-8"
  else if name.endsWith ".webmanifest" then "application/manifest+json"
  else if name.endsWith ".png" then "image/png"
  else "application/octet-stream"

/-- The page loads nothing from anywhere else, runs no inline script, posts no form anywhere,
    and cannot be framed. -/
def withPageHeaders (b : Response.Builder) : Response.Builder :=
  b |>.header! "Content-Security-Policy"
      "default-src 'self'; img-src 'self' data:; style-src 'self'; base-uri 'none'; \
       form-action 'self'; frame-ancestors 'none'"
    |>.header! "X-Content-Type-Options" "nosniff"
    |>.header! "X-Frame-Options" "DENY"
    |>.header! "Referrer-Policy" "no-referrer"

def serveStatic (ctx : AppContext) (method : Method) (segs : List String) :
    Async (Response Body.Full) := do
  if method != .get && method != .head then
    return ← (Response.withStatus .methodNotAllowed).text "the page is only read"
  let name := staticFile segs
  let file := ctx.config.staticDir / name
  if !(← (file.pathExists : IO Bool)) then
    return ← Response.notFound.text "no frontend"
  let bytes ← (IO.FS.readBinFile file : IO ByteArray)
  (withPageHeaders Response.ok
    |>.header! "Content-Type" (contentTypeOf name)
    |>.header! "Cache-Control" "no-cache").fromBytes bytes

def apiError (e : ApiError) : Async (Response Body.Any) := do
  return ((← buildResponse e.toResponse : Response Body.Full) : Response Body.Any)

structure AppHandler where
  ctx : AppContext

instance : Handler AppHandler where
  ResponseBody := Body.Any
  onRequest h req := do
    let segs := (req.line.uri.path.toDecodedSegments.filter (· ≠ "")).toList
    let ctx := h.ctx
    match segs, ctx.config.oidc, ctx.config.publicOrigin with
    | ["login"], some c, some origin =>
      if req.line.method != .get then return ← apiError (.notFound "no such endpoint")
      return ((← login ctx c origin : Response Body.Full) : Response Body.Any)
    | ["callback"], some c, some origin =>
      if req.line.method != .get then return ← apiError (.notFound "no such endpoint")
      return ((← callback ctx c origin (fun k => req.line.uri.query.get k) (headerValue req) :
        Response Body.Full) : Response Body.Any)
    | "api" :: rest, _, _ =>
      -- Who it is first: nothing is read for a caller nobody knows.
      let some p ← (ctx.authenticate (headerValue req) : IO _)
        | return ((← buildResponse ctx.unauthorized : Response Body.Full) : Response Body.Any)
      -- A cookie goes with every request to this site, whoever made the page that sent it, so
      -- a change by cookie must come from the page itself.
      if p matches .owner true then
        if req.line.method != .get && req.line.method != .head &&
            headerValue req "origin" != ctx.config.publicOrigin then
          return ← apiError (.forbidden "a change by session comes from the page itself")
      let bytes ← try
          some <$> req.body.readAll (maximumSize := some (bodyLimit rest).toUInt64)
        catch _ => pure none
      let some (bytes : ByteArray) := bytes | apiError .tooLarge
      let r : Req := { method := req.line.method, segments := rest, bytes
                       body := (String.fromUTF8? bytes).getD "", header := headerValue req
                       query := fun k => req.line.uri.query.get k }
      return ((← buildResponse (← (runApi ctx p r : IO ApiResponse)) : Response Body.Full) :
        Response Body.Any)
    | _, _, _ => return ((← serveStatic ctx req.line.method segs : Response Body.Full) :
        Response Body.Any)
  onFailure _ err := do
    log "http" s!"connection error: {err}"

def serve (ctx : AppContext) : Async Server := do
  let some ip := IPv4Addr.ofString ctx.config.host
    | throw (IO.userError s!"'host' is an IPv4 address, not {ctx.config.host}")
  let addr : SocketAddress := .v4 { addr := ip, port := ctx.config.port }
  Std.Http.Server.serve addr (AppHandler.mk ctx) { maxHeaders := 128 }

end Krisis.Server
