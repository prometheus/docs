import PromQL.Model

namespace PromQL

inductive MatchOp where
  | eq | ne | re | nre
  deriving BEq, Repr

structure Matcher where
  name : String
  op : MatchOp
  value : String
  deriving BEq, Repr

inductive BinOp where
  | add | sub | mul | div | mod | pow | atan2
  | eql | neq | gtr | lss | gte | lte
  | and | or | unless
  deriving BEq, Repr

def BinOp.isComparison : BinOp → Bool
  | .eql | .neq | .gtr | .lss | .gte | .lte => true
  | _ => false

def BinOp.isSet : BinOp → Bool
  | .and | .or | .unless => true
  | _ => false

def BinOp.changesName (op : BinOp) : Bool := !op.isComparison && !op.isSet

inductive Card where
  | oneToOne | manyToOne | oneToMany | manyToMany
  deriving BEq, Repr

structure VectorMatching where
  card : Card := .oneToOne
  on : Bool := false
  labels : List String := []
  includeLabels : List String := []
  deriving Repr

inductive AggOp where
  | sum | avg | min | max | count | group | stddev | stdvar
  | topk | bottomk | quantile | countValues
  deriving BEq, Repr

structure Selector where
  matchers : List Matcher
  offset : Int := 0
  deriving Repr

/-- PromQL expressions. Durations are in milliseconds. -/
inductive PromExpr where
  | num (v : Float)
  | str (s : String)
  | vsel (sel : Selector)
  | msel (sel : Selector) (range : Int)
  | subquery (e : PromExpr) (range : Int) (step : Option Int) (offset : Int)
  | unary (neg : Bool) (e : PromExpr)
  | binary (op : BinOp) (boolMod : Bool) (m : VectorMatching) (l r : PromExpr)
  | agg (op : AggOp) (param : Option PromExpr) (e : PromExpr) (without : Bool) (grouping : List String)
  | call (fn : String) (args : List PromExpr)
  | paren (e : PromExpr)

end PromQL
