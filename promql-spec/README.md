# Executable PromQL model

A [Lean 4](https://lean-lang.org/) model of core PromQL. It accompanies the [draft PromQL specification](../docs/specs/promql/promql_spec.md).

The model follows Prometheus v3.13.5. It is written to be read and checked against, not to be fast. Every expression is evaluated independently at each timestamp, over plain lists.

**Status:** first draft. Where the model and Prometheus differ, Prometheus is right.

## Layout

| File | Contents |
| --- | --- |
| `PromQL/Model.lean` | Labels, samples, series, values and errors |
| `PromQL/Syntax.lean` | Abstract syntax |
| `PromQL/Eval.lean` | Evaluation of selectors, operators, aggregations and functions |
| `PromQL/Rate.lean` | Extrapolation used by `rate`, `increase` and `delta` |
| `PromQL/Properties.lean` | Proofs |
| `PromQL/Parser.lean` | Lexer and parser |
| `PromQL/Regex.lean`, `PromQL/UnicodeTables.lean` | The part of RE2 that the model supports |
| `PromQL/Numeric.lean` | Float parsing and formatting, `NaN` handling, dates |
| `Main.lean` | Command line |

Start with `Model.lean`, `Rate.lean` and `Eval.lean`.

## Running it

Install Lean with [elan](https://github.com/leanprover/elan), then run this in this directory:

```sh
lake build
.lake/build/bin/promql-spec examples.json
```

The input holds series and range queries. Timestamps are in milliseconds. Sample values are numbers or strings, including `"NaN"`, `"+Inf"`, `"-Inf"` and `"Stale"` for a staleness marker. `lookback_ms` is optional for each query and defaults to 5 minutes. The output has the shape of a Prometheus range query result.

`examples.json` contains the examples used in the specification.

## What is proved

`lake build` checks these proofs:

- A selector returns only stored series that satisfy every matcher.
- An instant selector returns only a sample that is inside the lookback window and is not a staleness marker. A range selector never returns a staleness marker.
- A result that passes the duplicate check has pairwise distinct label sets. Filtering comparisons with a scalar keep them distinct.
- `rate` and `increase` of non-negative counter samples are never negative. This holds for exact arithmetic, not for `Float`.

Nothing is proved about evaluating a whole expression. `evalAt` is declared `partial`, so Lean can run it but cannot reason about it. Making it total is the next step.

## What is missing

Not modeled:

- Native histograms
- The `@`, `anchored` and `smoothed` modifiers, duration expressions and fill modifiers
- `info`, `limitk`, `limit_ratio`, `sort_by_label` and other experimental functions
- Warnings and info annotations
- RE2 flags such as `(?i)`, `\b`, `\Q…\E` and Unicode classes such as `\pL`

Different from Prometheus:

- Type errors are found during evaluation. Prometheus rejects these queries before evaluating them.
- `sum_over_time({__name__=~"a|b"}[5m])` can produce two series with the same labels. The model fails only if both have a value at the same step. Prometheus v3.13.5 fails even if they never overlap. This is fixed in v3.16.
- The `__type__` and `__unit__` labels are treated like any other label. Prometheus removes them in many of the places where it removes the metric name.
- `sort` and `sort_desc` don't change the order. The order is not visible in range queries.
- The last digits of a float can differ, for example in `quantile_over_time`. `count_values` turns these into different label values.
- `topk` and `bottomk` can pick different series when values are equal.
