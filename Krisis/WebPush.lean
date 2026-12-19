import Lean.Data.Json
import Krisis.Aes
import Krisis.Encoding
import Krisis.P256

/-!
# Web Push

A push message to one of the owner's devices goes to the push service of its browser (Google's
for Chrome, Mozilla's for Firefox, Apple's for Safari) at the subscription's `endpoint`, which
hands it to the device. Two things make that safe:

- **The message is encrypted for the device** (RFC 8291): an ephemeral P-256 key agrees on a
  secret with the subscription's key (`p256dh`), mixed with its authentication secret
  (`auth`), and the payload is one `aes128gcm` record (RFC 8188). The push service sees only
  its size, padded to a multiple of `padBlock`.
- **The request is signed by krisis** (VAPID, RFC 8292): an ES256 JSON Web Token for the push
  service's origin, under the key whose public half the browser was given when it subscribed.
  A push service refuses a message for that subscription signed by any other key.

All of it is pure: the random salt and ephemeral key are arguments, which is what lets the
tests run RFC 8291's example.
-/

open Lean

namespace Krisis.WebPush

/-- A device the owner subscribed: where its push service takes messages for it, and its keys. -/
structure Subscription where
  endpoint : String
  /-- The device's P-256 public key, uncompressed. -/
  p256dh : ByteArray
  /-- Its 16-byte authentication secret. -/
  auth : ByteArray

/-- The record size of the one record a message is: anything over the message works. -/
def recordSize : Nat := 4096

/-- The most a message's plaintext may be: one record less its tag and delimiter, and the
    header, within the 4096 bytes every push service takes (RFC 8030 §7.2). -/
def maxPlaintext : Nat := 4096 - 86 - 16 - 1

/-- Messages are padded to a multiple of this, so their size says less about them. -/
def padBlock : Nat := 128

private def bytes (s : String) : ByteArray := s.toUTF8

/-- The keys of one message, RFC 8291 §3.3–3.4 and RFC 8188 §2.2: the content encryption key
    and the nonce. -/
def deriveKeys (ecdhSecret auth uaPublic asPublic salt : ByteArray) : ByteArray × ByteArray :=
  let keyInfo := bytes "WebPush: info" ++ ByteArray.mk #[0] ++ uaPublic ++ asPublic
  let prkKey := Crypto.hkdfExtract auth ecdhSecret
  let ikm := Crypto.hkdfExpand prkKey keyInfo 32
  let prk := Crypto.hkdfExtract salt ikm
  let cek := Crypto.hkdfExpand prk (bytes "Content-Encoding: aes128gcm" ++ ByteArray.mk #[0]) 16
  let nonce := Crypto.hkdfExpand prk (bytes "Content-Encoding: nonce" ++ ByteArray.mk #[0]) 12
  (cek, nonce)

/-- The body of a push message: the `aes128gcm` header -- the salt, the record size, and the
    ephemeral public key as the key id -- then the one record, the plaintext followed by the
    last-record delimiter `0x02` and `pad` zeros. `asPrivate` and `salt` are fresh for every
    message. -/
def encrypt (sub : Subscription) (asPrivate : Nat) (salt plaintext : ByteArray)
    (pad : Nat := 0) : Except String ByteArray := do
  let some ua := P256.decodePoint sub.p256dh | throw "the subscription's key is not a P-256 point"
  if sub.auth.size != 16 then throw "the subscription's secret is not 16 bytes"
  if salt.size != 16 then throw "the salt is 16 bytes"
  if plaintext.size + pad > maxPlaintext then throw "the message is too long"
  let some asPoint := P256.publicKey asPrivate | throw "not a private key"
  let asPublic := P256.encodePoint asPoint
  let some secret := P256.ecdh asPrivate ua | throw "no shared secret"
  let (cek, nonce) := deriveKeys secret sub.auth sub.p256dh asPublic salt
  let record := plaintext.push 2 ++ ByteArray.mk (Array.replicate pad 0)
  let header := salt ++ Aes.natBytes recordSize 4 ++ ByteArray.mk #[asPublic.size.toUInt8] ++
    asPublic
  return header ++ Aes.gcmEncrypt cek nonce record

/-- How many zeros pad `size` bytes of plaintext up to the next `padBlock`, within the limit. -/
def padFor (size : Nat) : Nat :=
  let total := (size + 1 + padBlock - 1) / padBlock * padBlock
  min (total - size - 1) (maxPlaintext - min size maxPlaintext)

/-- Encrypt with a fresh salt and ephemeral key, padded. -/
def encryptFresh (sub : Subscription) (plaintext : ByteArray) : IO ByteArray := do
  let salt ← IO.getRandomBytes 16
  let key ← P256.newPrivate
  IO.ofExcept (encrypt sub key salt plaintext (padFor plaintext.size))

/-! ## VAPID -/

/-- The origin a push endpoint is at, `https://host[:port]`: the audience of its token. -/
def audienceOf (endpoint : String) : Option String := do
  if !endpoint.startsWith "https://" then none
  let rest := (endpoint.drop 8).toString
  let authority := rest.takeWhile (fun c => c != '/' && c != '?' && c != '#')
  if authority.isEmpty || authority.contains '@' then none
  some s!"https://{authority}"

/-- The host of a push endpoint, without a port. -/
def hostOf (endpoint : String) : Option String := do
  let aud ← audienceOf endpoint
  some (((aud.drop 8).toString.splitOn ":").headD "").toLower

/-- Whether a host is allowed by a pattern: the same host, or under the domain of `*.domain`;
    either way regardless of case. -/
def hostMatches (pattern host : String) : Bool :=
  let pattern := pattern.toLower
  let host := host.toLower
  if pattern.startsWith "*." then host.endsWith (pattern.drop 1).toString
  else host == pattern

/-- The push services of Chrome and Android, Firefox, Safari and Edge. -/
def defaultHosts : Array String :=
  #["fcm.googleapis.com", "updates.push.services.mozilla.com", "*.push.apple.com",
    "*.notify.windows.com"]

/-- An ES256 JSON Web Token for the push service at `audience`, valid until `exp`, naming who
    to contact (`subject`, a `mailto:` or `https:` URL). -/
def vapidToken (key : Nat) (audience subject : String) (exp : Int) : String :=
  let enc (j : Json) := Encoding.base64url j.compress.toUTF8
  let header := enc (Json.mkObj [("typ", "JWT"), ("alg", "ES256")])
  let claims := enc (Json.mkObj [("aud", audience), ("exp", exp), ("sub", subject)])
  let input := s!"{header}.{claims}"
  s!"{input}.{Encoding.base64url (P256.sign key input.toUTF8)}"

/-- The `Authorization` header of a message (RFC 8292 §3): the token and the public key. -/
def vapidAuthorization (key : Nat) (publicKey : ByteArray) (audience subject : String)
    (exp : Int) : String :=
  s!"vapid t={vapidToken key audience subject exp}, k={Encoding.base64url publicKey}"

/-- The DER of prime256v1's object identifier, 1.2.840.10045.3.1.7. -/
def prime256v1Oid : ByteArray :=
  ByteArray.mk (#[0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07].map (·.toUInt8))

/-- Whether `needle` occurs in `hay`. -/
private def occurs (needle hay : ByteArray) : Bool :=
  (List.range (hay.size + 1 - needle.size)).any fun i =>
    (hay.extract i (i + needle.size)).data == needle.data

/-- A VAPID private key from what a key file holds: the key itself, 32 bytes in base64url (as
    `krisis new-vapid-key` prints it), or an EC private key in PEM, as `openssl ecparam -name
    prime256v1 -genkey -noout` writes it (SEC 1, possibly within PKCS #8). A PEM key must name
    its curve, and the curve must be prime256v1 (P-256). -/
def parsePrivateKey (text : String) : Except String Nat := do
  let text := text.trimAscii.toString
  if text.startsWith "-----BEGIN" then
    let body := String.join ((text.splitOn "\n").filter (!·.startsWith "-----"))
    let b64 := body.toList.filter (!·.isWhitespace) |>.map (fun c =>
      if c == '+' then '-' else if c == '/' then '_' else c)
    let some der := Encoding.unbase64url (String.ofList b64) | throw "the PEM is not base64"
    -- SEC 1's ECPrivateKey starts `INTEGER 1, OCTET STRING (32)`: the key follows.
    let marker := #[0x02, 0x01, 0x01, 0x04, 0x20].map (·.toUInt8)
    let some i := (List.range der.size).find? fun i =>
        i + 37 ≤ der.size && (der.extract i (i + 5)).data == marker
      | throw "no P-256 private key in the PEM"
    -- The curve: SEC 1's parameters after the key (`[0] OID`), or PKCS #8's algorithm before
    -- it (`OID ecPublicKey, OID`).
    let sec1 := ByteArray.mk #[0xa0, 0x0a] ++ prime256v1Oid
    let pkcs8 := ByteArray.mk (#[0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01].map
      (·.toUInt8)) ++ prime256v1Oid
    if !occurs sec1 der && !occurs pkcs8 der then
      throw "the PEM key is not on prime256v1 (P-256)"
    let d := P256.ofBytes (der.extract (i + 5) (i + 37))
    if !P256.validPrivate d then throw "not a P-256 private key"
    return d
  let some raw := Encoding.unbase64url text | throw "the key is not base64url"
  if raw.size != 32 then throw "the key is 32 bytes, in base64url"
  let d := P256.ofBytes raw
  if !P256.validPrivate d then throw "not a P-256 private key"
  return d

end Krisis.WebPush
