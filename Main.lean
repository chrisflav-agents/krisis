import Krisis

open Krisis Std.Async

def usage : String := "usage: krisis [serve | new-token | new-vapid-key] [--config PATH]

  serve          run the server (default)
  new-token      print a new token, and the hash that goes in the configuration
  new-vapid-key  print a new key for push messages: the private key goes in push.vapidKeyFile"

def flag (args : List String) (name : String) : Option String :=
  match args.dropWhile (· != name) with
  | _ :: v :: _ => some v
  | _ => none

def loadConfig (args : List String) : IO Config := do
  let path := (flag args "--config").getD "config.json"
  try Config.load path catch e =>
    IO.eprintln s!"configuration error: {e}"
    IO.Process.exit 1

def serve (config : Config) : IO Unit := do
  let db ← Db.connect config.dbPath
  let push ← config.push.mapM fun c => do
    try PushOut.Sender.load c catch e =>
      IO.eprintln s!"configuration error: push: {e}"
      IO.Process.exit 1
  let ctx : Server.AppContext := { config, db := ← Std.Mutex.new db
                                   endpoints := ← Std.Mutex.new none, push }
  let _ ← IO.asTask (Notifier.run ctx.db push) .dedicated
  if push.isNone then log "main" "push messages are not configured: no notifications"
  let signIn := match config.oidc with
    | some c => s!", sign-in through {c.issuer}"
    | none => ""
  log "main" s!"listening on {config.host}:{config.port}, {config.askers.size} asker(s){signIn}"
  if let some o := config.publicOrigin then
    if !o.startsWith "https://" then
      log "main" s!"{o} is plain http: the cookies go without `Secure`; for trying out only"
  Async.block do
    let server ← Server.serve ctx
    server.waitShutdown

def main (args : List String) : IO UInt32 := do
  match args.filter (!·.startsWith "-") |>.filter (fun a => flag args "--config" != some a) with
  | [] | ["serve"] => serve (← loadConfig args); return 0
  | ["new-token"] =>
    let token := "krs_" ++ hexOf (← IO.getRandomBytes 32)
    IO.println s!"token      {token}"
    IO.println s!"tokenHash  {Crypto.sha256Hex token}"
    return 0
  | ["new-vapid-key"] =>
    let d ← P256.newPrivate
    let some pub := P256.publicKey d | return 1
    IO.println s!"private  {Encoding.base64url (P256.toBytes d)}"
    IO.println s!"public   {Encoding.base64url (P256.encodePoint pub)}"
    return 0
  | _ => IO.eprintln usage; return 2
