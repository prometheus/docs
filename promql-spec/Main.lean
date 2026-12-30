import Lean.Data.Json
import PromQL

open Lean PromQL

def parseValue (t : Int64) (j : Json) : Except String Sample :=
  match j with
  | .str s =>
    if s.toLower == "stale" then pure { t, v := nan, stale := true }
    else match parseFloat? s with
      | some v => pure { t, v }
      | none => throw s!"bad sample value {s}"
  | .num n => pure { t, v := n.toFloat }
  | _ => throw "bad sample value"

def parseSample (j : Json) : Except String Sample := do
  let arr ← j.getArr?
  match arr.toList with
  | [t, v] => parseValue (Int64.ofInt (← t.getInt?)) v
  | _ => throw "sample must be [timestamp_ms, value]"

def parseLabels (j : Json) : Except String Labels := do
  let o ← j.getObj?
  let l ← o.toList.mapM fun (k, v) => do pure (k, ← v.getStr?)
  pure (Labels.ofList l)

def parseSeries (j : Json) : Except String TimeSeries := do
  let labels ← parseLabels (← j.getObjVal? "labels")
  let samples ← (← (← j.getObjVal? "samples").getArr?).toList.mapM parseSample
  pure { labels, samples }

def labelsJson (ls : Labels) : Json :=
  Json.mkObj (ls.map fun (k, v) => (k, Json.str v))

def tsJson (ms : Int) : Json := Json.num ⟨ms, 3⟩

def seriesJson (s : TimeSeries) : Json :=
  Json.mkObj [("metric", labelsJson s.labels),
    ("values", Json.arr (s.samples.toArray.map fun p => Json.arr #[tsJson p.ts, Json.str (formatFloat p.v)]))]

def errType : EvalError → String
  | .parse _ => "bad_data"
  | _ => "execution"

def errorJson (e : EvalError) : Json :=
  Json.mkObj [("status", "error"), ("errorType", errType e), ("error", e.message)]

def runQuery (series : List TimeSeries) (q : Json) : Json :=
  let r : Except String Json := do
    let query ← (← q.getObjVal? "query").getStr?
    let start ← (← q.getObjVal? "start_ms").getInt?
    let stop ← (← q.getObjVal? "end_ms").getInt?
    let step ← (← q.getObjVal? "step_ms").getInt?
    let lookback := (q.getObjValAs? Int "lookback_ms").toOption.getD 300000
    match Parser.parse query with
    | .error m => pure (errorJson (.parse m))
    | .ok e =>
      match evalRangeQuery { series, lookback } e start stop step with
      | .error err => pure (errorJson err)
      | .ok res => pure (Json.mkObj [("status", "success"), ("resultType", "matrix"),
          ("result", Json.arr (res.toArray.map seriesJson))])
  match r with
  | .ok j => j
  | .error m => Json.mkObj [("status", "error"), ("errorType", "bad_input"), ("error", m)]

partial def readAll (h : IO.FS.Stream) (acc : String) : IO String := do
  let line ← h.getLine
  if line.isEmpty then pure acc else readAll h (acc ++ line)

def main (args : List String) : IO UInt32 := do
  let input ← match args with
    | [] | ["--eval"] => readAll (← IO.getStdin) ""
    | [path] => IO.FS.readFile path
    | _ => do IO.eprintln "usage: promql-spec [--eval | FILE]"; return 2
  let j ← match Json.parse input with
    | .ok j => pure j
    | .error e => do IO.eprintln s!"invalid JSON input: {e}"; return 2
  let series ← match (do
      let arr ← (← j.getObjVal? "series").getArr?
      arr.toList.mapM parseSeries : Except String (List TimeSeries)) with
    | .ok s => pure s
    | .error e => do IO.eprintln s!"invalid series: {e}"; return 2
  match j.getObjVal? "queries" with
  | .ok qs =>
    match qs.getArr? with
    | .ok arr => IO.println (Json.arr (arr.map (runQuery series))).compress
    | .error e => do IO.eprintln e; return 2
  | .error _ => IO.println (runQuery series j).compress
  return 0
