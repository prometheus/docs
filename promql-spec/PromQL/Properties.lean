import PromQL.Eval

/-! Sanity and algebraic invariants of the evaluator. No `sorry` and no custom axioms.

* Selector filtering is idempotent and sound; staleness-aware windows only return stored samples.
* Output label sets of an instant vector are pairwise distinct whenever `checkUnique` succeeds,
  and label-preserving filters keep them distinct.
* `rate` / `increase` of non-negative counters are never negative. The kernel is generic in the
  arithmetic (`Arith`), so this theorem is stated for every arithmetic satisfying the (exact
  arithmetic) laws of `LawfulArith`; the evaluator instantiates it with IEEE `Float`, for which the
  laws hold only up to rounding and NaN/Inf corner cases. -/

namespace PromQL

/-! ### Selectors and windows -/

theorem selectSeries_idempotent (ms : List Matcher) (l : List TimeSeries) :
    selectSeries ms (selectSeries ms l) = selectSeries ms l := by
  simp [selectSeries, List.filter_filter]

theorem selectSeries_subset {ms : List Matcher} {l : List TimeSeries} {s : TimeSeries}
    (h : s ∈ selectSeries ms l) : s ∈ l :=
  (List.mem_filter.mp h).1

theorem selectSeries_sound {ms : List Matcher} {l : List TimeSeries} {s : TimeSeries}
    (h : s ∈ selectSeries ms l) : ∀ m ∈ ms, m.matches s.labels = true := by
  intro m hm
  have := (List.mem_filter.mp h).2
  exact List.all_eq_true.mp this m hm

theorem selectSeries_nil_matchers (l : List TimeSeries) : selectSeries [] l = l := by
  simp [selectSeries]

theorem windowSamples_idempotent (l : List Sample) (lo hi : Int) :
    windowSamples (windowSamples l lo hi) lo hi = windowSamples l lo hi := by
  simp [windowSamples, List.filter_filter]

theorem windowSamples_not_stale {l : List Sample} {lo hi : Int} {s : Sample}
    (h : s ∈ windowSamples l lo hi) : s.stale = false ∧ isStaleNaN s.v = false := by
  have := (List.mem_filter.mp h).2
  simp at this
  exact ⟨this.1.2, this.2⟩

theorem lookbackSample_spec {l : List Sample} {ref lb : Int} {s : Sample}
    (h : lookbackSample l ref lb = some s) :
    s ∈ l ∧ s.ts ≤ ref ∧ ref - lb < s.ts ∧ s.stale = false ∧ isStaleNaN s.v = false := by
  unfold lookbackSample at h
  split at h
  · rename_i x hx
    split at h
    · cases h
    · rename_i hns
      cases h
      have hmem := List.mem_of_getLast? hx
      have hf := (List.mem_filter.mp hmem)
      refine ⟨hf.1, ?_, ?_, by simp at hns; exact hns.1, by simp at hns; exact hns.2⟩
      · simpa using (by simpa using hf.2 : s.ts ≤ ref ∧ ref - lb < s.ts).1
      · simpa using (by simpa using hf.2 : s.ts ≤ ref ∧ ref - lb < s.ts).2
  · cases h

/-! ### Label sets -/

theorem dropName_idempotent (ls : Labels) : ls.dropName.dropName = ls.dropName := by
  simp [Labels.dropName, Labels.del, List.filter_filter]

theorem hasDup_false_nodup : ∀ l : List Labels, hasDup l = false → l.Nodup
  | [], _ => List.nodup_nil
  | a :: t, h => by
    simp only [hasDup, Bool.or_eq_false_iff] at h
    refine List.nodup_cons.mpr ⟨?_, hasDup_false_nodup t h.2⟩
    intro hm
    have := h.1
    simp [hm] at this

/-- A successful `checkUnique` returns its input, whose label sets are pairwise distinct. -/
theorem checkUnique_ok {xs ys : List InstantSample} (h : checkUnique xs = .ok ys) :
    ys = xs ∧ (ys.map (·.labels)).Nodup := by
  unfold checkUnique at h
  split at h
  · cases h
  · rename_i hd
    cases h
    exact ⟨rfl, hasDup_false_nodup _ (by simpa using hd)⟩

/-- Label-preserving value maps (math functions on already-unique vectors) keep label sets
distinct. -/
theorem map_values_labels_nodup (f : Float → Float) (xs : List InstantSample)
    (h : (xs.map (·.labels)).Nodup) :
    ((xs.map fun i => ({ labels := i.labels, value := f i.value } : InstantSample)).map (·.labels)).Nodup := by
  simpa [Function.comp_def] using h

theorem filterMap_labels_sublist (f : InstantSample → Option InstantSample)
    (hf : ∀ x y, f x = some y → y.labels = x.labels) :
    ∀ vec : List InstantSample, ((vec.filterMap f).map (·.labels)).Sublist (vec.map (·.labels))
  | [] => by simp
  | x :: t => by
    have ih := filterMap_labels_sublist f hf t
    rw [List.filterMap_cons]
    cases hx : f x with
    | none => simpa using ih.cons x.labels
    | some y => simpa [hf x y hx] using ih.cons_cons x.labels

/-- Comparison filters (no `bool`, no name change) only drop elements, so distinct label sets
stay distinct. -/
theorem vectorScalarBinop_nodup (op : BinOp) (hop : op.changesName = false) (swap : Bool)
    (s : Float) (vec : List InstantSample) (h : (vec.map (·.labels)).Nodup) :
    ((vectorScalarBinop op false swap vec s).map (·.labels)).Nodup := by
  refine h.sublist (filterMap_labels_sublist _ ?_ vec)
  intro x y hxy
  unfold scalarElem at hxy
  cases swap <;> simp only [hop, Bool.false_or, Bool.false_eq_true, ite_false] at hxy <;>
    split at hxy <;> simp at hxy <;>
    first | (subst hxy; rfl) | (obtain ⟨_, rfl⟩ := hxy; rfl)

theorem Labels.dropName_not_mem (ls : Labels) : ∀ p ∈ ls.dropName, p.1 ≠ metricName := by
  intro p hp
  simp [Labels.dropName, Labels.del] at hp
  exact hp.2

/-! ### `rate` / `increase` -/

/-- Exact-arithmetic laws for the rate kernel (`Nonneg a` means `¬ a < 0`). -/
class LawfulArith (α : Type) [Arith α] : Prop where
  zero_nonneg : Arith.lt (Arith.zero : α) Arith.zero = false
  add_nonneg : ∀ a b : α, Arith.lt a Arith.zero = false → Arith.lt b Arith.zero = false →
    Arith.lt (Arith.add a b) Arith.zero = false
  mul_nonneg : ∀ a b : α, Arith.lt a Arith.zero = false → Arith.lt b Arith.zero = false →
    Arith.lt (Arith.mul a b) Arith.zero = false
  div_nonneg : ∀ a b : α, Arith.lt a Arith.zero = false → Arith.lt b Arith.zero = false →
    Arith.lt (Arith.div a b) Arith.zero = false
  counterIncrease_eq_steps : ∀ xs : List α, Rate.counterIncrease xs = Rate.counterIncreaseSteps xs
  pos_nonneg : ∀ a : α, Arith.lt Arith.zero a = true → Arith.lt a Arith.zero = false
  ofInt_nonneg : ∀ n : Int, 0 ≤ n → Arith.lt (Arith.ofInt n : α) Arith.zero = false
  sub_nonneg : ∀ a b : α, Arith.lt b a = false → Arith.lt (Arith.sub b a) Arith.zero = false

namespace Rate

variable {α : Type} [Arith α] [LawfulArith α]

private abbrev NN (a : α) : Prop := Arith.lt a Arith.zero = false

omit [LawfulArith α] in
private theorem nn_ite (c : Bool) {a b : α} (ha : NN a) (hb : NN b) : NN (if c then a else b) := by
  cases c <;> simpa

theorem counterIncreaseSteps_nonneg : ∀ xs : List α, (∀ x ∈ xs, NN x) → NN (counterIncreaseSteps xs)
  | [], _ => LawfulArith.zero_nonneg
  | [_], _ => LawfulArith.zero_nonneg
  | a :: b :: t, h => by
    unfold counterIncreaseSteps
    refine LawfulArith.add_nonneg _ _ ?_ (counterIncreaseSteps_nonneg (b :: t) (fun x hx =>
      h x (List.mem_cons_of_mem _ hx)))
    cases hlt : Arith.lt b a
    · exact LawfulArith.sub_nonneg a b hlt
    · exact h b (by simp)

omit [LawfulArith α] in
theorem boundaryDuration_nonneg {d threshold half : α} (hd : NN d) (hh : NN half) :
    NN (boundaryDuration d threshold half) := by
  unfold boundaryDuration
  exact nn_ite _ hd hh

theorem counterStartDuration_nonneg {delta firstV sampled d : α} (hd : NN d) (hs : NN sampled) :
    NN (counterStartDuration delta firstV sampled d) := by
  unfold counterStartDuration
  refine nn_ite _ ?_ hd
  by_cases hc : (Arith.lt Arith.zero delta && !Arith.lt firstV Arith.zero) = true
  · simp only [hc]
    simp only [Bool.and_eq_true, Bool.not_eq_true'] at hc
    exact LawfulArith.mul_nonneg _ _ hs
      (LawfulArith.div_nonneg _ _ hc.2 (LawfulArith.pos_nonneg _ hc.1))
  · simp only [hc]; exact hd

theorem extrapolationFactor_nonneg {isRate : Bool} {rangeMs : Int} {sampled dStart dEnd : α}
    (hr : 0 ≤ rangeMs) (hs : NN sampled) (h1 : NN dStart) (h2 : NN dEnd) :
    NN (extrapolationFactor isRate rangeMs sampled dStart dEnd) := by
  unfold extrapolationFactor
  have hf : NN (Arith.div (Arith.add (Arith.add sampled dStart) dEnd) sampled) :=
    LawfulArith.div_nonneg _ _ (LawfulArith.add_nonneg _ _ (LawfulArith.add_nonneg _ _ hs h1) h2) hs
  refine nn_ite _ ?_ hf
  exact LawfulArith.div_nonneg _ _ hf
    (LawfulArith.div_nonneg _ _ (LawfulArith.ofInt_nonneg _ hr) (LawfulArith.ofInt_nonneg _ (by omega)))

/-- `rate` and `increase` of counters with non-negative values are non-negative, whenever the
(time-ordered) samples lie inside the evaluation window. -/
theorem extrapolatedRate_counter_nonneg (isRate : Bool) (rangeStart rangeEnd rangeMs : Int)
    (xs : List (Int × α)) (r : α)
    (hvals : ∀ p ∈ xs, NN p.2) (hrange : 0 ≤ rangeMs)
    (hsorted : xs.Pairwise (fun p q => p.1 ≤ q.1))
    (hstart : ∀ p ∈ xs, rangeStart ≤ p.1) (hend : ∀ p ∈ xs, p.1 ≤ rangeEnd)
    (h : extrapolatedRate true isRate rangeStart rangeEnd rangeMs xs = some r) : NN r := by
  cases xs with
  | nil => simp [extrapolatedRate] at h
  | cons p rest' =>
    cases rest' with
    | nil => simp [extrapolatedRate] at h
    | cons q rest =>
      obtain ⟨firstT, firstV⟩ := p
      simp only [extrapolatedRate, Option.some.injEq] at h
      subst h
      have hth : NN (Arith.ofInt 1000 : α) := LawfulArith.ofInt_nonneg _ (by omega)
      have hlast : firstT ≤ ((q :: rest).getLast?.map (·.1)).getD firstT ∧
          ((q :: rest).getLast?.map (·.1)).getD firstT ≤ rangeEnd := by
        cases hl : (q :: rest).getLast? with
        | none => simp at hl
        | some l =>
          have hm : l ∈ q :: rest := List.mem_of_getLast? hl
          refine ⟨?_, hend l (List.mem_cons_of_mem _ hm)⟩
          simpa using (List.pairwise_cons.mp hsorted).1 l hm
      have hfirst : rangeStart ≤ firstT := hstart (firstT, firstV) (by simp)
      have hsamp : NN (Arith.div (Arith.ofInt (((q :: rest).getLast?.map (·.1)).getD firstT - firstT)) (Arith.ofInt 1000) : α) :=
        LawfulArith.div_nonneg _ _ (LawfulArith.ofInt_nonneg _ (by omega)) hth
      have hhalf : NN (Arith.div (Arith.div (Arith.ofInt (((q :: rest).getLast?.map (·.1)).getD firstT - firstT) : α) (Arith.ofInt 1000))
          (Arith.ofInt ((q :: rest).length : Int)) |> fun avg => Arith.div avg (Arith.ofInt 2)) := by
        refine LawfulArith.div_nonneg _ _ (LawfulArith.div_nonneg _ _ hsamp
          (LawfulArith.ofInt_nonneg _ (by omega))) (LawfulArith.ofInt_nonneg _ (by omega))
      have hdelta : NN (counterIncrease (((firstT, firstV) :: q :: rest).map (·.2))) := by
        rw [LawfulArith.counterIncrease_eq_steps]
        refine counterIncreaseSteps_nonneg _ ?_
        intro x hx
        obtain ⟨y, hy, rfl⟩ := List.mem_map.mp hx
        exact hvals y hy
      refine LawfulArith.mul_nonneg _ _ (by simpa using hdelta) ?_
      refine extrapolationFactor_nonneg hrange hsamp ?_ ?_
      · simp only [ite_true]
        refine counterStartDuration_nonneg ?_ hsamp
        exact boundaryDuration_nonneg
          (LawfulArith.div_nonneg _ _ (LawfulArith.ofInt_nonneg _ (by omega)) hth) hhalf
      · exact boundaryDuration_nonneg
          (LawfulArith.div_nonneg _ _ (LawfulArith.ofInt_nonneg _ (by omega)) hth) hhalf

end Rate

/-! The laws are satisfiable (so the theorem above is not vacuous): exact integer arithmetic. -/

instance : Arith Int where
  zero := 0
  ofInt := id
  add := (· + ·)
  sub := (· - ·)
  mul := (· * ·)
  div := (· / ·)
  lt a b := decide (a < b)

theorem resetAdjust_int : ∀ (t : List Int) (a acc : Int),
    Rate.resetAdjust acc (a :: t) =
      acc + Rate.counterIncreaseSteps (a :: t) - ((a :: t).getLastD a - a)
  | [], a, acc => by
    simp [Rate.resetAdjust, Rate.counterIncreaseSteps, Arith.zero]
  | b :: t, a, acc => by
    have ih := resetAdjust_int t b (if b < a then acc + a else acc)
    simp only [Rate.resetAdjust, Arith.lt, Arith.add, Rate.counterIncreaseSteps, Arith.sub,
      decide_eq_true_eq, List.getLastD_cons] at ih ⊢
    rw [ih]
    split <;> omega

instance : LawfulArith Int where
  counterIncrease_eq_steps xs := by
    cases xs with
    | nil => simp [Rate.counterIncrease, Rate.counterIncreaseSteps]
    | cons x t =>
      have h := resetAdjust_int t x ((x :: t).getLastD x - x)
      simp only [Rate.counterIncrease]
      rw [show Arith.sub ((x :: t).getLastD x) x = (x :: t).getLastD x - x from rfl, h]
      omega
  zero_nonneg := by decide
  add_nonneg a b ha hb := by
    simp only [Arith.lt, Arith.zero, Arith.add, decide_eq_false_iff_not, Int.not_lt] at *
    omega
  mul_nonneg a b ha hb := by
    simp only [Arith.lt, Arith.zero, Arith.mul, decide_eq_false_iff_not, Int.not_lt] at *
    exact Int.mul_nonneg ha hb
  div_nonneg a b ha hb := by
    simp only [Arith.lt, Arith.zero, Arith.div, decide_eq_false_iff_not, Int.not_lt] at *
    exact Int.ediv_nonneg ha hb
  pos_nonneg a h := by
    simp only [Arith.lt, Arith.zero, decide_eq_true_eq, decide_eq_false_iff_not, Int.not_lt] at *
    omega
  ofInt_nonneg n hn := by
    simp only [Arith.lt, Arith.zero, Arith.ofInt, id, decide_eq_false_iff_not, Int.not_lt]
    exact hn
  sub_nonneg a b h := by
    simp only [Arith.lt, Arith.zero, Arith.sub, decide_eq_false_iff_not, Int.not_lt] at *
    omega

end PromQL
