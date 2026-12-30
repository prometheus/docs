import PromQL.Syntax
import PromQL.Regex

/-! Lexer and recursive-descent parser for PromQL. -/

namespace PromQL.Parser

open PromQL.Regex

inductive Tok where
  | num (v : Float)
  | dur (ms : Int)
  | str (s : String)
  | ident (s : String)
  | punct (s : String)
  | eof

/-- Marker used for bytes that are not valid UTF-8 (e.g. the `\xff` escape). -/
def invalidByteMarker : Char := Char.ofNat 0x10FFFF

private def isIdentStart (c : Char) : Bool := c.isAlpha || c == '_' || c == ':'
private def isIdentChar (c : Char) : Bool := c.isAlphanum || c == '_' || c == ':'

private def hexDigit? (c : Char) : Option Nat :=
  if c.isDigit then some (c.toNat - 48)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 87)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 55)
  else none

/-- Parses a Prometheus duration such as `1h30m` or `500ms` into milliseconds. -/
partial def parseDuration? (s : String) : Option Int :=
  let rec go (cs : List Char) (acc : Int) (any : Bool) : Option Int :=
    match cs with
    | [] => if any then some acc else none
    | _ =>
      let digits := cs.takeWhile Char.isDigit
      let rest := cs.drop digits.length
      if digits.isEmpty then none
      else
        let n : Int := digits.foldl (fun a c => a * 10 + (c.toNat - 48 : Nat)) 0
        match rest with
        | 'm' :: 's' :: t => go t (acc + n) true
        | 's' :: t => go t (acc + n * 1000) true
        | 'm' :: t => go t (acc + n * 60000) true
        | 'h' :: t => go t (acc + n * 3600000) true
        | 'd' :: t => go t (acc + n * 86400000) true
        | 'w' :: t => go t (acc + n * 604800000) true
        | 'y' :: t => go t (acc + n * 31536000000) true
        | _ => none
  go s.toList 0 false

private partial def lexString (q : Char) (cs : List Char) (acc : String) :
    Except String (String × List Char) :=
  match cs with
  | [] => throw "unterminated quoted string"
  | c :: t =>
    if c == q then pure (acc, t)
    else if c == '\\' && q != '`' then
      match t with
      | [] => throw "escape sequence not terminated"
      | e :: t' =>
        let simple (r : Char) := lexString q t' (acc.push r)
        match e with
        | 'n' => simple '\n' | 't' => simple '\t' | 'r' => simple '\r'
        | 'a' => simple '\x07' | 'b' => simple '\x08' | 'f' => simple '\x0c' | 'v' => simple '\x0b'
        | '\\' => simple '\\' | '"' => simple '"' | '\'' => simple '\''
        | 'x' =>
          match t' with
          | a :: b :: t'' =>
            match hexDigit? a, hexDigit? b with
            | some x, some y =>
              let v := x * 16 + y
              lexString q t'' (acc.push (if v < 128 then Char.ofNat v else invalidByteMarker))
            | _, _ => throw "illegal character in escape sequence"
          | _ => throw "escape sequence not terminated"
        | 'u' | 'U' =>
          let n := if e == 'u' then 4 else 8
          let ds := t'.take n
          if ds.length == n && ds.all (hexDigit?  · |>.isSome) then
            let v := ds.foldl (fun a c => a * 16 + (hexDigit? c).getD 0) 0
            if v > 0x10FFFF then throw "escape sequence is an invalid Unicode code point"
            else lexString q (t'.drop n) (acc.push (Char.ofNat v))
          else throw "illegal character in escape sequence"
        | _ =>
          if e.isDigit then
            match t' with
            | a :: b :: t'' =>
              if a.isDigit && b.isDigit then
                let v := (e.toNat - 48) * 64 + (a.toNat - 48) * 8 + (b.toNat - 48)
                lexString q t'' (acc.push (if v < 128 then Char.ofNat v else invalidByteMarker))
              else throw "illegal character in escape sequence"
            | _ => throw "escape sequence not terminated"
          else throw s!"unknown escape sequence {e.toString.quote}"
    else lexString q t (acc.push c)

private def scanNumberRun (cs : List Char) : List Char × List Char :=
  let hex := match cs with | '0' :: x :: _ => x == 'x' || x == 'X' | _ => false
  let rec go (cs : List Char) (prev : Char) (acc : List Char) (fuel : Nat) : List Char × List Char :=
    match fuel, cs with
    | 0, _ => (acc.reverse, cs)
    | _, [] => (acc.reverse, [])
    | fuel + 1, c :: t =>
      if c.isAlphanum || c == '.' || c == '_' then go t c (c :: acc) fuel
      else if !hex && (c == '+' || c == '-') && (prev == 'e' || prev == 'E') && (t.head?.map Char.isDigit |>.getD false)
      then go t c (c :: acc) fuel
      else (acc.reverse, cs)
  go cs ' ' [] (cs.length + 1)

partial def lex (cs : List Char) (acc : Array Tok) (depth : Nat := 0) : Except String (Array Tok) :=
  match cs with
  | [] => pure (acc.push .eof)
  | c :: t =>
    if c.isWhitespace then lex t acc depth
    else if c == '#' then lex (t.dropWhile (· != '\n')) acc depth
    else if c == '"' || c == '\'' || c == '`' then do
      let (s, rest) ← lexString c t ""
      lex rest (acc.push (.str s)) depth
    else if c.isDigit || (c == '.' && (t.head?.map Char.isDigit |>.getD false)) then do
      let (run, rest) := scanNumberRun cs
      let s := String.ofList run
      match parseDuration? s with
      | some d => lex rest (acc.push (.dur d)) depth
      | none =>
        match parseFloat? s with
        | some v => lex rest (acc.push (.num v)) depth
        | none => throw s!"bad number or duration syntax: {s}"
    else if isIdentStart c && !(c == ':' && depth > 0) then
      let name := cs.takeWhile isIdentChar
      lex (cs.drop name.length) (acc.push (.ident (String.ofList name))) depth
    else
      let two := match cs with | a :: b :: _ => String.ofList [a, b] | _ => ""
      if ["==", "!=", "=~", "!~", "<=", ">="].contains two then lex (cs.drop 2) (acc.push (.punct two)) depth
      else if "(){}[],:=+-*/%^<>@".contains c then
        let depth := if c == '[' then depth + 1 else if c == ']' then depth - 1 else depth
        lex t (acc.push (.punct c.toString)) depth
      else throw s!"unexpected character: {c.toString.quote}"

structure PS where
  toks : Array Tok
  pos : Nat := 0

abbrev P := StateT PS (Except String)

private def peekTok : P Tok := do
  let s ← get
  return s.toks[s.pos]?.getD .eof

private def peekTok2 : P Tok := do
  let s ← get
  return s.toks[s.pos + 1]?.getD .eof

private def next : P Tok := do
  let t ← peekTok
  modify fun s => { s with pos := s.pos + 1 }
  return t

private def isPunct (t : Tok) (p : String) : Bool := match t with | .punct q => q == p | _ => false
private def isKw (t : Tok) (k : String) : Bool := match t with | .ident q => q.toLower == k | _ => false

private def expectPunct (p : String) : P Unit := do
  let t ← next
  if isPunct t p then pure () else throw s!"expected \"{p}\""

private def tokDesc : Tok → String
  | .num v => s!"number {formatFloat v}"
  | .dur _ => "duration"
  | .str s => s!"string {s.quote}"
  | .ident s => s!"identifier {s}"
  | .punct s => s!"\"{s}\""
  | .eof => "end of input"

def aggOp? (s : String) : Option AggOp :=
  match s.toLower with
  | "sum" => some .sum | "avg" => some .avg | "min" => some .min | "max" => some .max
  | "count" => some .count | "group" => some .group | "stddev" => some .stddev
  | "stdvar" => some .stdvar | "topk" => some .topk | "bottomk" => some .bottomk
  | "quantile" => some .quantile | "count_values" => some .countValues
  | _ => none

def knownFunctions : List String :=
  ["abs", "absent", "absent_over_time", "acos", "acosh", "asin", "asinh", "atan", "atanh",
   "avg_over_time", "ceil", "changes", "clamp", "clamp_max", "clamp_min", "cos", "cosh",
   "count_over_time", "day_of_month", "day_of_week", "day_of_year", "days_in_month", "deg",
   "delta", "deriv", "exp", "floor", "histogram_quantile", "hour", "idelta",
   "increase", "irate", "label_join", "label_replace", "last_over_time", "ln", "log10", "log2",
   "max_over_time", "min_over_time", "minute", "month", "pi", "predict_linear",
   "present_over_time", "quantile_over_time", "rad", "rate", "resets", "round", "scalar",
   "sgn", "sin", "sinh", "sqrt", "stddev_over_time", "stdvar_over_time", "sum_over_time",
   "tan", "tanh", "time", "timestamp", "vector", "year", "sort", "sort_desc",
   "sort_by_label", "sort_by_label_desc", "double_exponential_smoothing", "holt_winters"]

private def compileMatcher (m : Matcher) : Except String Unit :=
  match m.op with
  | .re | .nre => (compile m.value).map (fun _ => ())
  | _ => pure ()

private def matchesEmpty (m : Matcher) : Bool :=
  match m.op with
  | .eq => m.value.isEmpty
  | .ne => !m.value.isEmpty
  | .re => match compile m.value with | .ok c => matchesFull c "" | .error _ => false
  | .nre => match compile m.value with | .ok c => !matchesFull c "" | .error _ => false

private def mkSelector (name : Option String) (ms : List Matcher) : P Selector := do
  let hasName := ms.any (·.name == metricName)
  if name.isSome && hasName then throw "metric name must not be set twice"
  for m in ms do
    match compileMatcher m with
    | .ok _ => pure ()
    | .error e => throw e
  let all := match name with
    | some n => { name := metricName, op := .eq, value := n : Matcher } :: ms
    | none => ms
  if all.all matchesEmpty then
    throw "vector selector must contain at least one non-empty matcher"
  return { matchers := all }

private def parseLabelNameTok : P String := do
  match ← next with
  | .ident s => pure s
  | .str s => pure s
  | t => throw s!"unexpected {tokDesc t}, expected label name"

private def parseLabelList : P (List String) := do
  expectPunct "("
  let rec loop (fuel : Nat) (acc : List String) : P (List String) := do
    match fuel with
    | 0 => throw "label list too long"
    | fuel + 1 =>
      let t ← peekTok
      if isPunct t ")" then
        let _ ← next; return acc
      else
        let n ← parseLabelNameTok
        let t2 ← peekTok
        if isPunct t2 "," then
          let _ ← next
          loop fuel (acc ++ [n])
        else
          expectPunct ")"
          return acc ++ [n]
  loop 10000 []

private def parseMatchers : P (List Matcher) := do
  expectPunct "{"
  let rec loop (fuel : Nat) (acc : List Matcher) : P (List Matcher) := do
    match fuel with
    | 0 => throw "too many matchers"
    | fuel + 1 =>
      if isPunct (← peekTok) "}" then
        let _ ← next; return acc
      else
        let n ← parseLabelNameTok
        let op ← do
          match ← next with
          | .punct "=" => pure MatchOp.eq
          | .punct "!=" => pure .ne
          | .punct "=~" => pure .re
          | .punct "!~" => pure .nre
          | t => throw s!"unexpected {tokDesc t} in label matching, expected label matching operator"
        let v ← do
          match ← next with
          | .str s => pure s
          | t => throw s!"unexpected {tokDesc t}, expected string"
        let acc := acc ++ [{ name := n, op, value := v : Matcher }]
        if isPunct (← peekTok) "," then
          let _ ← next
          loop fuel acc
        else
          expectPunct "}"
          return acc
  loop 10000 []

private def parseDurTok : P Int := do
  match ← next with
  | .dur d => pure d
  | .num v => if v == v.floor && v ≥ 0.0 then pure ((v * 1000.0).toUInt64.toNat : Int) else throw "bad duration"
  | t => throw s!"unexpected {tokDesc t}, expected duration"

private def binOpOf (t : Tok) : Option (BinOp × Nat) :=
  match t with
  | .punct "+" => some (.add, 4) | .punct "-" => some (.sub, 4)
  | .punct "*" => some (.mul, 5) | .punct "/" => some (.div, 5) | .punct "%" => some (.mod, 5)
  | .punct "^" => some (.pow, 6)
  | .punct "==" => some (.eql, 3) | .punct "!=" => some (.neq, 3)
  | .punct "<" => some (.lss, 3) | .punct ">" => some (.gtr, 3)
  | .punct "<=" => some (.lte, 3) | .punct ">=" => some (.gte, 3)
  | .ident s =>
    match s.toLower with
    | "and" => some (.and, 2) | "unless" => some (.unless, 2) | "or" => some (.or, 1)
    | "atan2" => some (.atan2, 5)
    | _ => none
  | _ => none

private def applyOffset (e : PromExpr) (d : Int) : P PromExpr :=
  match e with
  | .vsel s => pure (.vsel { s with offset := d })
  | .msel s r => pure (.msel { s with offset := d } r)
  | .subquery x r st _ => pure (.subquery x r st d)
  | _ => throw "offset modifier must be preceded by an instant selector vector or range vector selector or a subquery"

mutual
  partial def parseExpr (minPrec : Nat) : P PromExpr := do
    let mut lhs ← parseUnary
    let mut fuel := 100000
    while fuel > 0 do
      fuel := fuel - 1
      let t ← peekTok
      match binOpOf t with
      | some (op, prec) =>
        if prec < minPrec || op == .pow then fuel := 0
        else
          let _ ← next
          let mut boolMod := false
          if isKw (← peekTok) "bool" then
            if !op.isComparison then throw "bool modifier can only be used on comparison operators"
            let _ ← next
            boolMod := true
          let mut vm : VectorMatching := {}
          if op.isSet then vm := { vm with card := .manyToMany }
          let t2 ← peekTok
          if isKw t2 "on" || isKw t2 "ignoring" then
            let _ ← next
            let ls ← parseLabelList
            vm := { vm with on := isKw t2 "on", labels := ls }
          let t3 ← peekTok
          if isKw t3 "group_left" || isKw t3 "group_right" then
            if op.isSet then throw "no grouping allowed for set operations"
            let _ ← next
            let inc ← if isPunct (← peekTok) "(" then parseLabelList else pure []
            if vm.on then
              match inc.find? (vm.labels.contains ·) with
              | some l => throw s!"label \"{l}\" must not occur in ON and GROUP clause at once"
              | none => pure ()
            vm := { vm with card := if isKw t3 "group_left" then .manyToOne else .oneToMany, includeLabels := inc }
          let rhs ← parseExpr (prec + 1)
          lhs := .binary op boolMod vm lhs rhs
      | none => fuel := 0
    return lhs

  partial def parseUnary : P PromExpr := do
    let t ← peekTok
    if isPunct t "-" then
      let _ ← next
      let e ← parseUnary
      return .unary true e
    else if isPunct t "+" then
      let _ ← next
      let e ← parseUnary
      return .unary false e
    else parsePow

  partial def parsePow : P PromExpr := do
    let base ← parsePostfix
    if isPunct (← peekTok) "^" then
      let _ ← next
      let mut boolMod := false
      if isKw (← peekTok) "bool" then throw "bool modifier can only be used on comparison operators"
      let mut vm : VectorMatching := {}
      let t2 ← peekTok
      if isKw t2 "on" || isKw t2 "ignoring" then
        let _ ← next
        let ls ← parseLabelList
        vm := { vm with on := isKw t2 "on", labels := ls }
      let t3 ← peekTok
      if isKw t3 "group_left" || isKw t3 "group_right" then
        let _ ← next
        let inc ← if isPunct (← peekTok) "(" then parseLabelList else pure []
        if vm.on then
          match inc.find? (vm.labels.contains ·) with
          | some l => throw s!"label \"{l}\" must not occur in ON and GROUP clause at once"
          | none => pure ()
        vm := { vm with card := if isKw t3 "group_left" then .manyToOne else .oneToMany, includeLabels := inc }
      let rhs ← parseUnary
      return .binary .pow boolMod vm base rhs
    else return base

  partial def parsePostfix : P PromExpr := do
    let mut e ← parsePrimary
    let mut fuel := 1000
    while fuel > 0 do
      fuel := fuel - 1
      let t ← peekTok
      if isPunct t "[" then
        let _ ← next
        let r ← parseDurTok
        let t2 ← peekTok
        if isPunct t2 ":" then
          let _ ← next
          let st ← if isPunct (← peekTok) "]" then pure none else some <$> parseDurTok
          expectPunct "]"
          e := .subquery e r st 0
        else
          expectPunct "]"
          match e with
          | .vsel s => e := .msel s r
          | _ => throw "ranges only allowed for vector selectors"
      else if isKw t "offset" then
        let _ ← next
        let neg := isPunct (← peekTok) "-"
        if neg then let _ ← next
        let d ← parseDurTok
        e ← applyOffset e (if neg then -d else d)
      else if isPunct t "@" then throw "@ modifier is not supported"
      else fuel := 0
    return e

  partial def parseArgs : P (List PromExpr) := do
    expectPunct "("
    if isPunct (← peekTok) ")" then
      let _ ← next
      return []
    let mut args := #[]
    let mut fuel := 10000
    while fuel > 0 do
      fuel := fuel - 1
      let a ← parseExpr 1
      args := args.push a
      let t ← next
      if isPunct t ")" then fuel := 0
      else if isPunct t "," then
        if isPunct (← peekTok) ")" then
          let _ ← next
          fuel := 0
      else throw s!"unexpected {tokDesc t} in function call, expected \",\" or \")\""
    return args.toList

  partial def parsePrimary : P PromExpr := do
    let t ← next
    match t with
    | .num v => return .num v
    | .str s => return .str s
    | .dur _ => throw "unexpected duration"
    | .punct "(" =>
      let e ← parseExpr 1
      expectPunct ")"
      return .paren e
    | .punct "{" =>
      modify fun s => { s with pos := s.pos - 1 }
      let ms ← parseMatchers
      return .vsel (← mkSelector none ms)
    | .ident name =>
      let lower := name.toLower
      let nxt ← peekTok
      match aggOp? name with
      | some op =>
        if isPunct nxt "(" || isKw nxt "by" || isKw nxt "without" then
          parseAggregate op
        else parseVectorOrNumber name nxt
      | none =>
        if isPunct nxt "(" then
          if knownFunctions.contains lower then
            let args ← parseArgs
            return .call lower args
          else throw s!"unknown function with name \"{name}\""
        else parseVectorOrNumber name nxt
    | t => throw s!"unexpected {tokDesc t}"

  partial def parseVectorOrNumber (name : String) (nxt : Tok) : P PromExpr := do
    let lower := name.toLower
    if lower == "inf" then return .num posInf
    else if lower == "nan" then return .num nan
    else
      let ms ← if isPunct nxt "{" then parseMatchers else pure []
      return .vsel (← mkSelector (some name) ms)

  partial def parseGrouping : P (Option (Bool × List String)) := do
    let t ← peekTok
    if isKw t "by" || isKw t "without" then
      let _ ← next
      let ls ← parseLabelList
      return some (isKw t "without", ls)
    else return none

  partial def parseAggregate (op : AggOp) : P PromExpr := do
    let pre ← parseGrouping
    let args ← parseArgs
    let post ← if pre.isNone then parseGrouping else pure none
    let (without, grouping) := (pre <|> post).getD (false, [])
    match op with
    | .topk | .bottomk | .quantile | .countValues =>
      match args with
      | [p, e] => return .agg op (some p) e without grouping
      | _ => throw "wrong number of arguments for aggregate expression"
    | _ =>
      match args with
      | [e] => return .agg op none e without grouping
      | _ => throw "wrong number of arguments for aggregate expression"
end

def parse (input : String) : Except String PromExpr := do
  let toks ← lex input.toList #[]
  let (e, st) ← (do
      let e ← parseExpr 1
      match ← peekTok with
      | .eof => pure e
      | t => throw s!"unexpected {tokDesc t}").run { toks }
  let _ := st
  return e

end PromQL.Parser
