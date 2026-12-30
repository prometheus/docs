/-! Float helpers: special values, Go-compatible `math.Mod`, shortest round-trip
printing (`strconv.FormatFloat(f, 'f', -1, 64)`), parsing, and civil-date arithmetic. -/

namespace PromQL

def nan : Float := 0.0 / 0.0
def posInf : Float := 1.0 / 0.0
def negInf : Float := -1.0 / 0.0

/-- Prometheus' staleness marker: a NaN with payload 2 (`0x7ff0000000000002`). -/
def staleNaNBits : UInt64 := 0x7ff0000000000002

def staleNaN : Float := Float.ofBits staleNaNBits

/-- Compares the payload while ignoring the quiet bit, because some FPU paths quieten
signalling NaNs. Ordinary NaNs have payload 0 or 1 and are therefore distinct. -/
def isStaleNaN (f : Float) : Bool :=
  f.isNaN && (f.toBits &&& 0x7ff7ffffffffffff) == staleNaNBits

/-- Go's `math.Max`: `+Inf` wins over NaN, otherwise NaN propagates; `+0` beats `-0`. -/
def fmax (a b : Float) : Float :=
  if (a.isInf && a > 0.0) || (b.isInf && b > 0.0) then posInf
  else if a.isNaN || b.isNaN then nan
  else if a == 0.0 && b == 0.0 then (if 1.0 / a < 0.0 then b else a)
  else if a > b then a else b

/-- Go's `math.Min`: `-Inf` wins over NaN, otherwise NaN propagates; `-0` beats `+0`. -/
def fmin (a b : Float) : Float :=
  if (a.isInf && a < 0.0) || (b.isInf && b < 0.0) then negInf
  else if a.isNaN || b.isNaN then nan
  else if a == 0.0 && b == 0.0 then (if 1.0 / a < 0.0 then a else b)
  else if a < b then a else b

def isFinite' (f : Float) : Bool := !(f.isNaN || f.isInf)

/-- Exact decomposition `|x| = M * 2^E` of a finite float. -/
def decompose (x : Float) : Nat × Int :=
  let (m, e) := x.frExp
  ((Float.scaleB m 53).abs.toUInt64.toNat, e - 53)

/-- Go's `math.Mod` (C `fmod`), computed exactly on integers. -/
def fmod (x y : Float) : Float :=
  if x.isNaN || y.isNaN || x.isInf || y == 0.0 then nan
  else if y.isInf then x
  else if x == 0.0 then x
  else
    let (mx, ex) := decompose x
    let (my, ey) := decompose y
    let e := min ex ey
    let bx := mx * 2 ^ (ex - e).toNat
    let by_ := my * 2 ^ (ey - e).toNat
    let r := Float.scaleB (Float.ofNat (bx % by_)) e
    if x < 0.0 then -r else r

/-- Go's `math.Trunc`. -/
def trunc (x : Float) : Float :=
  if x.isNaN || x.isInf then x else if x < 0.0 then -((-x).floor) else x.floor

/-! ### Shortest round-trip decimal digits -/

private def ratOf (x : Float) : Nat × Nat :=
  let (m, e) := decompose x
  if e ≥ 0 then (m * 2 ^ e.toNat, 1) else (m, 2 ^ (-e).toNat)

private def geqPow10 (n d : Nat) (k : Int) : Bool :=
  if k ≥ 0 then n ≥ 10 ^ k.toNat * d else n * 10 ^ (-k).toNat ≥ d

private def floorLog10 (n d : Nat) (guess : Int) : Int := Id.run do
  let mut k := guess
  for _ in [0:4] do
    if !geqPow10 n d k then k := k - 1
  for _ in [0:4] do
    if geqPow10 n d (k + 1) then k := k + 1
  return k

private def roundedDigits (n d : Nat) (k : Int) (p : Nat) : Nat :=
  let s : Int := (p : Int) - 1 - k
  let (num, den) := if s ≥ 0 then (n * 10 ^ s.toNat, d) else (n, d * 10 ^ (-s).toNat)
  (2 * num + den) / (2 * den)

private def fromDigits (ds : Nat) (e : Int) : Float :=
  if e ≥ 0 then Float.ofScientific ds false e.toNat else Float.ofScientific ds true (-e).toNat

/-- Shortest decimal digits `(ds, k)` with `|x| = 0.ds... ≈ d.ddd × 10^k` that round-trip
(`x` must be finite and non-zero). -/
def shortestDigits (x : Float) : String × Int := Id.run do
  let ax := x.abs
  let (n, d) := ratOf ax
  let k0 := floorLog10 n d (ax.log10.floor.toInt64.toInt)
  for p in [1:18] do
    let mut ds := roundedDigits n d k0 p
    let mut k := k0
    if ds ≥ 10 ^ p then
      ds := ds / 10
      k := k + 1
    if fromDigits ds (k - (p : Int) + 1) == ax || p == 17 then
      return (toString ds, k)
  return ("0", 0)

/-- `strconv.FormatFloat(x, 'f', -1, 64)` with Prometheus' spellings of the specials. -/
def formatFloat (x : Float) : String :=
  if x.isNaN then "NaN"
  else if x.isInf then (if x < 0.0 then "-Inf" else "+Inf")
  else if x == 0.0 then (if 1.0 / x < 0.0 then "-0" else "0")
  else
    let (ds, k) := shortestDigits x
    let sign := if x < 0.0 then "-" else ""
    let len : Int := ds.length
    let body :=
      if k ≥ len - 1 then ds ++ String.ofList (List.replicate (k - len + 1).toNat '0')
      else if k ≥ 0 then String.ofList (ds.toList.take (k + 1).toNat) ++ "." ++ String.ofList (ds.toList.drop (k + 1).toNat)
      else "0." ++ String.ofList (List.replicate (-k - 1).toNat '0') ++ ds
    sign ++ body

/-! ### Parsing -/

private def digitVal? (c : Char) : Option Nat :=
  if c.isDigit then some (c.toNat - '0'.toNat) else none

private def hexVal? (c : Char) : Option Nat :=
  if c.isDigit then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

private def parseNatBase (base : Nat) (f : Char → Option Nat) (s : List Char) : Option Nat :=
  if s.isEmpty then none
  else s.foldlM (fun acc c => (f c).map (fun v => acc * base + v)) 0

/-- Parses PromQL / OpenMetrics float syntax (decimal, exponent, hex integers, `Inf`, `NaN`). -/
def parseFloat? (str : String) : Option Float :=
  let s := str.trimAscii.toString
  let (neg, restL) : Bool × List Char :=
    match s.toList with
    | '-' :: t => (true, t)
    | '+' :: t => (false, t)
    | l => (false, l)
  let rest := String.ofList restL
  let sign (v : Float) := if neg then -v else v
  let low := rest.toLower
  if low == "inf" || low == "infinity" then some (sign posInf)
  else if low == "nan" then some nan
  else if low == "stale" then some staleNaN
  else if low.startsWith "0x" then
    (parseNatBase 16 hexVal? (low.toList.drop 2)).map fun n => sign (Float.ofNat n)
  else
    let cs := restL
    let intPart := cs.takeWhile Char.isDigit
    let afterInt := cs.drop intPart.length
    let (fracPart, afterFrac) :=
      match afterInt with
      | '.' :: t => (t.takeWhile Char.isDigit, t.dropWhile Char.isDigit)
      | _ => ([], afterInt)

    let expOpt : Option Int :=
      match afterFrac with
      | [] => some 0
      | c :: t =>
        if c == 'e' || c == 'E' then
          let (esign, digits) :=
            match t with
            | '-' :: u => (-1, u)
            | '+' :: u => (1, u)
            | _ => (1, t)
          (parseNatBase 10 digitVal? digits).map fun n => esign * (n : Int)
        else none
    if intPart.isEmpty && fracPart.isEmpty then none

    else
      match expOpt, parseNatBase 10 digitVal? (intPart ++ fracPart) with
      | some ex, some m =>
        let e : Int := ex - (fracPart.length : Int)
        let v := if e ≥ 0 then Float.ofScientific m false e.toNat else Float.ofScientific m true (-e).toNat
        some (sign v)
      | _, _ => none

/-! ### Civil dates (proleptic Gregorian, UTC) -/

def civilFromDays (z0 : Int) : Int × Int × Int :=
  let z := z0 + 719468
  let era := Int.fdiv z 146097
  let doe := z - era * 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  let y := yoe + era * 400 + (if m ≤ 2 then 1 else 0)
  (y, m, d)

def isLeap (y : Int) : Bool := y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)

def daysInMonth (y m : Int) : Int :=
  match m with
  | 2 => if isLeap y then 29 else 28
  | 4 | 6 | 9 | 11 => 30
  | _ => 31

end PromQL
