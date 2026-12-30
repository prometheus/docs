import PromQL.Model
import PromQL.Syntax
import PromQL.Parser
import PromQL.Rate

/-! Evaluator. Every expression is evaluated independently at one timestamp
(`evalAt`); a range query simply evaluates each step. Written over `List`s for auditability,
following Prometheus v3.13.5 (left-open range/lookback windows, staleness markers). -/

namespace PromQL

open Regex

structure Env where
  series : List TimeSeries
  lookback : Int := 300000
  subqueryStep : Int := 60000

abbrev M := Except EvalError

/-! ### Selectors -/

def reMatches (pattern s : String) : Bool :=
  match Regex.compile pattern with
  | .ok c => Regex.matchesFull c s
  | .error _ => false

def Matcher.matches (m : Matcher) (ls : Labels) : Bool :=
  let v := ls.get m.name
  match m.op with
  | .eq => v == m.value
  | .ne => v != m.value
  | .re => reMatches m.value v
  | .nre => !reMatches m.value v

/-- Series whose labels satisfy every matcher. -/
def selectSeries (ms : List Matcher) (all : List TimeSeries) : List TimeSeries :=
  all.filter fun s => ms.all (·.matches s.labels)

/-- Latest sample in `(ref - lookback, ref]`; staleness markers end the lookback. -/
def lookbackSample (samples : List Sample) (ref lookback : Int) : Option Sample :=
  match (samples.filter fun s => s.ts ≤ ref && ref - lookback < s.ts).getLast? with
  | some s => if s.stale || isStaleNaN s.v then none else some s
  | none => none

/-- Samples in the left-open window `(lo, hi]`, with staleness markers removed. -/
def windowSamples (samples : List Sample) (lo hi : Int) : List Sample :=
  samples.filter fun s => lo < s.ts && s.ts ≤ hi && !s.stale && !isStaleNaN s.v

/-- Output labels must be unique within one result vector. -/
def hasDup : List Labels → Bool
  | [] => false
  | l :: t => t.contains l || hasDup t

def checkUnique (xs : List InstantSample) : M (List InstantSample) :=
  if hasDup (xs.map (·.labels)) then
    .error (.duplicate "multiple series share the same label set")
  else .ok xs

/-! ### Scalar helpers -/

def btos (b : Bool) : Float := if b then 1.0 else 0.0

/-- Value and keep-flag for a binary operation on floats (`vectorElemBinop`). -/
def binFloat (op : BinOp) (a b : Float) : Float × Bool :=
  match op with
  | .add => (a + b, true)
  | .sub => (a - b, true)
  | .mul => (a * b, true)
  | .div => (a / b, true)
  | .mod => (fmod a b, true)
  | .pow => (Float.pow a b, true)
  | .atan2 => (Float.atan2 a b, true)
  | .eql => (a, a == b)
  | .neq => (a, a != b)
  | .gtr => (a, decide (a > b))
  | .lss => (a, decide (a < b))
  | .gte => (a, decide (a ≥ b))
  | .lte => (a, decide (a ≤ b))
  | _ => (nan, false)

def kahanInc (inc sum c : Float) : Float × Float :=
  let t := sum + inc
  let c' :=
    if t.isInf then 0.0
    else if sum.abs ≥ inc.abs then c + ((sum - t) + inc)
    else c + ((inc - t) + sum)
  (t, c')

def kahanSum (xs : List Float) : Float :=
  let (s, c) := xs.foldl (fun (s, c) x => kahanInc x s c) (0.0, 0.0)
  s + c

/-- Mean as computed by `avg` and `avg_over_time`: compensated sum divided by the count, switching
to an incremental mean from the first element at which the running sum would overflow. -/
def mean : List Float → Float
  | [] => nan
  | x :: xs =>
    let (_, s, c, incremental, n) := xs.foldl (fun (count, s, c, incremental, _) v =>
      let count' := count + 1.0
      let direct := kahanInc v s c
      if !incremental && !direct.1.isInf then (count', direct.1, direct.2, false, count')
      else
        let (m, c) := if incremental then (s, c) else (s / count, c / count)
        let q := count / count'
        let (m, c) := kahanInc (v / count') (q * m) (q * c)
        (count', m, c, true, count')) (1.0, x, 0.0, false, 1.0)
    if incremental then s + c else s / n + c / n

/-- Welford's algorithm; returns `(count, variance)`. -/
def welford (xs : List Float) : Float × Float :=
  let (n, _, m2) := xs.foldl (fun (n, mean, m2) x =>
    let n' := n + 1.0
    let d := x - mean
    let mean' := mean + d / n'
    (n', mean', m2 + d * (x - mean'))) (0.0, 0.0, 0.0)
  (n, m2 / n)

/-- NaN sorts first (as in Go's `vectorByValueHeap`). -/
def sortFloats (xs : List Float) : List Float :=
  xs.mergeSort fun a b => a.isNaN || (!b.isNaN && decide (a ≤ b))

def quantileOf (q : Float) (xs : List Float) : Float :=
  if xs.isEmpty || q.isNaN then nan
  else if q < 0.0 then negInf
  else if q > 1.0 then posInf
  else
    let s := (sortFloats xs).toArray
    let n := Float.ofNat s.size
    let rank := q * (n - 1.0)
    let lower : Float := fmax 0.0 rank.floor
    let upper : Float := fmin (n - 1.0) (lower + 1.0)
    let weight := rank - rank.floor
    s[lower.toUInt64.toNat]!  * (1.0 - weight) + s[upper.toUInt64.toNat]! * weight

/-- Least-squares regression of `(t, v)` samples with `x` measured in seconds relative to
`interceptTime`; returns `(slope, intercept)`. -/
def linearRegression (xs : List Sample) (interceptTime : Int) : Float × Float :=
  match xs with
  | [] => (nan, nan)
  | first :: _ =>
    let constY := xs.all fun s => s.v == first.v
    let st := xs.foldl (fun (n, sx, cx, sy, cy, sxy, cxy, sx2, cx2) s =>
      let x := Float.ofInt (s.ts - interceptTime) / 1000.0
      let (sx, cx) := kahanInc x sx cx
      let (sy, cy) := kahanInc s.v sy cy
      let (sxy, cxy) := kahanInc (x * s.v) sxy cxy
      let (sx2, cx2) := kahanInc (x * x) sx2 cx2
      (n + 1.0, sx, cx, sy, cy, sxy, cxy, sx2, cx2)) (0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    let (n, sx, cx, sy, cy, sxy, cxy, sx2, cx2) := st
    if constY then
      if first.v.isInf then (nan, nan) else (0.0, first.v)
    else
      let sx := sx + cx
      let sy := sy + cy
      let sxy := sxy + cxy
      let sx2 := sx2 + cx2
      let cov := sxy - sx * sy / n
      let varX := sx2 - sx * sx / n
      let slope := cov / varX
      (slope, sy / n - slope * sx / n)

/-! ### Dates -/

def daysFromCivil (y m d : Int) : Int :=
  let y := if m ≤ 2 then y - 1 else y
  let era := Int.fdiv y 400
  let yoe := y - era * 400
  let mp := if m > 2 then m - 3 else m + 9
  let doy := (153 * mp + 2) / 5 + d - 1
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468

def dateFunc (fn : String) (secs : Int) : Float :=
  let days := Int.fdiv secs 86400
  let sod := secs - days * 86400
  let (y, m, d) := civilFromDays days
  let v : Int :=
    match fn with
    | "year" => y
    | "month" => m
    | "day_of_month" => d
    | "day_of_week" => (days + 4) % 7 |> fun r => if r < 0 then r + 7 else r
    | "day_of_year" => days - daysFromCivil y 1 1 + 1
    | "days_in_month" => daysInMonth y m
    | "hour" => sod / 3600
    | "minute" => (sod % 3600) / 60
    | _ => 0
  Float.ofInt v

/-! ### Label-set helpers for matching -/

def signature (on : Bool) (names : List String) (ls : Labels) : Labels :=
  if on then ls.keep names else ls.delAll (metricName :: names)

def resultLabels (lhs rhs : Labels) (op : BinOp) (vm : VectorMatching) (dropName : Bool) : Labels :=
  let l := if dropName || op.changesName then lhs.dropName else lhs
  let l :=
    if vm.card == .oneToOne then (if vm.on then l.keep vm.labels else l.delAll vm.labels) else l
  vm.includeLabels.foldl (fun acc n =>
    let v := rhs.get n
    if v.isEmpty then acc.del n else acc.set n v) l

def findSig (sig : Labels) (xs : List (Labels × InstantSample)) : Option InstantSample :=
  (xs.find? (·.1 == sig)).map (·.2)

/-- One-to-one / many-to-one / one-to-many arithmetic and comparison between two vectors. -/
def vectorBinop (op : BinOp) (boolMod : Bool) (vm : VectorMatching)
    (lhs rhs : List InstantSample) : M (List InstantSample) := do
  if lhs.isEmpty || rhs.isEmpty then return []
  let (many, one) := if vm.card == .oneToMany then (rhs, lhs) else (lhs, rhs)
  let sig := signature vm.on vm.labels
  let mut oneSigs : List (Labels × InstantSample) := []
  for r in one do
    let s := sig r.labels
    if (oneSigs.find? (·.1 == s)).isSome then
      throw (.matching "found duplicate series for the match group on one side of the operation; many-to-many matching not allowed: matching labels must be unique on one side")
    oneSigs := oneSigs ++ [(s, r)]
  let mut matchedSigs : List Labels := []
  let mut seenResults : List (Labels × Labels) := []
  let mut out : List InstantSample := []
  for l in many do
    let s := sig l.labels
    match findSig s oneSigs with
    | none => pure ()
    | some r =>
      let (fl, fr) := if vm.card == .oneToMany then (r.value, l.value) else (l.value, r.value)
      let (v, keep) := binFloat op fl fr
      let value := if boolMod then btos keep else v
      let metric := resultLabels l.labels r.labels op vm boolMod
      if vm.card == .oneToOne then
        if matchedSigs.contains s then
          throw (.matching "multiple matches for labels: many-to-one matching must be explicit (group_left/group_right)")
        matchedSigs := s :: matchedSigs
      else
        if seenResults.contains (s, metric) then
          throw (.matching "multiple matches for labels: grouping labels must ensure unique matches")
        seenResults := (s, metric) :: seenResults
      if keep || boolMod then out := out ++ [{ labels := metric, value }]
  return out

def setBinop (op : BinOp) (vm : VectorMatching) (lhs rhs : List InstantSample) : List InstantSample :=
  let sig := signature vm.on vm.labels
  let rsigs := rhs.map (sig ·.labels)
  match op with
  | .and => lhs.filter fun l => rsigs.contains (sig l.labels)
  | .unless => lhs.filter fun l => !rsigs.contains (sig l.labels)
  | _ =>
    let lsigs := lhs.map (sig ·.labels)
    lhs ++ rhs.filter fun r => !lsigs.contains (sig r.labels)

/-- One element of a vector-scalar operation (`none` when a comparison filters it out). -/
def scalarElem (op : BinOp) (boolMod swap : Bool) (s : Float) (x : InstantSample) :
    Option InstantSample :=
  let (lf, rf) := if swap then (s, x.value) else (x.value, s)
  let (v, keep) := binFloat op lf rf
  let v := if op.isComparison && swap then rf else v
  let (v, keep) := if boolMod then (btos keep, true) else (v, keep)
  if keep then
    some { labels := if op.changesName || boolMod then x.labels.dropName else x.labels, value := v }
  else none

def vectorScalarBinop (op : BinOp) (boolMod swap : Bool) (vec : List InstantSample)
    (s : Float) : List InstantSample :=
  vec.filterMap (scalarElem op boolMod swap s)

/-! ### Histogram quantile (classic buckets) -/

def almostEqual (a b tol : Float) : Bool :=
  if a == b then true
  else
    let d := (a - b).abs
    let minNormal : Float := 2.2250738585072014e-308
    if a == 0.0 || b == 0.0 || d < minNormal then d < tol * minNormal
    else d / (a.abs + b.abs) < tol

def bucketQuantile (q : Float) (bs0 : List (Float × Float)) : Float :=
  if q.isNaN then nan
  else if q < 0.0 then negInf
  else if q > 1.0 then posInf
  else
    let bs := bs0.mergeSort fun a b => decide (a.1 ≤ b.1)
    match bs.getLast? with
    | none => nan
    | some (ub, _) =>
      if !(ub.isInf && ub > 0.0) then nan
      else
        let coalesced := bs.foldl (fun (acc : List (Float × Float)) (b : Float × Float) =>
          match acc.getLast? with
          | some (u, c) =>
            if u == b.1 then acc.dropLast ++ [(u, c + b.2)] else acc ++ [b]
          | none => [b]) []
        let (_, fixed) := coalesced.foldl (fun (st : Float × List (Float × Float)) (b : Float × Float) =>
          let (prev, acc) := st
          if acc.isEmpty then (b.2, [b])
          else if b.2 == prev then (prev, acc ++ [(b.1, prev)])
          else if almostEqual prev b.2 1e-12 then (prev, acc ++ [(b.1, prev)])
          else if b.2 < prev then (prev, acc ++ [(b.1, prev)])
          else (b.2, acc ++ [b])) (0.0, [])
        let arr := fixed.toArray
        if arr.size < 2 then nan
        else
          let obs := arr[arr.size - 1]!.2
          if obs == 0.0 then nan
          else
            let rank := q * obs
            let b := (List.range (arr.size - 1)).find? (fun i => decide (arr[i]!.2 ≥ rank))
            match b with
            | none => arr[arr.size - 2]!.1
            | some 0 =>
              if arr[0]!.1 ≤ 0.0 then arr[0]!.1
              else arr[0]!.1 * (rank / arr[0]!.2)
            | some i =>
              let start := arr[i - 1]!.1
              let cnt := arr[i]!.2 - arr[i - 1]!.2
              let rk := rank - arr[i - 1]!.2
              start + (arr[i]!.1 - start) * (rk / cnt)

/-! ### Evaluation -/

structure RangeArg where
  series : List TimeSeries
  lo : Int
  hi : Int
  range : Int

def validLabelName (s : String) : Bool :=
  !s.isEmpty && !s.toList.contains Parser.invalidByteMarker

def asVector : Value → M (List InstantSample)
  | .vector xs => pure xs
  | _ => throw (.type "expected instant vector")

def asScalar : Value → M Float
  | .scalar v => pure v
  | _ => throw (.type "expected scalar")

def stripParens : PromExpr → PromExpr
  | .paren e => stripParens e
  | e => e

def absentLabels (e : PromExpr) : Labels :=
  let ms :=
    match stripParens e with
    | .vsel s => s.matchers
    | .msel s _ => s.matchers
    | _ => []
  let (_, ls) := ms.foldl (fun (st : List String × Labels) m =>
    let (has, ls) := st
    if m.name == metricName then st
    else if m.op == .eq && !has.contains m.name then (m.name :: has, ls.set m.name m.value)
    else (has, ls.del m.name)) ([], [])
  ls

def insertSeries (acc : List (Labels × Array Sample)) (ls : Labels) (s : Sample) :
    List (Labels × Array Sample) :=
  if acc.any (·.1 == ls) then
    acc.map fun (l, a) => if l == ls then (l, a.push s) else (l, a)
  else acc ++ [(ls, #[s])]

mutual
partial def evalAt (env : Env) (e : PromExpr) (t : Int) : M Value := do
  match e with
  | .num v => return .scalar v
  | .str s => return .string s
  | .paren x => evalAt env x t
  | .vsel sel =>
    let ref := t - sel.offset
    let xs := (selectSeries sel.matchers env.series).filterMap fun s =>
      (lookbackSample s.samples ref env.lookback).map fun smp => { labels := s.labels, value := smp.v }
    return .vector xs
  | .msel _ _ => throw (.type "range vector selector is only allowed as a function argument")
  | .subquery .. => throw (.type "subquery is only allowed as a function argument")
  | .unary neg x =>
    let v ← evalAt env x t
    if !neg then return v
    match v with
    | .scalar s => return .scalar (-s)
    | .vector xs =>
      let ys ← checkUnique (xs.map fun i => { labels := i.labels.dropName, value := -i.value })
      return .vector ys
    | _ => throw (.type "unary expression only allowed on scalar or instant vector")
  | .binary op boolMod vm l r =>
    let lv ← evalAt env l t
    let rv ← evalAt env r t
    match lv, rv with
    | .scalar a, .scalar b =>
      if op.isSet then throw (.type "set operator not allowed in binary scalar expression")
      else if op.isComparison && !boolMod then
        throw (.type "comparisons between scalars must use BOOL modifier")
      else
        let (v, keep) := binFloat op a b
        return .scalar (if op.isComparison then btos keep else v)
    | .vector xs, .scalar s =>
      if op.isSet then throw (.type "set operators not allowed in binary scalar expression")
      else return .vector (← checkUnique (vectorScalarBinop op boolMod false xs s))
    | .scalar s, .vector xs =>
      if op.isSet then throw (.type "set operators not allowed in binary scalar expression")
      else return .vector (← checkUnique (vectorScalarBinop op boolMod true xs s))
    | .vector xs, .vector ys =>
      if op.isSet then
        if boolMod then throw (.type "bool modifier not allowed on set operators")
        return .vector (setBinop op vm xs ys)
      else
        let out ← vectorBinop op boolMod vm xs ys
        return .vector (← checkUnique out)
    | _, _ => throw (.type "binary expression must contain only scalar and instant vector types")
  | .agg op param x without grouping => evalAgg env op param x without grouping t
  | .call fn args => evalCall env fn args t

partial def evalRange (env : Env) (e : PromExpr) (t : Int) : M RangeArg := do
  match e with
  | .paren x => evalRange env x t
  | .msel sel r =>
    let hi := t - sel.offset
    let lo := hi - r
    let ss := (selectSeries sel.matchers env.series).filterMap fun s =>
      let w := windowSamples s.samples lo hi
      if w.isEmpty then none else some { labels := s.labels, samples := w : TimeSeries }
    return { series := ss, lo, hi, range := r }
  | .subquery x r st off =>
    let step := st.getD env.subqueryStep
    if step ≤ 0 then throw (.invalidArg "zero or negative subquery step")
    let hi := t - off
    let lo := hi - r
    let s0 := step * Int.tdiv lo step
    let s0 := if s0 ≤ lo then s0 + step else s0
    let rec stamps (cur : Int) (fuel : Nat) (acc : List Int) : List Int :=
      match fuel with
      | 0 => acc.reverse
      | fuel + 1 => if cur > hi then acc.reverse else stamps (cur + step) fuel (cur :: acc)
    let ts := stamps s0 (((hi - s0) / step).toNat + 2) []
    let mut acc : List (Labels × Array Sample) := []
    for s in ts do
      match ← evalAt env x s with
      | .vector xs =>
        for i in xs do
          acc := insertSeries acc i.labels { t := Int64.ofInt s, v := i.value }
      | _ => throw (.type "subquery is only allowed on instant vector")
    return { series := acc.map fun (l, a) => { labels := l, samples := a.toList }, lo, hi, range := r }
  | _ => throw (.type "expected range vector argument")

partial def evalVec (env : Env) (e : PromExpr) (t : Int) : M (List InstantSample) := do
  asVector (← evalAt env e t)

partial def evalScalarArg (env : Env) (e : PromExpr) (t : Int) : M Float := do
  asScalar (← evalAt env e t)

partial def evalAgg (env : Env) (op : AggOp) (param : Option PromExpr) (x : PromExpr) (without : Bool)
    (grouping : List String) (t : Int) : M Value := do
  let xs ← evalVec env x t
  let groupLabels (ls : Labels) : Labels :=
    if without then ls.delAll (metricName :: grouping) else ls.keep grouping
  let groups : List (Labels × List InstantSample) :=
    xs.foldl (fun acc i =>
      let k := groupLabels i.labels
      if acc.any (·.1 == k) then acc.map fun (l, g) => if l == k then (l, g ++ [i]) else (l, g)
      else acc ++ [(k, [i])]) []
  match op with
  | .topk | .bottomk =>
    let p ← evalScalarArg env (param.getD (.num 0.0)) t
    if p.isNaN then throw (.invalidArg "Parameter value is NaN")
    let k : Nat :=
      if p < 1.0 then 0 else if p > 1e15 then xs.length else p.toUInt64.toNat
    let before (a b : InstantSample) : Bool :=
      let better := if op == .topk then decide (a.value > b.value) else decide (a.value < b.value)
      better || (b.value.isNaN && !a.value.isNaN)
    let picked := groups.flatMap fun (_, g) =>
      (g.mergeSort fun a b => !before b a).take k
    return .vector picked
  | .countValues =>
    let some pe := param | throw (.invalidArg "count_values requires a label name")
    let .string lbl ← evalAt env pe t | throw (.type "count_values requires a string parameter")
    if !validLabelName lbl then throw (.invalidArg s!"invalid label name {lbl}")
    let keyed := xs.map fun i =>
      let l1 := i.labels.set lbl (formatFloat i.value)
      if without then l1.delAll (grouping ++ [metricName]) else l1.keep (grouping ++ [lbl])
    let counts := keyed.foldl (fun (acc : List (Labels × Nat)) k =>
      if acc.any (·.1 == k) then acc.map fun (l, n) => if l == k then (l, n + 1) else (l, n)
      else acc ++ [(k, 1)]) []
    return .vector (counts.map fun (l, n) => { labels := l, value := Float.ofNat n })
  | _ =>
    let q ← match op, param with
      | .quantile, some pe => evalScalarArg env pe t
      | _, _ => pure 0.0
    let out := groups.map fun (k, g) =>
      let vs := g.map (·.value)
      let v : Float :=
        match op with
        | .sum => kahanSum vs
        | .avg => mean vs
        | .count => Float.ofNat vs.length
        | .group => 1.0
        | .max => vs.tail.foldl (fun m v => if m < v || m.isNaN then v else m) (vs.headD nan)
        | .min => vs.tail.foldl (fun m v => if m > v || m.isNaN then v else m) (vs.headD nan)
        | .stdvar => (welford vs).2
        | .stddev => Float.sqrt (welford vs).2
        | .quantile => quantileOf q vs
        | _ => nan
      { labels := k, value := v : InstantSample }
    return .vector out

partial def evalCall (env : Env) (fn : String) (args : List PromExpr) (t : Int) : M Value := do
  let tsec := Float.ofInt t / 1000.0
  let mapVec (f : Float → Float) : M Value := do
    match args with
    | [a] =>
      let xs ← evalVec env a t
      return .vector (← checkUnique (xs.map fun i => { labels := i.labels.dropName, value := f i.value }))
    | _ => throw (.type s!"wrong number of arguments for {fn}")
  let rangeOut (a : PromExpr) (f : RangeArg → TimeSeries → Option Float) (keepName : Bool := false) : M Value := do
    let ra ← evalRange env a t
    let xs := ra.series.filterMap fun s =>
      (f ra s).map fun v => { labels := if keepName then s.labels else s.labels.dropName, value := v : InstantSample }
    return .vector (← checkUnique xs)
  match fn, args with
  | "time", [] => return .scalar tsec
  | "pi", [] => return .scalar 3.141592653589793
  | "vector", [a] => return .vector [{ labels := [], value := ← evalScalarArg env a t }]
  | "scalar", [a] =>
    let xs ← evalVec env a t
    return .scalar (match xs with | [x] => x.value | _ => nan)
  | "timestamp", [a] =>
    match stripParens a with
    | .vsel sel =>
      let ref := t - sel.offset
      let xs := (selectSeries sel.matchers env.series).filterMap fun s =>
        (lookbackSample s.samples ref env.lookback).map fun smp =>
          { labels := s.labels.dropName, value := Float.ofInt smp.ts / 1000.0 : InstantSample }
      return .vector (← checkUnique xs)
    | _ =>
      let xs ← evalVec env a t
      return .vector (← checkUnique (xs.map fun i => { labels := i.labels.dropName, value := tsec }))
  | "abs", _ => mapVec Float.abs
  | "ceil", _ => mapVec Float.ceil
  | "floor", _ => mapVec Float.floor
  | "exp", _ => mapVec Float.exp
  | "sqrt", _ => mapVec Float.sqrt
  | "ln", _ => mapVec Float.log
  | "log2", _ => mapVec Float.log2
  | "log10", _ => mapVec Float.log10
  | "sin", _ => mapVec Float.sin
  | "cos", _ => mapVec Float.cos
  | "tan", _ => mapVec Float.tan
  | "asin", _ => mapVec Float.asin
  | "acos", _ => mapVec Float.acos
  | "atan", _ => mapVec Float.atan
  | "sinh", _ => mapVec Float.sinh
  | "cosh", _ => mapVec Float.cosh
  | "tanh", _ => mapVec Float.tanh
  | "asinh", _ => mapVec Float.asinh
  | "acosh", _ => mapVec Float.acosh
  | "atanh", _ => mapVec Float.atanh
  | "rad", _ => mapVec fun x => x * 3.141592653589793 / 180.0
  | "deg", _ => mapVec fun x => x * 180.0 / 3.141592653589793
  | "sgn", _ => mapVec fun x => if x < 0.0 then -1.0 else if x > 0.0 then 1.0 else x
  | "round", [_] => mapVec fun x => Float.floor (x + 0.5)
  | "round", [a, n] =>
    let nearest ← evalScalarArg env n t
    let inv := 1.0 / nearest
    let xs ← evalVec env a t
    return .vector (← checkUnique (xs.map fun i =>
      { labels := i.labels.dropName, value := Float.floor (i.value * inv + 0.5) / inv }))
  | "clamp", [a, lo, hi] =>
    let l ← evalScalarArg env lo t
    let h ← evalScalarArg env hi t
    let xs ← evalVec env a t
    if h < l then return .vector []
    return .vector (← checkUnique (xs.map fun i =>
      { labels := i.labels.dropName, value := fmax l (fmin h i.value) }))
  | "clamp_min", [a, lo] =>
    let l ← evalScalarArg env lo t
    let xs ← evalVec env a t
    return .vector (← checkUnique (xs.map fun i =>
      { labels := i.labels.dropName, value := fmax l i.value }))
  | "clamp_max", [a, hi] =>
    let h ← evalScalarArg env hi t
    let xs ← evalVec env a t
    return .vector (← checkUnique (xs.map fun i =>
      { labels := i.labels.dropName, value := fmin h i.value }))
  | "sort", [a] | "sort_desc", [a] => evalAt env a t
  | "day_of_month", [] | "day_of_week", [] | "day_of_year", [] | "days_in_month", []
  | "hour", [] | "minute", [] | "month", [] | "year", [] =>
    return .vector [{ labels := [], value := dateFunc fn (Int.fdiv t 1000) }]
  | "day_of_month", [a] | "day_of_week", [a] | "day_of_year", [a] | "days_in_month", [a]
  | "hour", [a] | "minute", [a] | "month", [a] | "year", [a] =>
    let xs ← evalVec env a t
    return .vector (← checkUnique (xs.map fun i =>
      { labels := i.labels.dropName,
        value := dateFunc fn (if i.value.isNaN then 0 else i.value.toInt64.toInt) }))
  | "label_replace", [a, dst, repl, src, re] =>
    let .string d ← evalAt env dst t | throw (.type "label_replace expects string arguments")
    let .string r ← evalAt env repl t | throw (.type "label_replace expects string arguments")
    let .string s ← evalAt env src t | throw (.type "label_replace expects string arguments")
    let .string pat ← evalAt env re t | throw (.type "label_replace expects string arguments")
    let c ← match Regex.compile pat with
      | .ok c => pure c
      | .error _ => throw (.invalidArg s!"invalid regular expression in label_replace(): {pat}")
    if !validLabelName d then throw (.invalidArg s!"invalid destination label name in label_replace(): {d}")
    let xs ← evalVec env a t
    let ys := xs.map fun i =>
      let sv := i.labels.get s
      match Regex.fullMatch c sv with
      | some caps => { i with labels := i.labels.set d (Regex.expand c r sv caps) }
      | none => i
    return .vector (← checkUnique ys)
  | "label_join", a :: dst :: sep :: srcs =>
    let .string d ← evalAt env dst t | throw (.type "label_join expects string arguments")
    let .string sp ← evalAt env sep t | throw (.type "label_join expects string arguments")
    let mut names : List String := []
    for s in srcs do
      let .string n ← evalAt env s t | throw (.type "label_join expects string arguments")
      if !validLabelName n then throw (.invalidArg s!"invalid source label name in label_join(): {n}")
      names := names ++ [n]
    if !validLabelName d then throw (.invalidArg s!"invalid destination label name in label_join(): {d}")
    let xs ← evalVec env a t
    let ys := xs.map fun i =>
      { i with labels := i.labels.set d (sp.intercalate (names.map i.labels.get)) }
    return .vector (← checkUnique ys)
  | "absent", [a] =>
    let xs ← evalVec env a t
    return .vector (if xs.isEmpty then [{ labels := absentLabels a, value := 1.0 }] else [])
  | "absent_over_time", [a] =>
    let ra ← evalRange env a t
    return .vector (if ra.series.isEmpty then [{ labels := absentLabels a, value := 1.0 }] else [])
  | "histogram_quantile", [q, a] =>
    let qv ← evalScalarArg env q t
    let xs ← evalVec env a t
    let groups := xs.foldl (fun (acc : List (Labels × List (Float × Float))) i =>
      match parseFloat? (i.labels.get "le") with
      | none => acc
      | some ub =>
        if (i.labels.get "le").isEmpty then acc
        else
          let k := (i.labels.del "le").dropName
          if acc.any (·.1 == k) then acc.map fun (l, g) => if l == k then (l, g ++ [(ub, i.value)]) else (l, g)
          else acc ++ [(k, [(ub, i.value)])]) []
    let out := groups.map fun (k, bs) => { labels := k, value := bucketQuantile qv bs : InstantSample }
    return .vector (← checkUnique out)
  | "rate", [a] | "increase", [a] | "delta", [a] =>
    rangeOut a fun ra s =>
      let xs := s.samples.map fun p => (p.ts, p.v)
      Rate.extrapolatedRate (fn != "delta") (fn == "rate") ra.lo ra.hi ra.range xs
  | "irate", [a] | "idelta", [a] =>
    rangeOut a fun _ s =>
      match s.samples.reverse with
      | last :: prev :: _ =>
        let interval := last.ts - prev.ts
        if interval == 0 then none
        else if fn == "irate" then
          let d := if last.v < prev.v then last.v else last.v - prev.v
          some (d / (Float.ofInt interval / 1000.0))
        else some (last.v - prev.v)
      | _ => none
  | "deriv", [a] =>
    rangeOut a fun _ s =>
      match s.samples with
      | first :: _ :: _ => some (linearRegression s.samples first.ts).1
      | _ => none
  | "predict_linear", [a, k] =>
    let dur ← evalScalarArg env k t
    rangeOut a fun _ s =>
      match s.samples with
      | _ :: _ :: _ =>
        let (slope, intercept) := linearRegression s.samples t
        some (slope * dur + intercept)
      | _ => none
  | "changes", [a] =>
    rangeOut a fun _ s =>
      let vs := s.samples.map (·.v)
      let pairs := vs.zip vs.tail
      some (Float.ofNat (pairs.filter fun (p, c) => c != p && !(c.isNaN && p.isNaN)).length)
  | "resets", [a] =>
    rangeOut a fun _ s =>
      let vs := s.samples.map (·.v)
      let pairs := vs.zip vs.tail
      some (Float.ofNat (pairs.filter fun (p, c) => decide (c < p)).length)
  | "quantile_over_time", [q, a] =>
    let qv ← evalScalarArg env q t
    rangeOut a fun _ s => some (quantileOf qv (s.samples.map (·.v)))
  | "sum_over_time", [a] => rangeOut a fun _ s => some (kahanSum (s.samples.map (·.v)))
  | "avg_over_time", [a] =>
    rangeOut a fun _ s => some (mean (s.samples.map (·.v)))
  | "count_over_time", [a] => rangeOut a fun _ s => some (Float.ofNat s.samples.length)
  | "present_over_time", [a] => rangeOut a fun _ _ => some 1.0
  | "max_over_time", [a] =>
    rangeOut a fun _ s =>
      let vs := s.samples.map (·.v)
      some (vs.tail.foldl (fun m v => if m < v || m.isNaN then v else m) (vs.headD nan))
  | "min_over_time", [a] =>
    rangeOut a fun _ s =>
      let vs := s.samples.map (·.v)
      some (vs.tail.foldl (fun m v => if m > v || m.isNaN then v else m) (vs.headD nan))
  | "stdvar_over_time", [a] => rangeOut a fun _ s => some (welford (s.samples.map (·.v))).2
  | "stddev_over_time", [a] =>
    rangeOut a fun _ s => some (Float.sqrt (welford (s.samples.map (·.v))).2)
  | "last_over_time", [a] =>
    rangeOut a (keepName := true) fun _ s => (s.samples.getLast?.map (·.v))
  | _, _ =>
    if Parser.knownFunctions.contains fn then
      throw (.unsupported s!"function {fn} with {args.length} arguments")
    else throw (.parse s!"unknown function {fn}")
end

/-! ### Range queries -/

/-- Evaluates `e` at `start, start+step, ... ≤ end` and returns series sorted by labels. -/
def evalRangeQuery (env : Env) (e : PromExpr) (start stop step : Int) : M (List TimeSeries) := do
  if step ≤ 0 then throw (.invalidArg "zero or negative query resolution step widths are not accepted")
  let mut acc : List (Labels × Array Sample) := []
  let mut t := start
  let mut fuel := ((stop - start) / step).toNat + 1
  while fuel > 0 && t ≤ stop do
    fuel := fuel - 1
    match ← evalAt env e t with
    | .scalar v => acc := insertSeries acc [] { t := Int64.ofInt t, v }
    | .vector xs =>
      for i in xs do
        acc := insertSeries acc i.labels { t := Int64.ofInt t, v := i.value }
    | .string _ => throw (.type "invalid expression type \"string\" for range query, must be Scalar or instant Vector")
    | .matrix _ => throw (.type "invalid expression type \"range vector\" for range query, must be Scalar or instant Vector")
    t := t + step
  let sorted := acc.toArray.qsort (fun a b => Labels.lt a.1 b.1) |>.toList
  return sorted.map fun (l, a) => { labels := l, samples := a.toList }

end PromQL
