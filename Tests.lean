import Krisis

/-!
# Tests

The transition table, validation, and the store against a fresh database: what keeps the list
true. `lake test` runs them.
-/

open Lean Krisis

structure Suite where
  failures : IO.Ref (Array String)

def Suite.check (s : Suite) (name : String) (cond : Bool) (detail : String := "") : IO Unit := do
  if cond then IO.println s!"  ok  {name}"
  else
    IO.println s!"  FAIL {name} {detail}"
    s.failures.modify (·.push name)

def Suite.eq [BEq α] [Repr α] (s : Suite) (name : String) (actual expected : α) : IO Unit :=
  s.check name (actual == expected) s!"\n    expected {repr expected}\n    actual   {repr actual}"

def question : Asked :=
  { kind := .question, title := "Restart the backup job?", options := #["yes", "no"] }

def approval : Asked :=
  { kind := .approval, title := "Merge #42"
    link := some "https://approvals.example.org/approve/00ff" }

def transitions (s : Suite) : IO Unit := do
  IO.println "transitions"
  s.eq "a question is answered" (Status.open.step .question .answer) (some .answered)
  s.eq "an approval is not answered here" (Status.open.step .approval .answer) none
  s.eq "an answered question is resolved" (Status.answered.step .question .resolve) (some .resolved)
  s.eq "an answered question is not withdrawn" (Status.answered.step .question .withdraw) none
  s.eq "an answered question does not expire" (Status.answered.step .question .expire) none
  for st in [Status.resolved, .withdrawn, .expired] do
    for e in [Event.answer, .resolve, .withdraw, .expire] do
      s.eq s!"{st.name} is final ({repr e})" (st.step .question e) none

def validation (s : Suite) : IO Unit := do
  IO.println "validation"
  s.check "a question" (question.validate matches .ok _)
  s.check "an approval" (approval.validate matches .ok _)
  s.check "an approval needs a link" ({ approval with link := none }.validate matches .error _)
  s.check "links are https"
    ({ approval with link := some "http://approvals.example.org/x" }.validate matches .error _)
  s.check "no javascript: links"
    ({ approval with link := some "javascript:alert(1)" }.validate matches .error _)
  s.check "no whitespace in links"
    ({ approval with link := some "https://a.example/ b" }.validate matches .error _)
  s.check "a title is one line" ({ question with title := "a\nb" }.validate matches .error _)
  s.check "a title is not empty" ({ question with title := "  " }.validate matches .error _)
  s.check "an approval has no options"
    ({ approval with options := #["yes"] }.validate matches .error _)
  s.check "an answer is an option" (validAnswer #["yes", "no"] "yes")
  s.check "not another one" (!validAnswer #["yes", "no"] "maybe")
  s.check "free text" (validAnswer #[] "in an hour")
  s.check "not empty" (!validAnswer #[] " ")
  s.check "external ids" (validExternalId "gate:3f-a1.b_2" && !validExternalId "a/b"
    && !validExternalId "" && !validExternalId ".." && !validExternalId ".")
  s.check "no control characters in a title"
    ({ question with title := "a\rb" }.validate matches .error _)
  s.check "no direction override in a title"
    ({ question with title := "evil‮txt.exe" }.validate matches .error _)
  s.check "no zero-width characters in an option"
    ({ question with options := #["ye​s", "no"] }.validate matches .error _)
  s.check "line breaks in a body" ({ question with body := "a\nb\tc" }.validate matches .ok _)
  s.check "no NUL in a body" ({ question with body := "a\u0000b" }.validate matches .error _)
  s.check "no duplicate options"
    ({ question with options := #["a", "a"] }.validate matches .error _)
  s.check "no negative time" ({ question with due := some (-1) }.validate matches .error _)
  s.check "no time past 2^40" ({ question with expires := some (2 ^ 64 + 100) }.validate
    matches .error _)
  s.check "a free-text answer is plain text" (!validAnswer #[] "ok‮")
  s.check "a changed due is the same content" (question.sameContent { question with due := some 5 })
  s.check "a changed title is not" (!question.sameContent { question with title := "other" })

def ticket : Pushed :=
  { kind := .ticket, title := "ICE 597 Bonn → München", starts := 10000
    note := "Coach 7, seat 45", place := "Bonn Hbf, platform 3"
    links := #[{ kind := .wallet, url := "https://pay.google.com/gp/v/save/eyJhbGciOi" }] }

def documentValidation (s : Suite) : IO Unit := do
  IO.println "documents"
  s.check "a ticket" (ticket.validate matches .ok _)
  let join : DocLink :=
    { kind := .meeting, url := "https://teams.microsoft.com/l/meetup-join/x", passcode := some "a1b2" }
  s.check "a meeting with a passcode"
    ({ ticket with kind := .meeting, links := #[join] }.validate matches .ok _)
  let link (l : DocLink) := { ticket with links := #[l] }.validate
  s.check "a passcode is a meeting's" (link
    { kind := .wallet, url := "https://pay.google.com/x", passcode := some "1" } matches .error _)
  s.check "links are https"
    (link { kind := .pdf, url := "http://example.org/t.pdf" } matches .error _)
  s.check "no javascript: wallet"
    (link { kind := .wallet, url := "javascript:alert(1)" } matches .error _)
  s.check "a title is one line" ({ ticket with title := "a\nb" }.validate matches .error _)
  s.check "a label is plain"
    (link { kind := .web, url := "https://a.example/", label := some "evil‮fdp" } matches .error _)
  s.check "it ends after it starts" ({ ticket with ends := some 9999 }.validate matches .error _)
  s.check "not for half a year" ({ ticket with ends := some (10000 + 180 * 86400) }.validate
    matches .error _)
  s.check "no negative start" ({ ticket with starts := -5 }.validate matches .error _)
  s.check "a year ahead" (ticket.validateAt (10000 - maxAhead) matches .ok _)
  s.check "not more" (ticket.validateAt (10000 - maxAhead - 1) matches .error _)
  s.check "reminders" ({ ticket with remind := #[3600, 86400] }.validate matches .ok _)
  s.check "not a year ahead" ({ ticket with remind := #[365 * 86400] }.validate matches .error _)
  s.eq "hidden at its end" ({ ticket with ends := some 20000 }.hideAt) (20000 : Int)
  s.eq "or six hours after it starts" ticket.hideAt (10000 + 6 * 3600)
  s.check "a kind" (Pushed.ofJson (Json.mkObj [("kind", "parking"), ("title", "x"),
    ("starts", (1 : Int))]) matches .error _)
  s.check "a start" (Pushed.ofJson (Json.mkObj [("kind", "ticket"), ("title", "x")])
    matches .error _)
  let pdf := "%PDF-1.7\n".toUTF8
  s.check "a PDF" (checkFile "application/pdf" pdf matches .ok _)
  s.check "HTML is not a PDF" (checkFile "application/pdf" "<html><script>".toUTF8
    matches .error _)
  s.check "no HTML at all" (checkFile "text/html" "<html>".toUTF8 matches .error _)
  s.check "a pass is a ZIP" (checkFile "application/vnd.apple.pkpass"
    (ByteArray.mk #[0x50, 0x4b, 0x03, 0x04, 0]) matches .ok _)
  s.eq "a media type" (mediaType "Application/PDF; name=x") "application/pdf"
  s.check "file names" (validFileName "ticket.pdf" && !validFileName ".htaccess" &&
    !validFileName "a/b" && !validFileName "")

def askers (s : Suite) : IO Unit := do
  IO.println "askers"
  let agent : Asker := { name := "ops", tokenHash := "" }
  let gate : Asker :=
    { name := "gate", tokenHash := "", approvalOrigin := some "https://approvals.example.org" }
  s.check "an agent asks questions" (agent.mayAsk question matches .ok _)
  s.check "an agent does not list approvals" (agent.mayAsk approval matches .error _)
  s.check "the gate lists approvals under its origin" (gate.mayAsk approval matches .ok _)
  s.check "not elsewhere" (gate.mayAsk { approval with link := some "https://evil.example/x" }
    matches .error _)
  s.check "not on a lookalike host" (gate.mayAsk
    { approval with link := some "https://approvals.example.org.evil.example/x" } matches .error _)

def config (s : Suite) : IO Unit := do
  IO.println "config"
  let h1 := Crypto.sha256Hex "one"
  let h2 := Crypto.sha256Hex "two"
  let parse (text : String) := Json.parse text >>= Config.ofJson
  s.check "a config" (parse s!"\{\"ownerTokenHash\": \"{h1}\", \"askers\": [\{\"name\": \"ops\",
    \"tokenHash\": \"{h2}\"}, \{\"name\": \"gate\", \"tokenHash\": \"{Crypto.sha256Hex "k"}\",
    \"approvalOrigin\": \"https://approvals.example.org\"}]}" matches .ok _)
  s.check "the owner's token is not an asker's" (parse s!"\{\"ownerTokenHash\": \"{h1}\",
    \"askers\": [\{\"name\": \"ops\", \"tokenHash\": \"{h1}\"}]}" matches .error _)
  s.check "an origin has no path" (parse s!"\{\"ownerTokenHash\": \"{h1}\", \"askers\":
    [\{\"name\": \"k\", \"tokenHash\": \"{h2}\", \"approvalOrigin\": \"https://a.example/x\"}]}"
    matches .error _)
  s.check "a hash is a hash" (parse "{\"ownerTokenHash\": \"secret\"}" matches .error _)
  s.eq "SHA-256 of abc" (Crypto.sha256Hex "abc")
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

def page (s : Suite) : IO Unit := do
  IO.println "page"
  s.eq "the script" (Server.staticFile ["app.js"]) "app.js"
  s.eq "the style" (Server.staticFile ["style.css"]) "style.css"
  s.eq "the root" (Server.staticFile []) "index.html"
  s.eq "an absolute path is the page" (Server.staticFile ["/etc/hostname"]) "index.html"
  s.eq "a climb is the page" (Server.staticFile ["..", "config.json"]) "index.html"
  s.eq "the database is the page" (Server.staticFile ["krisis.db"]) "index.html"

def signIn (s : Suite) : IO Unit := do
  IO.println "signing in"
  let b64 (t : String) := Encoding.base64url t.toUTF8
  s.eq "base64url, RFC 4648" [b64 "f", b64 "fo", b64 "foo", b64 "foob", b64 "fooba", b64 "foobar"]
    ["Zg", "Zm8", "Zm9v", "Zm9vYg", "Zm9vYmE", "Zm9vYmFy"]
  s.eq "the URL alphabet" (Encoding.base64url (ByteArray.mk #[0xfb, 0xff])) "-_8"
  s.check "and back"
    ((Encoding.unbase64url "Zm9vYmE").map (String.fromUTF8? ·) == some (some "fooba"))
  s.check "not the standard alphabet" (Encoding.unbase64url "+/8").isNone
  s.check "no bits left over" (Encoding.unbase64url "Zh").isNone
  s.eq "PKCE S256, RFC 7636 appendix B"
    (Oidc.challengeOf "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
  s.eq "percent-encoding" (Encoding.percentEncode "a b&c=d/é~") "a%20b%26c%3Dd%2F%C3%A9~"

  let h1 := Crypto.sha256Hex "one"
  let parse (text : String) := Json.parse text >>= Config.ofJson
  let oidc := "\"oidc\": {\"issuer\": \"https://id.example.org\", \"clientId\": \"krisis\",
    \"owners\": [\"abc\"]}"
  s.check "sign-in alone" (parse s!"\{\"publicOrigin\": \"https://k.example.org\", {oidc}}"
    matches .ok _)
  s.check "sign-in needs the page's origin" (parse s!"\{{oidc}}" matches .error _)
  s.check "an origin is an origin"
    (parse s!"\{\"publicOrigin\": \"https://k.example.org/x\", {oidc}}" matches .error _)
  s.check "the owner needs a way in" (parse "{\"askers\": []}" matches .error _)
  s.check "a token alone still does" (parse s!"\{\"ownerTokenHash\": \"{h1}\"}" matches .ok _)
  s.check "no owners, no sign-in" (parse "{\"publicOrigin\": \"https://k.example.org\",
    \"oidc\": {\"issuer\": \"https://id.example.org\", \"clientId\": \"k\", \"owners\": []}}"
    matches .error _)
  s.check "an issuer over plain http elsewhere" (parse
    "{\"publicOrigin\": \"https://k.example.org\",
    \"oidc\": {\"issuer\": \"http://id.example.org\", \"clientId\": \"k\", \"owners\": [\"a\"]}}"
    matches .error _)

  let c : OidcConfig := { issuer := "https://id.example.org", clientId := "krisis",
                          owners := #["abc"] }
  let claims (extra : List (String × Json)) : Json :=
    let base : List (String × Json) := [("iss", "https://id.example.org"), ("aud", "krisis"),
      ("exp", (2000 : Int)), ("nonce", "n1"), ("sub", "abc")]
    Json.mkObj (base.filter (fun (k, _) => !extra.any (·.1 == k)) ++ extra)
  s.check "an ID token for this sign-in"
    ((Oidc.check c (claims []) "n1" 1000).toOption == some "abc")
  s.check "another issuer" (Oidc.check c (claims [("iss", "https://evil.example")]) "n1" 1000
    matches .error _)
  s.check "another client" (Oidc.check c (claims [("aud", "other")]) "n1" 1000 matches .error _)
  s.check "this client among others, named as azp" ((Oidc.check c
    (claims [("aud", toJson #["other", "krisis"]), ("azp", "krisis")]) "n1" 1000).toOption ==
    some "abc")
  s.check "among others, without azp" (Oidc.check c
    (claims [("aud", toJson #["other", "krisis"])]) "n1" 1000 matches .error _)
  s.check "expired" (Oidc.check c (claims []) "n1" 2000 matches .error _)
  s.check "another sign-in's" (Oidc.check c (claims []) "n2" 1000 matches .error _)
  s.check "no nonce" (Oidc.check c (Json.mkObj [("iss", "https://id.example.org"),
    ("aud", "krisis"), ("exp", (2000 : Int)), ("sub", "abc")]) "n1" 1000 matches .error _)
  let jwt := "eyJhbGciOiJub25lIn0." ++ Encoding.base64url (claims []).compress.toUTF8 ++ ".sig"
  s.check "a JWT's claims" ((Oidc.claimsOf jwt).toOption.map (·.compress) ==
    some (claims []).compress)
  s.check "not a JWT" (Oidc.claimsOf "abc" matches .error _)

  let doc (iss auth : String) : Json := Json.mkObj [("issuer", iss),
    ("authorization_endpoint", auth), ("token_endpoint", "https://id.example.org/token")]
  s.check "discovery" (Oidc.endpointsOf c (doc "https://id.example.org"
    "https://id.example.org/authorize") matches .ok _)
  s.check "discovery of another issuer" (Oidc.endpointsOf c (doc "https://evil.example"
    "https://id.example.org/authorize") matches .error _)
  s.check "an endpoint over http" (Oidc.endpointsOf c (doc "https://id.example.org"
    "http://id.example.org/authorize") matches .error _)
  let e : Oidc.Endpoints :=
    { authorization := "https://id.example.org/authorize", token := "" }
  let p : Oidc.Login := { state := "s", nonce := "n", verifier := "v" }
  let url := Oidc.authorizeUrl c e "https://k.example.org" p
  let expected := "https://id.example.org/authorize?response_type=code&client_id=krisis" ++
    "&redirect_uri=https%3A%2F%2Fk.example.org%2Fcallback&scope=openid&state=s&nonce=n" ++
    "&code_challenge=" ++ Oidc.challengeOf "v" ++ "&code_challenge_method=S256"
  s.eq "the authorize URL" url expected

  s.check "https" (secureUrl "https://id.example.org/token")
  s.check "loopback with a port" (secureUrl "http://127.0.0.1:8080/token" &&
    secureUrl "http://localhost:1")
  s.check "not plain http elsewhere" !(secureUrl "http://id.example.org/token")
  s.check "no user part" !(secureUrl "http://localhost:1@evil.example/token" ||
    secureUrl "http://127.0.0.1:80@evil.example/" || secureUrl "https://a@id.example.org/")
  s.check "no other host after loopback" !(secureUrl "http://127.0.0.1.evil.example:1/" ||
    secureUrl "http://localhost:1evil/")

  let l : Oidc.Login := { state := Encoding.base64url (ByteArray.mk (Array.replicate 32 1))
                          nonce := Encoding.base64url (ByteArray.mk (Array.replicate 32 2))
                          verifier := Encoding.base64url (ByteArray.mk (Array.replicate 32 3)) }
  s.check "the login cookie, and back" (Oidc.Login.decode l.encode == some l)
  s.check "not a login cookie" ((Oidc.Login.decode "a.b.c").isNone &&
    (Oidc.Login.decode (l.encode ++ ".x")).isNone)

  let strict : OidcConfig := { c with acr := #["phr", "phrh"] }
  s.check "a level asked for" ((Oidc.check strict (claims [("acr", "phr")]) "n1" 1000).toOption ==
    some "abc")
  s.check "a weaker level" (Oidc.check strict (claims [("acr", "mfa")]) "n1" 1000
    matches .error _)
  s.check "no level said" (Oidc.check strict (claims []) "n1" 1000 matches .error _)
  let strictUrl := Oidc.authorizeUrl strict e "https://k.example.org" p
  s.check "levels are asked for" ((strictUrl.splitOn "&acr_values=phr%20phrh").length == 2)

  s.eq "an error code" (Server.errorCode "access_denied") "access_denied"
  s.eq "not a message" (Server.errorCode "Call +1 555 0100") "an error"

  let headers (cookie : String) : String → Option String := fun k =>
    if k == "cookie" then some cookie else none
  s.eq "a cookie" (Server.cookieOf (headers "a=1; krisis_session=x=y; b=2") "krisis_session")
    (some "x=y")
  s.eq "the first of two" (Server.cookieOf (headers "k=1; k=2") "k") (some "1")
  s.eq "a cookie whose name ends another's" (Server.cookieOf (headers "xkrisis_session=1")
    "krisis_session") none

/-- Ask, and expect it to be taken. -/
def askOk (db : Db.Conn) (source ext : String) (a : Asked) (now : Int) : IO Decision := do
  match ← Db.ask db source ext a now with
  | .ok d => pure d
  | .otherKind _ => throw (IO.userError s!"{ext}: asked as the other kind")
  | .full => throw (IO.userError s!"{ext}: full")

def store (s : Suite) : IO Unit := do
  IO.println "store"
  let dir := ((← IO.getEnv "TMPDIR").filter (!·.isEmpty)).getD "/tmp"
  let path : System.FilePath := dir / s!"krisis-test-{← randomId}.db"
  let db ← Db.connect path
  try
    let d ← askOk db "ops" "q1" question 100
    s.eq "asked: open, revision 1" (d.status, d.revision) (.open, 1)
    let d' ← askOk db "ops" "q1" question 101
    s.eq "asked again unchanged: same decision" (d'.id, d'.revision) (d.id, 1)
    let moved ← askOk db "ops" "q1" { question with due := some 500 } 101
    s.eq "asked again with another due: same revision"
      (moved.revision, moved.asked.due) (1, some 500)
    let changed := { question with title := "Restart the backup job now?" }
    let d2 ← askOk db "ops" "q1" changed 102
    s.eq "asked again changed: revision 2" (d2.id, d2.revision) (d.id, 2)
    match ← Db.ask db "ops" "q1" approval 102 with
    | .otherKind k => s.eq "asked again as the other kind: refused, unchanged" k.revision 2
    | _ => s.check "asked again as the other kind: refused, unchanged" false
    let other ← askOk db "pm" "q1" question 103
    s.check "another asker's q1 is another decision" (other.id != d.id)
    match ← Db.apply db d.id .answer 104 (some "yes") (some 1) with
    | .conflict _ _ => s.check "an answer to revision 1 is refused at revision 2" true
    | _ => s.check "an answer to revision 1 is refused at revision 2" false
    match ← Db.apply db d.id .answer 105 (some "yes") (some 2) with
    | .ok a => s.eq "answered" (a.status, a.answer) (.answered, some "yes")
    | _ => s.check "answered" false
    let w ← Db.waiting db 106
    s.check "an answered question is off the list" (!w.any (·.id == d.id))
    let again ← askOk db "ops" "q1" question 107
    s.eq "asking again does not reopen it" again.status .answered
    match ← Db.apply db d.id .withdraw 108 with
    | .conflict _ _ => s.check "an answered question cannot be withdrawn" true
    | _ => s.check "an answered question cannot be withdrawn" false
    match ← Db.apply db d.id .resolve 109 with
    | .ok r => s.eq "the asker picks the answer up" (r.status, r.answer) (.resolved, some "yes")
    | _ => s.check "the asker picks the answer up" false
    -- Reconciliation: an asker's open set closes what it no longer lists.
    let a1 ← askOk db "gate" "a1" approval 110
    let a2 ← askOk db "gate" "a2" approval 110
    let closed ← Db.reconcile db "gate" #["a2"] 111
    s.eq "reconcile closes what is not listed" closed #[a1.id]
    let w ← Db.waiting db 112
    s.check "a2 still waits, a1 does not" (w.any (·.id == a2.id) && !w.any (·.id == a1.id))
    s.check "reconcile touches no other asker" (w.any (·.id == other.id))
    -- Expiry.
    let e ← askOk db "ops" "soon" { question with expires := some 200 } 113
    s.check "waiting before it expires" ((← Db.waiting db 199).any (·.id == e.id))
    s.check "gone once it has" (!(← Db.waiting db 200).any (·.id == e.id))
    s.eq "and expired" ((← Db.get? db e.id).map (·.status)) (some .expired)
    -- Expiry where nothing read the list first: no write acts on an expired decision.
    let x1 ← askOk db "ops" "x1" { question with expires := some 300 } 120
    let x1' ← askOk db "ops" "x1" { question with expires := some 9000 } 301
    s.eq "asking again after expiry does not reopen" (x1'.id, x1'.status) (x1.id, .expired)
    let x2 ← askOk db "ops" "x2" { question with expires := some 300 } 120
    match ← Db.apply db x2.id .answer 301 (some "yes") (some 1) with
    | .conflict c _ => s.eq "an expired question is not answered" c.status .expired
    | _ => s.check "an expired question is not answered" false
    let x3 ← askOk db "ops" "x3" { question with expires := some 300 } 120
    match ← Db.apply db x3.id .withdraw 301 with
    | .conflict c _ => s.eq "nor withdrawn" c.status .expired
    | _ => s.check "nor withdrawn" false
    -- Order: due first, then oldest.
    let x ← askOk db "ops" "late" { question with due := some 900 } 302
    let y ← askOk db "ops" "early" { question with due := some 300 } 303
    let ids := (← Db.waiting db 304).map (·.id)
    s.check "soonest due first" (ids.toList.take 2 == [y.id, x.id])
    -- At most `maxOpenPerSource` open per asker.
    let mut full := false
    for i in [0:Db.maxOpenPerSource + 1] do
      if let .full ← Db.ask db "flood" s!"f{i}" question 305 then full := true
    s.check s!"the {Db.maxOpenPerSource + 1}st is refused" full
    s.eq s!"{Db.maxOpenPerSource} wait" ((← Db.waiting db 306).filter (·.source == "flood")).size
      Db.maxOpenPerSource
    -- Sessions.
    Db.createSession db "h1" "abc" 400
    s.eq "a session, and whose" (← Db.sessionOwner? db "h1" 399) (some "abc")
    s.eq "not another" (← Db.sessionOwner? db "h2" 399) none
    s.eq "until it ends" (← Db.sessionOwner? db "h1" 400) none
    Db.createSession db "h3" "abc" 500
    Db.endSession db "h3"
    s.eq "or is signed out" (← Db.sessionOwner? db "h3" 401) none
  finally
    for suffix in ["", "-shm", "-wal"] do
      try IO.FS.removeFile s!"{path}{suffix}" catch _ => pure ()

/-- Push, and expect it to be taken. -/
def pushOk (db : Db.Conn) (source ext : String) (p : Pushed) (now : Int) : IO Document := do
  match ← Db.push db source ext p now with
  | .ok d => pure d
  | .withdrawn _ => throw (IO.userError s!"{ext}: withdrawn")
  | .full => throw (IO.userError s!"{ext}: full")
  | .past => throw (IO.userError s!"{ext}: past")

/-- A fresh database for `act`, removed afterwards. -/
def withTempDb (act : Db.Conn → IO Unit) : IO Unit := do
  let dir := ((← IO.getEnv "TMPDIR").filter (!·.isEmpty)).getD "/tmp"
  let path : System.FilePath := dir / s!"krisis-test-{← randomId}.db"
  let db ← Db.connect path
  try act db
  finally
    for suffix in ["", "-shm", "-wal"] do
      try IO.FS.removeFile s!"{path}{suffix}" catch _ => pure ()

def documentStore (s : Suite) : IO Unit := do
  IO.println "documents, stored"
  withTempDb fun db => do
    let t ← pushOk db "travel" "t1" { ticket with starts := 1000 } 100
    let up (now : Int) := do return (← Db.upcoming db now).map (·.id)
    s.check "upcoming before it starts" ((← up 500).contains t.id)
    s.check "and while it is on" ((← up (1000 + graceSeconds - 1)).contains t.id)
    s.check "not after the grace period" (!(← up (1000 + graceSeconds)).contains t.id)
    let m ← pushOk db "travel" "m1"
      { ticket with kind := .meeting, starts := 2000, ends := some 900000 } 100
    s.check "with an end, until it" ((← up 899999).contains m.id && !(← up 900000).contains m.id)
    let later ← pushOk db "travel" "later" { ticket with starts := 800 } 100
    s.eq "soonest first" ((← up 500).toList.take 3) [later.id, t.id, m.id]
    let moved ← pushOk db "travel" "t1" { ticket with starts := 50000 } 30000
    s.eq "a changed ticket: the same document, the next revision" (moved.id, moved.revision)
      (t.id, 2)
    s.check "on the list again at its new time" ((← up 30000).contains t.id)
    let same ← pushOk db "travel" "t1" { ticket with starts := 50000 } 30001
    s.eq "pushed again unchanged: the same revision" same.revision 2
    let other ← pushOk db "mail" "t1" ticket 100
    s.check "another agent's t1 is another document" (other.id != t.id)
    s.eq "an agent lists its own" ((← Db.docsOfSource db "mail").map (·.id)) #[other.id]
    let pdf := "%PDF-1.7\n".toUTF8
    match ← Db.putFile db "travel" "t1" "ticket.pdf" "application/pdf" pdf 30002 with
    | .ok d => s.eq "a file" (d.files.map (·.name), d.revision) (#["ticket.pdf"], 3)
    | _ => s.check "a file" false
    s.check "the owner opens it"
      ((← Db.fileOf? db t.id "ticket.pdf").map (·.2.toList) == some pdf.toList)
    s.check "another agent cannot add to it"
      ((← Db.putFile db "mail" "m1" "x.pdf" "application/pdf" pdf 30002) matches .notFound)
    for i in [0:maxFiles - 1] do
      let _ ← Db.putFile db "travel" "t1" s!"p{i}.pdf" "application/pdf" pdf 30003
    s.check s!"at most {maxFiles} files"
      ((← Db.putFile db "travel" "t1" "one-more.pdf" "application/pdf" pdf 30004)
        matches .conflict _ _)
    s.check "replacing one is fine"
      ((← Db.putFile db "travel" "t1" "p0.pdf" "application/pdf" pdf 30004) matches .ok _)
    match ← Db.withdrawDoc db "travel" "t1" 30005 with
    | .ok d => s.eq "withdrawn, its files gone" (d.status, d.files.size) (.withdrawn, 0)
    | _ => s.check "withdrawn, its files gone" false
    s.check "off the list" (!(← up 30006).contains t.id)
    s.check "its file too" (← Db.fileOf? db t.id "ticket.pdf").isNone
    s.check "pushing it again does not bring it back"
      ((← Db.push db "travel" "t1" ticket 30007) matches .withdrawn _)
    s.check "nor does withdrawing it twice"
      ((← Db.withdrawDoc db "travel" "t1" 30007) matches .conflict _ _)
    -- The files of a past document go a while after it is off the list.
    let past ← pushOk db "travel" "past" { ticket with starts := 1000 } 100
    let _ ← Db.putFile db "travel" "past" "a.pdf" "application/pdf" pdf 100
    let _ ← Db.upcoming db (past.pushed.hideAt + Db.keepFilesSeconds - 1)
    s.check "kept for a while" (← Db.fileOf? db past.id "a.pdf").isSome
    let _ ← Db.upcoming db (past.pushed.hideAt + Db.keepFilesSeconds)
    s.check "then gone" (← Db.fileOf? db past.id "a.pdf").isNone
    s.check "no file for a past one"
      ((← Db.putFile db "travel" "past" "b.pdf" "application/pdf" pdf past.pushed.hideAt)
        matches .conflict _ _)
    s.check "a new one already past is refused"
      ((← Db.push db "travel" "gone" { ticket with starts := 1000 } (1000 + graceSeconds))
        matches .past)
    s.check "an old one moved into the past is fine"
      ((← Db.push db "travel" "later" { ticket with starts := 900 } (900 + graceSeconds))
        matches .ok _)
    let mut full := false
    for i in [0:Db.maxShownPerSource + 1] do
      if let .full ← Db.push db "flood" s!"f{i}" ticket 100 then full := true
    s.check s!"at most {Db.maxShownPerSource} on the list per agent" full
    -- Moved into the past and back, one does not get round the limit.
    let _ ← Db.push db "flood" "f0" { ticket with starts := 0, ends := some 50 } 100
    s.check "a free place" ((← Db.push db "flood" "new" ticket 100) matches .ok _)
    s.check "so the past one cannot come back"
      ((← Db.push db "flood" "f0" ticket 100) matches .full)
    -- Files count against the agent's bytes, all its documents together.
    let _ ← pushOk db "files" "a" ticket 100
    let _ ← pushOk db "files" "b" ticket 100
    let put (ext name : String) := Db.putFile db "files" ext name "application/pdf" pdf 100
      (maxBytes := 2 * pdf.size)
    s.check "within the bytes" ((← put "a" "1.pdf") matches .ok _)
    s.check "on another document" ((← put "b" "1.pdf") matches .ok _)
    s.check "replacing one takes no more" ((← put "a" "1.pdf") matches .ok _)
    s.check "but no more than the bytes" ((← put "b" "2.pdf") matches .full)
    -- A past document's files stop counting once purged, without the owner looking.
    let old ← pushOk db "files" "a" { ticket with starts := 0, ends := some 50 } 100
    let later := 50 + Db.keepFilesSeconds
    let _ ← pushOk db "files" "c" { ticket with starts := later + 1000 } later
    s.check "its files are purged on the next upload"
      ((← Db.putFile db "files" "c" "1.pdf" "application/pdf" pdf later
        (maxBytes := 2 * pdf.size)) matches .ok _)
    s.check "and are gone" (← Db.fileOf? db old.id "1.pdf").isNone

instance : Repr Json := ⟨fun j _ => j.compress⟩

def statusOf (r : Server.ApiResponse) : Nat := r.status.toCode.toNat

/-- The document API end to end, short of the socket: routing, who may do what, the JSON. -/
def documentApi (s : Suite) : IO Unit := do
  IO.println "documents, by the API"
  withTempDb fun conn => do
    let config : Config :=
      { ownerTokenHash := some (Crypto.sha256Hex "owner")
        askers := #[{ name := "travel", tokenHash := Crypto.sha256Hex "t" },
                    { name := "mail", tokenHash := Crypto.sha256Hex "m" }] }
    let ctx : Server.AppContext := { config, db := ← Std.Mutex.new conn
                                     endpoints := ← Std.Mutex.new none }
    let travel := Server.Principal.asker config.askers[0]!
    let mail := Server.Principal.asker config.askers[1]!
    let owner := Server.Principal.owner false
    let call (p : Server.Principal) (method : Std.Http.Method) (path : String)
        (body : String := "") (bytes : ByteArray := .empty) (type : String := "") :=
      Server.runApi ctx p { method, segments := (path.splitOn "/").filter (!·.isEmpty), body
                            bytes, header := fun k => if k == "content-type" then some type else none }
    let json (r : Server.ApiResponse) (k : String) : Json := (r.body.getObjVal? k).toOption.getD .null
    let now ← nowSeconds
    let body := (Json.mkObj [("kind", "ticket"), ("title", "ICE 597 Bonn → München"),
      ("starts", toJson (now + 3600)), ("ends", toJson (now + 7 * 3600)), ("note", "Coach 7, seat 45"),
      ("origin", "mail:<abc@db.de>"), ("remind", toJson #[3600]),
      ("links", Json.arr #[Json.mkObj [("kind", "wallet"),
        ("url", "https://pay.google.com/gp/v/save/eyJhbGciOi")]])]).compress
    let r ← call travel .put "documents/trip-1" body
    s.eq "pushed" (statusOf r, json r "revision", json r "shown") (200, (1 : Nat), true)
    let id := (json r "id").getStr?.toOption.getD ""
    let pdf := "%PDF-1.7\n% a ticket\n".toUTF8
    let r ← call travel .put "documents/trip-1/files/ticket.pdf" (bytes := pdf)
      (type := "application/pdf")
    s.eq "its PDF" (statusOf r, (json r "files").getArrVal? 0 |>.toOption |>.map
      (·.getObjValD "url")) (200, some (Json.str s!"/api/upcoming/{id}/files/ticket.pdf"))
    let r ← call travel .put "documents/trip-1/files/page.pdf" (bytes := "<html>".toUTF8)
      (type := "application/pdf")
    s.eq "not a PDF" (statusOf r) 400
    let r ← call travel .put "documents/trip-1/files/page.html" (bytes := "<html>".toUTF8)
      (type := "text/html")
    s.eq "nor HTML" (statusOf r) 400
    let r ← call travel .put "documents/trip-1/files/..pdf" (bytes := pdf)
      (type := "application/pdf")
    s.eq "nor a dotted name" (statusOf r) 400
    let r ← call travel .put "documents/trip-2" "{\"kind\": \"ticket\", \"title\": \"x\"}"
    s.eq "a start is needed" (statusOf r) 400

    let r ← call owner .get "upcoming"
    let up := (json r "upcoming").getArr?.toOption.getD #[]
    s.eq "the owner sees it" (statusOf r, up.map (·.getObjValD "id")) (200, #[Json.str id])
    s.eq "with its wallet link" ((up[0]!.getObjValD "links").getArrVal? 0 |>.toOption |>.map
      (·.getObjValD "url")) (some (Json.str "https://pay.google.com/gp/v/save/eyJhbGciOi"))
    let r ← call owner .get s!"upcoming/{id}/files/ticket.pdf"
    s.eq "and opens the PDF" (statusOf r, r.file.map (·.1), r.file.map (·.2.toList))
      (200, some "application/pdf", some pdf.toList)
    s.eq "by its name" r.headers [("Content-Disposition", "inline; filename=\"ticket.pdf\"")]
    s.eq "a PDF opens in the browser's viewer, which a CSP sandbox turns off"
      (Server.fileHeaders "application/pdf")
      [("Content-Type", "application/pdf"), ("Cache-Control", "private, no-store"),
       ("X-Content-Type-Options", "nosniff"), ("X-Frame-Options", "DENY"),
       ("Referrer-Policy", "no-referrer")]
    s.eq "any other file is sandboxed" (Server.fileHeaders "image/png")
      [("Content-Type", "image/png"), ("Cache-Control", "private, no-store"),
       ("X-Content-Type-Options", "nosniff"), ("X-Frame-Options", "DENY"),
       ("Content-Security-Policy", "sandbox; default-src 'none'"),
       ("Referrer-Policy", "no-referrer")]
    s.eq "no other file" (statusOf (← call owner .get s!"upcoming/{id}/files/other.pdf")) 404

    -- Agents do not see or touch each other's.
    s.eq "another agent cannot read it" (statusOf (← call mail .get "documents/trip-1")) 404
    s.eq "nor withdraw it" (statusOf (← call mail .delete "documents/trip-1")) 404
    s.eq "nor add a file" (statusOf (← call mail .put "documents/trip-1/files/x.pdf"
      (bytes := pdf) (type := "application/pdf"))) 404
    s.eq "nor remove one" (statusOf (← call mail .delete "documents/trip-1/files/ticket.pdf")) 404
    let r ← call mail .get "documents"
    s.eq "nor list it" (statusOf r, json r "documents") (200, Json.arr #[])
    let r ← call mail .put "documents/trip-1" body
    s.check "its own trip-1 is another document" (statusOf r == 200 && json r "id" != Json.str id)
    s.eq "an agent does not read what is upcoming" (statusOf (← call travel .get "upcoming")) 403
    s.eq "nor a file" (statusOf (← call travel .get s!"upcoming/{id}/files/ticket.pdf")) 403
    s.eq "the owner does not push" (statusOf (← call owner .put "documents/x" body)) 403

    -- Updated, listed, withdrawn.
    let changed := body.replace "seat 45" "seat 61"
    let r ← call travel .put "documents/trip-1" changed
    s.eq "updated: the same, the next revision" (json r "id", json r "revision", json r "note")
      (Json.str id, (3 : Nat), Json.str "Coach 7, seat 61")
    let r ← call travel .get "documents"
    s.eq "listed" ((json r "documents").getArr?.toOption.map (·.map (·.getObjValD "id")))
      (some #[Json.str id])
    let r ← call travel .delete "documents/trip-1"
    s.eq "withdrawn" (statusOf r, json r "status", json r "shown")
      (200, Json.str "withdrawn", Json.bool false)
    let r ← call owner .get "upcoming"
    s.check "gone from the owner's list" (!((json r "upcoming").getArr?.toOption.getD #[]).any
      (·.getObjValD "id" == Json.str id))
    s.eq "its PDF too" (statusOf (← call owner .get s!"upcoming/{id}/files/ticket.pdf")) 404
    s.eq "pushed again: refused" (statusOf (← call travel .put "documents/trip-1" changed)) 409
    let r ← call travel .get "documents/trip-1"
    s.eq "and still withdrawn" (statusOf r, json r "status") (200, Json.str "withdrawn")

    -- One already past is not taken; one moved into the past is not shown.
    let call' (starts : Int) := (Json.mkObj [("kind", "meeting"), ("title", "A call"),
      ("starts", toJson starts)]).compress
    s.eq "past: refused" (statusOf (← call travel .put "documents/past" (call' (now - 86400)))) 400
    s.eq "nor years ahead"
      (statusOf (← call travel .put "documents/far" (call' (now + 2 * 365 * 86400)))) 400
    let r ← call travel .put "documents/call" (call' (now + 3600))
    let callId := json r "id"
    s.eq "a call" (statusOf r, json r "shown") (200, Json.bool true)
    let r ← call travel .put "documents/call" (call' (now - 86400))
    s.eq "moved into the past: taken, not shown" (statusOf r, json r "id", json r "shown")
      (200, callId, Json.bool false)
    let r ← call owner .get "upcoming"
    s.check "not upcoming" (!((json r "upcoming").getArr?.toOption.getD #[]).any
      (·.getObjValD "id" == callId))
    s.eq "no file for it" (statusOf (← call travel .put "documents/call/files/a.pdf" (bytes := pdf)
      (type := "application/pdf"))) 409

def main : IO UInt32 := do
  let s : Suite := { failures := ← IO.mkRef #[] }
  transitions s
  validation s
  askers s
  config s
  page s
  signIn s
  store s
  documentValidation s
  documentStore s
  documentApi s
  let failures ← s.failures.get
  if failures.isEmpty then
    IO.println "all passed"
    return 0
  IO.println s!"{failures.size} failed"
  return 1
