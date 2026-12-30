/-! Arithmetic-generic kernel of `rate` / `increase` / `delta`.

The kernel is written over an abstract arithmetic `Arith α` so that it can be executed with
`Float` (the evaluator) and reasoned about for exact arithmetic (`Properties.lean`). -/

namespace PromQL

class Arith (α : Type) where
  zero : α
  ofInt : Int → α
  add : α → α → α
  sub : α → α → α
  mul : α → α → α
  div : α → α → α
  lt : α → α → Bool

instance : Arith Float where
  zero := 0.0
  ofInt := Float.ofInt
  add := Float.add
  sub := Float.sub
  mul := Float.mul
  div := Float.div
  lt a b := decide (a < b)

namespace Rate

variable {α : Type} [Arith α]

/-- Specification of the counter increase: every step contributes `b - a`, or `b` when the
counter reset (`b < a`). Equal to `counterIncrease` in exact arithmetic, but not for IEEE floats
(a NaN sample poisons this sum, whereas Prometheus skips over it), so it is only used for
reasoning; the evaluator runs `counterIncrease`. -/
def counterIncreaseSteps : List α → α
  | a :: b :: t => Arith.add (if Arith.lt b a then b else Arith.sub b a) (counterIncreaseSteps (b :: t))
  | _ => Arith.zero

/-- Adds the value before each counter reset to `acc`, in sample order. -/
def resetAdjust : α → List α → α
  | acc, a :: b :: t => resetAdjust (if Arith.lt b a then Arith.add acc a else acc) (b :: t)
  | acc, _ => acc

/-- Prometheus' counter increase (`extrapolatedRate`): `last - first`, plus the value before
every reset (`curr < prev`), added in sample order. -/
def counterIncrease (xs : List α) : α :=
  match xs with
  | [] => Arith.zero
  | x :: _ => resetAdjust (Arith.sub (xs.getLastD x) x) xs

def gaugeDelta : List α → α
  | [] => Arith.zero
  | x :: xs => Arith.sub (xs.getLastD x) x

/-- Extrapolate to the window boundary only when the gap is below the threshold; otherwise by
half an average sample interval. -/
def boundaryDuration (d threshold half : α) : α :=
  if Arith.lt d threshold then d else half

/-- Counters cannot go negative: the extrapolated start is limited by the point where the
counter would have been zero. -/
def counterStartDuration (delta firstV sampled d : α) : α :=
  let toZero :=
    if Arith.lt Arith.zero delta && !Arith.lt firstV Arith.zero then
      Arith.mul sampled (Arith.div firstV delta)
    else d
  if Arith.lt toZero d then toZero else d

def extrapolationFactor (isRate : Bool) (rangeMs : Int) (sampled dStart dEnd : α) : α :=
  let f := Arith.div (Arith.add (Arith.add sampled dStart) dEnd) sampled
  if isRate then Arith.div f (Arith.div (Arith.ofInt rangeMs) (Arith.ofInt 1000)) else f

/-- Prometheus' `extrapolatedRate`. `xs` are `(timestampMs, value)` pairs inside the window
`(rangeStart, rangeEnd]`; `rangeMs` is the selector range. Returns `none` for fewer than two
samples. -/
def extrapolatedRate (isCounter isRate : Bool) (rangeStart rangeEnd rangeMs : Int)
    (xs : List (Int × α)) : Option α :=
  match xs with
  | [] => none
  | [_] => none
  | (firstT, firstV) :: rest =>
    let lastT := (rest.getLast?.map (·.1)).getD firstT
    let vals := xs.map (·.2)
    let delta := if isCounter then counterIncrease vals else gaugeDelta vals
    let thousand : α := Arith.ofInt 1000
    let sampled := Arith.div (Arith.ofInt (lastT - firstT)) thousand
    let avg := Arith.div sampled (Arith.ofInt rest.length)
    let threshold := Arith.mul avg (Arith.div (Arith.ofInt 11) (Arith.ofInt 10))
    let half := Arith.div avg (Arith.ofInt 2)
    let dStart0 := boundaryDuration (Arith.div (Arith.ofInt (firstT - rangeStart)) thousand) threshold half
    let dStart := if isCounter then counterStartDuration delta firstV sampled dStart0 else dStart0
    let dEnd := boundaryDuration (Arith.div (Arith.ofInt (rangeEnd - lastT)) thousand) threshold half
    some (Arith.mul delta (extrapolationFactor isRate rangeMs sampled dStart dEnd))

end Rate
end PromQL
