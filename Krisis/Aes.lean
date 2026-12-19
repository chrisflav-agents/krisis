import Krisis.Crypto

/-!
# AES-128-GCM

The cipher of a push message (RFC 8188's `aes128gcm`): AES-128 (FIPS 197) in Galois/Counter
Mode (NIST SP 800-38D) with a 96-bit nonce and a 128-bit tag. Written for clarity, not speed:
a push message is a few hundred bytes. The S-box is computed from its definition -- the
inverse in GF(2^8) followed by the affine map -- rather than typed in, and checked against
FIPS 197's examples in the tests.
-/

namespace Krisis.Aes

/-- Multiplication in GF(2^8) modulo x^8 + x^4 + x^3 + x + 1. -/
def gmul (a b : UInt8) : UInt8 := Id.run do
  let mut a := a
  let mut b := b
  let mut p : UInt8 := 0
  for _ in [0:8] do
    if b &&& 1 != 0 then p := p ^^^ a
    let hi := a &&& 0x80
    a := a <<< 1
    if hi != 0 then a := a ^^^ 0x1b
    b := b >>> 1
  return p

private def rotl8 (x : UInt8) (n : UInt8) : UInt8 := (x <<< n) ||| (x >>> (8 - n))

/-- The S-box: the multiplicative inverse (x^254; 0 for 0), then the affine map. -/
def sbox : Array UInt8 := Id.run do
  let mut out := Array.mkEmpty 256
  for i in [0:256] do
    let x := i.toUInt8
    -- x^254 = x^-1, as x^2 · x^4 · … · x^128.
    let mut inv : UInt8 := 1
    let mut sq := x
    for _ in [0:7] do
      sq := gmul sq sq
      inv := gmul inv sq
    let v := if x == 0 then 0 else inv
    out := out.push (v ^^^ rotl8 v 1 ^^^ rotl8 v 2 ^^^ rotl8 v 3 ^^^ rotl8 v 4 ^^^ 0x63)
  return out

/-- The eleven round keys of AES-128, 16 bytes each, from a 16-byte key. -/
def expandKey (key : ByteArray) : Array ByteArray := Id.run do
  let s := sbox
  let mut w : Array (Array UInt8) := #[]
  for i in [0:4] do
    w := w.push #[key[4*i]!, key[4*i+1]!, key[4*i+2]!, key[4*i+3]!]
  let mut rcon : UInt8 := 1
  for i in [4:44] do
    let mut t := w[i-1]!
    if i % 4 == 0 then
      t := #[s[t[1]!.toNat]! ^^^ rcon, s[t[2]!.toNat]!, s[t[3]!.toNat]!, s[t[0]!.toNat]!]
      rcon := gmul rcon 2
    let prev := w[i-4]!
    w := w.push #[prev[0]! ^^^ t[0]!, prev[1]! ^^^ t[1]!, prev[2]! ^^^ t[2]!, prev[3]! ^^^ t[3]!]
  let mut keys := #[]
  for r in [0:11] do
    keys := keys.push (ByteArray.mk (w[4*r]! ++ w[4*r+1]! ++ w[4*r+2]! ++ w[4*r+3]!))
  return keys

private def addRoundKey (st : Array UInt8) (k : ByteArray) : Array UInt8 :=
  st.mapIdx fun i b => b ^^^ k[i]!

/-- SubBytes and ShiftRows together: byte `(row, col)` of the state, at index `4*col + row`,
    comes from column `col + row`. -/
private def subShift (s : Array UInt8) (st : Array UInt8) : Array UInt8 := Id.run do
  let mut out := Array.replicate 16 0
  for c in [0:4] do
    for r in [0:4] do
      out := out.set! (4*c + r) s[st[4*((c + r) % 4) + r]!.toNat]!
  return out

private def mixColumns (st : Array UInt8) : Array UInt8 := Id.run do
  let mut out := Array.replicate 16 0
  for c in [0:4] do
    let a0 := st[4*c]!
    let a1 := st[4*c+1]!
    let a2 := st[4*c+2]!
    let a3 := st[4*c+3]!
    out := out.set! (4*c) (gmul a0 2 ^^^ gmul a1 3 ^^^ a2 ^^^ a3)
    out := out.set! (4*c+1) (a0 ^^^ gmul a1 2 ^^^ gmul a2 3 ^^^ a3)
    out := out.set! (4*c+2) (a0 ^^^ a1 ^^^ gmul a2 2 ^^^ gmul a3 3)
    out := out.set! (4*c+3) (gmul a0 3 ^^^ a1 ^^^ a2 ^^^ gmul a3 2)
  return out

/-- A key, expanded once for the blocks it encrypts. -/
structure Key where
  rounds : Array ByteArray
  sbox : Array UInt8

def Key.ofBytes (key : ByteArray) : Key := { rounds := expandKey key, sbox := Aes.sbox }

/-- Encrypt one 16-byte block. -/
def Key.encryptBlock (k : Key) (block : ByteArray) : ByteArray := Id.run do
  let mut st := addRoundKey block.data k.rounds[0]!
  for r in [1:10] do
    st := addRoundKey (mixColumns (subShift k.sbox st)) k.rounds[r]!
  st := addRoundKey (subShift k.sbox st) k.rounds[10]!
  return ByteArray.mk st

/-! ## GCM -/

private def toNat (b : ByteArray) : Nat := b.foldl (fun n x => n * 256 + x.toNat) 0

/-- `n` as `len` big-endian bytes. -/
def natBytes (n len : Nat) : ByteArray := Id.run do
  let mut out := ByteArray.emptyWithCapacity len
  for i in [0:len] do
    out := out.push ((n >>> (8 * (len - 1 - i))) % 256).toUInt8
  return out

/-- Multiplication in GF(2^128) as GCM defines it (SP 800-38D, algorithm 1): bit 0 is the
    most significant bit of the first byte. -/
def gfMul (x y : Nat) : Nat := Id.run do
  let r : Nat := 0xe1 <<< 120
  let mut z := 0
  let mut v := y
  for i in [0:128] do
    if (x >>> (127 - i)) % 2 == 1 then z := z ^^^ v
    v := if v % 2 == 0 then v >>> 1 else (v >>> 1) ^^^ r
  return z

/-- GHASH over the additional data and the ciphertext, each padded to whole blocks, then
    their lengths in bits. -/
def ghash (h : Nat) (aad ct : ByteArray) : Nat := Id.run do
  let pad (b : ByteArray) := b ++ ByteArray.mk (Array.replicate ((16 - b.size % 16) % 16) 0)
  let data := pad aad ++ pad ct ++ natBytes (aad.size * 8) 8 ++ natBytes (ct.size * 8) 8
  let mut y := 0
  for i in [0:data.size / 16] do
    y := gfMul (y ^^^ toNat (data.extract (16*i) (16*i + 16))) h
  return y

/-- Counter mode from the block after `j0`, incrementing its last 32 bits. -/
private def ctr (k : Key) (j0 : Nat) (input : ByteArray) : ByteArray := Id.run do
  let mut out := ByteArray.emptyWithCapacity input.size
  let hi := j0 >>> 32 <<< 32
  for i in [0:(input.size + 15) / 16] do
    let counter := hi ||| ((j0 + i + 1) % 2 ^ 32)
    let ks := k.encryptBlock (natBytes counter 16)
    for j in [16*i:min input.size (16*i + 16)] do
      out := out.push (input[j]! ^^^ ks[j - 16*i]!)
  return out

/-- AES-128-GCM encryption with a 12-byte nonce: the ciphertext followed by the 16-byte tag. -/
def gcmEncrypt (key nonce plaintext : ByteArray) (aad : ByteArray := .empty) : ByteArray :=
  let k := Key.ofBytes key
  let h := toNat (k.encryptBlock (ByteArray.mk (Array.replicate 16 0)))
  let j0 := toNat nonce <<< 32 ||| 1
  let ct := ctr k j0 plaintext
  let tag := toNat (k.encryptBlock (natBytes j0 16)) ^^^ ghash h aad ct
  ct ++ natBytes tag 16

/-- AES-128-GCM decryption: the plaintext, or none if the tag does not match. -/
def gcmDecrypt (key nonce sealed : ByteArray) (aad : ByteArray := .empty) : Option ByteArray :=
  if sealed.size < 16 then none else
  let k := Key.ofBytes key
  let h := toNat (k.encryptBlock (ByteArray.mk (Array.replicate 16 0)))
  let j0 := toNat nonce <<< 32 ||| 1
  let ct := sealed.extract 0 (sealed.size - 16)
  let tag := toNat (k.encryptBlock (natBytes j0 16)) ^^^ ghash h aad ct
  if Crypto.constEq (natBytes tag 16) (sealed.extract (sealed.size - 16) sealed.size) then
    some (ctr k j0 ct)
  else none

end Krisis.Aes
