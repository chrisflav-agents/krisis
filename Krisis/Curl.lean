/-!
# Outbound HTTPS

`Std.Http` is a server only and Lean has no TLS, so the few requests krisis makes -- to its
identity provider, and push messages to the push services (`Krisis.PushOut`) -- go through the
`curl` binary. The body is written to curl's standard input as a config file (`--config -`),
never to its arguments, so a client secret or an authorization code does not show up in `ps`;
a binary body goes through a temporary file the config names.
-/

namespace Krisis.Curl

structure Response where
  status : Nat
  body : String

/-- A string in curl's config syntax: double-quoted, with backslash escapes. -/
def configQuote (s : String) : String :=
  let esc (c : Char) : String := match c with
    | '\\' => "\\\\" | '"' => "\\\"" | '\n' => "\\n" | '\r' => "\\r" | '\t' => "\\t"
    | c => c.toString
  "\"" ++ String.join (s.toList.map esc) ++ "\""

/-- The host part of a URL, for a log: a push endpoint's path is the device's secret. -/
def hostOf (url : String) : String :=
  let rest := match url.splitOn "://" with
    | [_, r] => r
    | _ => url
  (rest.takeWhile (fun c => c != '/' && c != '?' && c != '#')).toString

/-- One request, redirects not followed. The caller checks that the URL is `https`. `proxy`
    and `caFile` are curl's `--proxy` and `--cacert`; without a proxy, curl still takes one from
    `https_proxy` in its environment. -/
def request (method url : String) (headers : List (String × String) := [])
    (body : Option String := none) (timeoutSeconds : Nat := 20)
    (bytes : Option ByteArray := none) (proxy : Option String := none)
    (caFile : Option String := none) : IO Response := do
  let file ← bytes.mapM fun b => do
    let (h, path) ← IO.FS.createTempFile
    h.write b
    h.flush
    pure path
  try
    let config :=
      String.join (headers.map fun (k, v) => s!"header = {configQuote s!"{k}: {v}"}\n")
      ++ (body.map fun b => s!"data-binary = {configQuote b}\n").getD ""
      ++ (file.map fun f => s!"data-binary = {configQuote s!"@{f}"}\n").getD ""
      ++ (proxy.map fun p => s!"proxy = {configQuote p}\n").getD ""
      ++ (caFile.map fun c => s!"cacert = {configQuote c}\n").getD ""
    run config
  finally
    if let some f := file then
      try IO.FS.removeFile f catch _ => pure ()
where
  run (config : String) : IO Response := do
    -- `-q` first: no `.curlrc` of the user it runs as may add `-k`, `-L` or a proxy.
    -- `--globoff`: `{a,b}` or `[1-9]` in a URL is the URL's, not a list of requests to make.
    let args := #["-q", "-sS", "--globoff", "--proto", "=https,http", "--proto-redir", "=https",
      "--max-time", toString timeoutSeconds, "--max-filesize", "1048576",
      "-X", method, "-w", "\n%{http_code}", "--config", "-", url]
    let child ← IO.Process.spawn {
      cmd := "curl", args, stdin := .piped, stdout := .piped, stderr := .piped }
    -- The handle is closed when it is dropped at the end of this block, which ends curl's input.
    let child ← do
      let (stdin, child) ← child.takeStdin
      stdin.putStr config
      stdin.flush
      pure child
    let stderrTask ← IO.asTask child.stderr.readToEnd .dedicated
    let stdout ← child.stdout.readToEnd
    let stderr ← IO.ofExcept stderrTask.get
    let exitCode ← child.wait
    if exitCode != 0 then
      let why := (stderr.replace url (hostOf url)).trimAscii
      throw (IO.userError s!"curl {hostOf url}: exit {exitCode}: {why}")
    let lines := stdout.splitOn "\n"
    let status := (lines.getLast?.bind (·.trimAscii.toString.toNat?)).getD 0
    return { status, body := "\n".intercalate lines.dropLast }

end Krisis.Curl
