import PromQL.UnicodeTables

/-! A small backtracking regular-expression engine implementing the RE2 subset needed by
PromQL: literals, `.` (always dot-all, as Prometheus wraps patterns in `^(?s:...)$`), classes,
`\d \w \s`, groups (capturing / non-capturing / named), alternation, greedy and lazy
quantifiers and `{n,m}` repetition. Matching is leftmost-first, like RE2. -/

namespace PromQL.Regex

open PromQL

inductive Re where
  | lit (c : Char)
  | any
  | cls (neg : Bool) (ranges : List (Char × Char))
  | bol
  | eol
  | cat (rs : List Re)
  | alt (rs : List Re)
  | rep (r : Re) (min : Nat) (max : Option Nat) (greedy : Bool)
  | grp (idx : Nat) (r : Re)

structure Compiled where
  re : Re
  nGroups : Nat
  names : List (String × Nat)

private structure PState where
  cs : Array Char
  pos : Nat := 0
  nGroups : Nat := 0
  names : List (String × Nat) := []

private abbrev P := StateT PState (Except String)

private def peek : P (Option Char) := do
  let s ← get
  return s.cs[s.pos]?

private def advance : P Unit := modify fun s => { s with pos := s.pos + 1 }

private def digitRanges : List (Char × Char) := [('0', '9')]
private def wordRanges : List (Char × Char) := [('0', '9'), ('A', 'Z'), ('a', 'z'), ('_', '_')]
private def spaceRanges : List (Char × Char) := [(' ', ' '), ('\t', '\r')]

private def negateRanges (rs : List (Char × Char)) : List (Char × Char) :=
  let sorted := rs.toArray.qsort (fun a b => a.1 < b.1) |>.toList
  let rec go (next : Nat) (xs : List (Char × Char)) (acc : List (Char × Char)) : List (Char × Char) :=
    match xs with
    | [] => if next ≤ 0x10FFFF then acc ++ [(Char.ofNat next, Char.ofNat 0x10FFFF)] else acc
    | (lo, hi) :: t =>
      let acc := if lo.toNat > next then acc ++ [(Char.ofNat next, Char.ofNat (lo.toNat - 1))] else acc
      go (max next (hi.toNat + 1)) t acc
  termination_by xs.length
  go 0 sorted []

private def hexVal (c : Char) : Option Nat :=
  if c.isDigit then some (c.toNat - 48)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 87)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 55)
  else none

private def classEscape? (c : Char) : Option (Bool × List (Char × Char)) :=
  match c with
  | 'd' => some (false, digitRanges)
  | 'D' => some (true, digitRanges)
  | 'w' => some (false, wordRanges)
  | 'W' => some (true, wordRanges)
  | 's' => some (false, spaceRanges)
  | 'S' => some (true, spaceRanges)
  | _ => none

private def simpleEscape? (c : Char) : Option Char :=
  match c with
  | 'n' => some '\n' | 't' => some '\t' | 'r' => some '\r'
  | 'f' => some '\x0c' | 'v' => some '\x0b' | 'a' => some '\x07'
  | _ => none

private def failP {α} (msg : String) : P α := throw s!"error parsing regexp: {msg}"

private def parseHexEscape : P Char := do
  let c? ← peek
  match c? with
  | some '{' =>
    advance
    let rec loop (fuel : Nat) (acc : Nat) : P Nat := do
      match fuel with
      | 0 => failP "invalid escape sequence"
      | fuel + 1 =>
        let c? ← peek
        match c? with
        | some '}' => advance; return acc
        | some c =>
          match hexVal c with
          | some v => advance; loop fuel (acc * 16 + v)
          | none => failP "invalid escape sequence"
        | none => failP "invalid escape sequence"
    let n ← loop 8 0
    if n > 0x10FFFF then failP "invalid escape sequence" else return Char.ofNat n
  | some a =>
    advance
    let b? ← peek
    match hexVal a, b? >>= hexVal with
    | some x, some y => advance; return Char.ofNat (x * 16 + y)
    | _, _ => failP "invalid escape sequence"
  | none => failP "invalid escape sequence"

/-- Parses the character after a backslash (outside or inside a class). -/
private def parseEscape (inClass : Bool) : P (Sum Char (Bool × List (Char × Char))) := do
  let c? ← peek
  match c? with
  | none => failP "trailing backslash at end of expression"
  | some c =>
    advance
    match classEscape? c with
    | some r => return .inr r
    | none =>
      match simpleEscape? c with
      | some r => return .inl r
      | none =>
        if c == 'x' then return .inl (← parseHexEscape)
        else if c.isAlphanum && !(inClass && c == 'b') then failP s!"invalid escape sequence: `\\{c}`"
        else return .inl c

private def parseClass : P Re := do
  let c? ← peek
  let neg := c? == some '^'
  if neg then advance
  let rec loop (fuel : Nat) (first : Bool) (acc : List (Char × Char)) : P (List (Char × Char)) := do
    match fuel with
    | 0 => failP "missing closing ]"
    | fuel + 1 =>
      let c? ← peek
      match c? with
      | none => failP "missing closing ]"
      | some ']' => if first then advance; loop fuel false (acc ++ [(']', ']')]) else advance; return acc
      | some '[' =>
        let s ← get
        if s.cs[s.pos + 1]? == some ':' then
          let rest := (s.cs.toList.drop (s.pos + 2))
          let name := (rest.takeWhile (· != ':'))
          let after := rest.drop name.length
          match after with
          | ':' :: ']' :: _ =>
            let nm := String.ofList name
            let (n, nameNeg) := if nm.startsWith "^" then (nm.drop 1, true) else (nm, false)
            let rs? : Option (List (Char × Char)) :=
              match n.toString with
              | "alpha" => some [('A', 'Z'), ('a', 'z')]
              | "digit" => some digitRanges
              | "alnum" => some [('0', '9'), ('A', 'Z'), ('a', 'z')]
              | "upper" => some [('A', 'Z')]
              | "lower" => some [('a', 'z')]
              | "space" => some spaceRanges
              | "word" => some wordRanges
              | "punct" => some [('!', '/'), (':', '@'), ('[', '`'), ('{', '~')]
              | "xdigit" => some [('0', '9'), ('A', 'F'), ('a', 'f')]
              | _ => none
            match rs? with
            | some rs =>
              modify fun s => { s with pos := s.pos + name.length + 4 }
              loop fuel false (acc ++ (if nameNeg then negateRanges rs else rs))
            | none => failP "invalid character class range"
          | _ => advance; loop fuel false (acc ++ [('[', '[')])
        else
          advance; loop fuel false (acc ++ [('[', '[')])
      | some c =>
        advance
        let lo? : Sum Char (Bool × List (Char × Char)) ←
          if c == '\\' then parseEscape true else pure (.inl c)
        match lo? with
        | .inr (n, rs) => loop fuel false (acc ++ (if n then negateRanges rs else rs))
        | .inl lo =>
          let s ← get
          if s.cs[s.pos]? == some '-' && s.cs[s.pos + 1]? != some ']' && s.cs[s.pos + 1]?.isSome then
            advance
            let h ← peek
            match h with
            | some hc =>
              advance
              let hi? : Sum Char (Bool × List (Char × Char)) ←
                if hc == '\\' then parseEscape true else pure (.inl hc)
              match hi? with
              | .inl hi =>
                if hi < lo then failP "invalid character class range"
                else loop fuel false (acc ++ [(lo, hi)])
              | .inr _ => failP "invalid character class range"
            | none => failP "missing closing ]"
          else loop fuel false (acc ++ [(lo, lo)])
  let s ← get
  let rs ← loop (s.cs.size + 2) true []
  return .cls neg rs

private def parseInt? : P (Option Nat) := do
  let rec go (fuel : Nat) (acc : Option Nat) : P (Option Nat) := do
    match fuel with
    | 0 => return acc
    | fuel + 1 =>
      let c? ← peek
      match c? with
      | some c =>
        if c.isDigit then advance; go fuel (some ((acc.getD 0) * 10 + (c.toNat - 48))) else return acc
      | none => return acc
  go 10 none

mutual
  private partial def parseAlt : P Re := do
    let first ← parseCat
    let rec more (acc : List Re) : P (List Re) := do
      if (← peek) == some '|' then
        advance
        let r ← parseCat
        more (acc ++ [r])
      else return acc
    let alts ← more [first]
    return if alts.length == 1 then first else .alt alts

  private partial def parseCat : P Re := do
    let rec loop (acc : List Re) : P (List Re) := do
      let c? ← peek
      match c? with
      | none | some '|' | some ')' => return acc
      | _ =>
        let atom ← parseRepeat
        loop (acc ++ [atom])
    let items ← loop []
    return .cat items

  private partial def parseRepeat : P Re := do
    let atom ← parseAtom
    let rec quant (a : Re) (fuel : Nat) : P Re := do
      match fuel with
      | 0 => return a
      | fuel + 1 =>
        let c? ← peek
        let q : Option (Nat × Option Nat) ←
          match c? with
          | some '*' => advance; pure (some (0, none))
          | some '+' => advance; pure (some (1, none))
          | some '?' => advance; pure (some (0, some 1))
          | some '{' =>
            let saved ← get
            advance
            let lo ← parseInt?
            match lo with
            | none => set saved; pure none
            | some lo =>
              let c2 ← peek
              match c2 with
              | some '}' => advance; pure (some (lo, some lo))
              | some ',' =>
                advance
                let hi ← parseInt?
                if (← peek) == some '}' then
                  advance
                  pure (some (lo, hi))
                else set saved; pure none
              | _ => set saved; pure none
          | _ => pure none
        match q with
        | none => return a
        | some (lo, hi) =>
          if lo > 1000 || (hi.getD 0) > 1000 then failP "invalid repeat count"
          else if hi.any (· < lo) then failP "invalid repeat count"
          else
            match a with
            | .bol | .eol => failP "invalid nested repetition operator"
            | _ => pure ()
            let lazy := (← peek) == some '?'
            if lazy then advance
            quant (.rep a lo hi (!lazy)) fuel
    -- a repeat applied to a repeat (`a**`) is rejected by RE2
    let r ← quant atom 1
    let c? ← peek
    match c? with
    | some '*' | some '+' | some '?' => failP "invalid nested repetition operator"
    | _ => return r

  private partial def parseAtom : P Re := do
    let c? ← peek
    match c? with
    | none => failP "unexpected end"
    | some c =>
      advance
      match c with
      | '(' =>
        let c2 ← peek
        if c2 == some '?' then
          advance
          let c3 ← peek
          match c3 with
          | some ':' =>
            advance
            let r ← parseAlt
            if (← peek) == some ')' then advance; return r else failP "missing closing )"
          | some 'P' | some '<' =>
            if c3 == some 'P' then advance
            if (← peek) != some '<' then failP "invalid named capture"
            advance
            let s ← get
            let nameChars := (s.cs.toList.drop s.pos).takeWhile (· != '>')
            let afterPos := s.pos + nameChars.length
            if s.cs[afterPos]? != some '>' || nameChars.isEmpty
                || !nameChars.all (fun ch => ch == '_' || (ch.toNat < 128 && ch.isAlphanum)) then
              failP "invalid named capture"
            let idx := s.nGroups + 1
            set { s with pos := afterPos + 1, nGroups := idx, names := s.names ++ [(String.ofList nameChars, idx)] }
            let r ← parseAlt
            if (← peek) == some ')' then advance; return .grp idx r else failP "missing closing )"
          | _ => failP "invalid or unsupported Perl syntax"
        else
          let s ← get
          let idx := s.nGroups + 1
          set { s with nGroups := idx }
          let r ← parseAlt
          if (← peek) == some ')' then advance; return .grp idx r else failP "missing closing )"
      | '[' => parseClass
      | '.' => return .any
      | '^' => return .bol
      | '$' => return .eol
      | '\\' =>
        match ← parseEscape false with
        | .inl ch => return .lit ch
        | .inr (n, rs) => return .cls n rs
      | '*' | '+' | '?' => failP "missing argument to repetition operator"
      | ')' => failP "unexpected )"
      | _ => return .lit c
end

def compile (pattern : String) : Except String Compiled := do
  let (re, st) ← (do
      let r ← parseAlt
      if (← peek).isSome then failP "unexpected )" else pure r).run { cs := pattern.toList.toArray }
  return { re, nGroups := st.nGroups, names := st.names }

abbrev Caps := Array (Option (Nat × Nat))

private def inRanges (c : Char) (rs : List (Char × Char)) : Bool :=
  rs.any fun (lo, hi) => lo ≤ c && c ≤ hi

private partial def m (cs : Array Char) (r : Re) (pos : Nat) (caps : Caps)
    (k : Nat → Caps → Option Caps) : Option Caps :=
  match r with
  | .lit c => if cs[pos]? == some c then k (pos + 1) caps else none
  | .any => if pos < cs.size then k (pos + 1) caps else none
  | .cls neg rs =>
    match cs[pos]? with
    | some c => if inRanges c rs != neg then k (pos + 1) caps else none
    | none => none
  | .bol => if pos == 0 then k pos caps else none
  | .eol => if pos == cs.size then k pos caps else none
  | .cat rs => mCat cs rs pos caps k
  | .alt rs => rs.findSome? fun r' => m cs r' pos caps k
  | .grp idx r' =>
    m cs r' pos caps fun p c => k p (c.set! idx (some (pos, p)))
  | .rep r' lo hi greedy => mRep cs r' lo hi greedy 0 pos caps k
where
  mCat (cs : Array Char) (rs : List Re) (pos : Nat) (caps : Caps) (k : Nat → Caps → Option Caps) :
      Option Caps :=
    match rs with
    | [] => k pos caps
    | r :: rest => m cs r pos caps fun p c => mCat cs rest p c k
  mRep (cs : Array Char) (r : Re) (lo : Nat) (hi : Option Nat) (greedy : Bool) (count : Nat)
      (pos : Nat) (caps : Caps) (k : Nat → Caps → Option Caps) : Option Caps :=
    let canMore := hi.all (count < ·)
    let more : Unit → Option Caps := fun _ =>
      if canMore then
        m cs r pos caps fun p c =>
          if p == pos && count ≥ lo then none else mRep cs r lo hi greedy (count + 1) p c k
      else none
    if count < lo then more ()
    else if greedy then (more ()).orElse fun _ => k pos caps
    else (k pos caps).orElse fun _ => more ()

/-- Full-string match; returns capture spans (group 0 is the whole string). -/
def fullMatch (c : Compiled) (s : String) : Option Caps :=
  let cs := s.toList.toArray
  let caps0 : Caps := (Array.replicate (c.nGroups + 1) none)
  m cs c.re 0 caps0 (fun p caps => if p == cs.size then some (caps.set! 0 (some (0, p))) else none)

def matchesFull (c : Compiled) (s : String) : Bool := (fullMatch c s).isSome

/-- Characters of a `$name` reference: Go's `regexp.extract` accepts Unicode letters, Unicode
digits and `_` (not just ASCII). -/
private def isNameChar (c : Char) : Bool := c == '_' || goIsLetter c || goIsDigit c

/-- Go's `regexp.extract`: parses the text after a `$` as `name` or `{name}`. Returns the name, its
group number (`none` unless it is a decimal number without leading zeros and below 1e8) and the
rest of the template, or `none` when the reference is malformed. -/
private def extract (s : List Char) : Option (String × Option Nat × List Char) :=
  match s with
  | [] => none
  | _ =>
    let (brace, body) := match s with | '{' :: t => (true, t) | _ => (false, s)
    let nameChars := body.takeWhile isNameChar
    if nameChars.isEmpty then none
    else
      let after := body.drop nameChars.length
      let rest? : Option (List Char) :=
        if brace then (match after with | '}' :: t => some t | _ => none) else some after
      match rest? with
      | none => none
      | some rest =>
        let num : Option Nat := Id.run do
          let mut n := 0
          for c in nameChars do
            if !('0' ≤ c && c ≤ '9') || n ≥ 100000000 then return none
            n := n * 10 + (c.toNat - 48)
          return some n
        let num := if nameChars.head? == some '0' && nameChars.length > 1 then none else num
        some (String.ofList nameChars, num, rest)

/-- Go's `Regexp.ExpandString` template expansion (`$1`, `${1}`, `$name`, `${name}`, `$$`); a `$`
that does not start a valid reference is copied literally. -/
def expand (c : Compiled) (tmpl : String) (src : String) (caps : Caps) : String :=
  let cs := src.toList.toArray
  let group (idx : Nat) : Option String :=
    match caps[idx]? with
    | some (some (a, b)) => some (String.ofList (cs.extract a b).toList)
    | _ => none
  let rec go (fuel : Nat) (t : List Char) (acc : String) : String :=
    match fuel with
    | 0 => acc ++ String.ofList t
    | fuel + 1 =>
      let before := t.takeWhile (· != '$')
      let acc := acc ++ String.ofList before
      match t.drop before.length with
      | [] => acc
      | _ :: after =>
        match after with
        | '$' :: after' => go fuel after' (acc.push '$')
        | _ =>
          match extract after with
          | none => go fuel after (acc.push '$')
          | some (name, num, rest) =>
            let text : String :=
              match num with
              | some n => (group n).getD ""
              | none => ((c.names.filter (·.1 == name)).findSome? fun (_, i) => group i).getD ""
            go fuel rest (acc ++ text)
  go (tmpl.length + 1) tmpl.toList ""

end PromQL.Regex
