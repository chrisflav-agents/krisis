import Krisis.Crypto

/-!
# P-256

The curve of Web Push: ECDH with the browser's key for each message (RFC 8291), and ECDSA for
the VAPID signature that says the message is krisis's (RFC 8292, ES256). Points are in
Jacobian coordinates over `Nat`, with one inversion at the end of a multiplication.

The arithmetic is not constant-time: `Nat` takes as long as its numbers are big. What that
could leak is the VAPID key, through the timing of signatures an observer cannot ask for -- krisis
signs only when it sends -- and the ephemeral key of a message, which is used once. Nonces are
deterministic (RFC 6979), so a weak random source cannot reveal the key either.
-/

namespace Krisis.P256

/-- The field prime. -/
def p : Nat := 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff
/-- The order of the base point. -/
def n : Nat := 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551
def b : Nat := 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b
def gx : Nat := 0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296
def gy : Nat := 0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5

/-- `base ^ exp % m`, by square-and-multiply. -/
def powMod (base exp m : Nat) : Nat := Id.run do
  let mut result := 1 % m
  let mut base := base % m
  let mut e := exp
  while e > 0 do
    if e % 2 == 1 then result := result * base % m
    base := base * base % m
    e := e / 2
  return result

/-- The inverse modulo a prime, by Fermat. -/
def invMod (x m : Nat) : Nat := powMod x (m - 2) m

/-- A point in Jacobian coordinates, `(X/Z², Y/Z³)`; `Z = 0` is the point at infinity. -/
structure Jac where
  x : Nat
  y : Nat
  z : Nat

def infinity : Jac := ⟨1, 1, 0⟩

private def sub (a b : Nat) : Nat := (a + p - b % p) % p

def Jac.double (q : Jac) : Jac :=
  if q.z == 0 || q.y == 0 then infinity else
  let y2 := q.y * q.y % p
  let s := 4 * q.x * y2 % p
  let z2 := q.z * q.z % p
  -- a = -3: M = 3(X - Z²)(X + Z²).
  let m := 3 * sub q.x z2 * (q.x + z2) % p
  let x' := sub (m * m) (2 * s)
  let y' := sub (m * sub s x') (8 * y2 * y2)
  let z' := 2 * q.y * q.z % p
  ⟨x', y', z'⟩

def Jac.add (q r : Jac) : Jac :=
  if q.z == 0 then r else if r.z == 0 then q else
  let z1s := q.z * q.z % p
  let z2s := r.z * r.z % p
  let u1 := q.x * z2s % p
  let u2 := r.x * z1s % p
  let s1 := q.y * z2s * r.z % p
  let s2 := r.y * z1s * q.z % p
  if u1 == u2 then
    if s1 == s2 then q.double else infinity
  else
  let h := sub u2 u1
  let rr := sub s2 s1
  let h2 := h * h % p
  let h3 := h2 * h % p
  let x3 := sub (sub (rr * rr) h3) (2 * u1 * h2)
  let y3 := sub (rr * sub (u1 * h2) x3) (s1 * h3)
  let z3 := h * q.z * r.z % p
  ⟨x3, y3, z3⟩

/-- Back to affine coordinates; none for the point at infinity. -/
def Jac.affine (q : Jac) : Option (Nat × Nat) :=
  if q.z == 0 then none else
  let zi := invMod q.z p
  let zi2 := zi * zi % p
  some (q.x * zi2 % p, q.y * zi2 * zi % p)

/-- `k · (x, y)`, by double-and-add from the top bit. -/
def mul (k : Nat) (pt : Nat × Nat) : Option (Nat × Nat) := Id.run do
  let base : Jac := ⟨pt.1, pt.2, 1⟩
  let mut acc := infinity
  for i in [0:256] do
    acc := acc.double
    if (k >>> (255 - i)) % 2 == 1 then acc := acc.add base
  return acc.affine

def onCurve (x y : Nat) : Bool :=
  x < p && y < p && (y * y) % p == (x * x % p * x + 3 * (p - x) + b) % p

/-- The uncompressed encoding of a point: `0x04 ‖ X ‖ Y`, 65 bytes. -/
def encodePoint (pt : Nat × Nat) : ByteArray :=
  ByteArray.mk #[4] ++ natBytes pt.1 ++ natBytes pt.2
where
  natBytes (v : Nat) : ByteArray := Id.run do
    let mut out := ByteArray.emptyWithCapacity 32
    for i in [0:32] do
      out := out.push ((v >>> (8 * (31 - i))) % 256).toUInt8
    return out

/-- A big-endian unsigned integer. -/
def ofBytes (b : ByteArray) : Nat := b.foldl (fun acc x => acc * 256 + x.toNat) 0

/-- A 32-byte big-endian encoding. -/
def toBytes (v : Nat) : ByteArray := (encodePoint (v, 0)).extract 1 33

/-- A point from its uncompressed encoding, if it is one and on the curve. -/
def decodePoint (bytes : ByteArray) : Option (Nat × Nat) :=
  if bytes.size != 65 || bytes[0]! != 4 then none else
  let x := ofBytes (bytes.extract 1 33)
  let y := ofBytes (bytes.extract 33 65)
  if onCurve x y then some (x, y) else none

/-- The public key of a private one. -/
def publicKey (d : Nat) : Option (Nat × Nat) := mul d (gx, gy)

/-- Whether this is a private key: between 1 and n - 1. -/
def validPrivate (d : Nat) : Bool := 0 < d && d < n

/-- A new private key, from the system's random source. -/
def newPrivate : IO Nat := do
  for _ in [0:100] do
    let d := ofBytes (← IO.getRandomBytes 32)
    if validPrivate d then return d
  throw (IO.userError "the random source gives no usable key")

/-- ECDH: the x-coordinate of `d · Q`, 32 bytes. -/
def ecdh (d : Nat) (q : Nat × Nat) : Option ByteArray :=
  (mul d q).map (toBytes ·.1)

/-! ## ECDSA with SHA-256 -/

/-- The nonce of RFC 6979 §3.2 for P-256 and SHA-256, given the candidates it offers: the
    first one that is a scalar and gives a signature. -/
def sign (d : Nat) (msg : ByteArray) : ByteArray := Id.run do
  let h := Crypto.sha256 msg
  let e := ofBytes h
  let xb := toBytes d
  let hb := toBytes (e % n)
  let hmac := Crypto.hmacSha256
  let mut v := ByteArray.mk (Array.replicate 32 1)
  let mut k := ByteArray.mk (Array.replicate 32 0)
  k := hmac k (v ++ ByteArray.mk #[0] ++ xb ++ hb)
  v := hmac k v
  k := hmac k (v ++ ByteArray.mk #[1] ++ xb ++ hb)
  v := hmac k v
  -- Each candidate works with overwhelming probability; the bound only makes it total.
  for _ in [0:64] do
    v := hmac k v
    let kn := ofBytes v
    if 0 < kn && kn < n then
      if let some (rx, _) := mul kn (gx, gy) then
        let r := rx % n
        let s := invMod kn n * ((e + r * d) % n) % n
        if r != 0 && s != 0 then return toBytes r ++ toBytes s
    k := hmac k (v ++ ByteArray.mk #[0])
    v := hmac k v
  return .empty

/-- Whether `sig` (`r ‖ s`) is a signature of `msg` by the key `q`. -/
def verify (q : Nat × Nat) (msg sig : ByteArray) : Bool :=
  if sig.size != 64 then false else
  let r := ofBytes (sig.extract 0 32)
  let s := ofBytes (sig.extract 32 64)
  if r == 0 || r ≥ n || s == 0 || s ≥ n then false else
  let e := ofBytes (Crypto.sha256 msg)
  let w := invMod s n
  let u1 := e * w % n
  let u2 := r * w % n
  match mul u1 (gx, gy), mul u2 q with
  | some a, some c =>
    match (Jac.add ⟨a.1, a.2, 1⟩ ⟨c.1, c.2, 1⟩).affine with
    | some (x, _) => x % n == r
    | none => false
  | _, _ => false

end Krisis.P256
