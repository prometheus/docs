import PromQL.Numeric

/-! Core data model: labels, samples, series, values and typed errors. -/

namespace PromQL

abbrev metricName : String := "__name__"

/-- A label set is a list of `(name, value)` pairs, strictly sorted by name, with no empty
values (an empty label value is equivalent to the label being absent). -/
abbrev Labels := List (String × String)

namespace Labels

def get (ls : Labels) (n : String) : String := (ls.lookup n).getD ""

def del (ls : Labels) (n : String) : Labels := ls.filter (·.1 != n)

def delAll (ls : Labels) (ns : List String) : Labels := ls.filter (fun p => !ns.contains p.1)

def keep (ls : Labels) (ns : List String) : Labels := ls.filter (fun p => ns.contains p.1)

/-- Inserts keeping the list sorted; an empty value deletes the label. -/
def set (ls : Labels) (n v : String) : Labels :=
  let rec ins : Labels → Labels
    | [] => if v.isEmpty then [] else [(n, v)]
    | (k, x) :: t =>
      if n < k then (if v.isEmpty then (k, x) :: t else (n, v) :: (k, x) :: t)
      else if n == k then (if v.isEmpty then t else (n, v) :: t)
      else (k, x) :: ins t
  ins ls

def dropName (ls : Labels) : Labels := ls.del metricName

/-- Canonicalises an arbitrary association list (later duplicates win). -/
def ofList (l : List (String × String)) : Labels := l.foldl (fun acc (k, v) => acc.set k v) []

/-- Lexicographic order, matching Prometheus' `labels.Compare`. -/
def compare : Labels → Labels → Ordering
  | [], [] => .eq
  | [], _ => .lt
  | _, [] => .gt
  | (k1, v1) :: t1, (k2, v2) :: t2 =>
    match Ord.compare k1 k2 with
    | .eq => match Ord.compare v1 v2 with | .eq => compare t1 t2 | o => o
    | o => o

def lt (a b : Labels) : Bool := compare a b == .lt

end Labels

/-- A raw sample: timestamp in milliseconds and a float. Lean's runtime canonicalises NaN
payloads (`Float.ofBits 0x7ff0000000000002` does not round-trip), so Prometheus' stale marker is
carried as an explicit flag; `Sample.ofBits` maps the stale bit pattern onto it. -/
structure Sample where
  t : Int64
  v : Float
  stale : Bool := false

def Sample.ofBits (t : Int64) (bits : UInt64) : Sample :=
  if (bits &&& 0x7ff7ffffffffffff) == staleNaNBits then { t, v := nan, stale := true }
  else { t, v := Float.ofBits bits }

def Sample.ts (s : Sample) : Int := s.t.toInt

structure TimeSeries where
  labels : Labels
  samples : List Sample

/-- One element of an instant vector. -/
structure InstantSample where
  labels : Labels
  value : Float

inductive EvalError where
  | parse (msg : String)
  | type (msg : String)
  | matching (msg : String)
  | duplicate (msg : String)
  | invalidArg (msg : String)
  | unsupported (msg : String)

instance : Inhabited EvalError := ⟨.parse ""⟩

def EvalError.message : EvalError → String
  | .parse m => s!"parse error: {m}"
  | .type m => s!"type error: {m}"
  | .matching m => s!"matching error: {m}"
  | .duplicate m => s!"vector cannot contain metrics with the same labelset: {m}"
  | .invalidArg m => s!"invalid argument: {m}"
  | .unsupported m => s!"unsupported: {m}"

/-- Result of evaluating an expression at a single timestamp. -/
inductive Value where
  | scalar (v : Float)
  | string (s : String)
  | vector (xs : List InstantSample)
  | matrix (xs : List TimeSeries)

abbrev EvalResult := Except EvalError Value

end PromQL
