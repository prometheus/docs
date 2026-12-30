---
title: "PromQL specification [EXPERIMENTAL]"
nav_title: "Draft"
sort_rank: 1
---

* Version: 0.1-draft
* Status: **Experimental**
* Date: December 2026
* Reference implementation: Prometheus v3.13.5

This document describes how core PromQL expressions are evaluated. It is meant for people who implement PromQL engines. To learn PromQL, start with the [querying documentation](/docs/prometheus/latest/querying/basics/).

The key words "MUST", "MUST NOT", "REQUIRED", "SHALL", "SHALL NOT", "SHOULD", "SHOULD NOT", "RECOMMENDED", "MAY", and "OPTIONAL" in this document are to be interpreted as described in [RFC 2119](https://datatracker.ietf.org/doc/html/rfc2119).

NOTE: This is an incomplete first draft, written after the implementation. Where this document and Prometheus differ, Prometheus is right and the difference is a bug in this document.

## Scope

This draft covers selectors, staleness, operators, vector matching, aggregations and counter extrapolation for float samples.

It does not cover:

* Native histograms. See the [native histogram specification](../native_histograms.md).
* The `@`, `anchored` and `smoothed` modifiers, duration expressions, fill modifiers and experimental functions.
* A formal grammar.
* Individual functions, except `rate`, `increase` and `delta`. See the [function reference](/docs/prometheus/latest/querying/functions/).
* The `__type__` and `__unit__` labels. Prometheus removes them in many of the places where it removes the metric name.
* Features added after v3.13, such as the `bitand`, `bitor` and `bitxor` operators.
* Warnings and info annotations.

An [executable model](https://github.com/prometheus/docs/tree/main/promql-spec) written in Lean accompanies this document. It can run the examples below, and it implements most of the stable functions that this document leaves out. Its README lists what is proved and where it is known to differ from Prometheus.

## Data model

A **label set** maps label names to string values. A label with an empty value is the same as a missing label. The metric name is the value of the label `__name__`.

A **sample** is a timestamp in milliseconds and a 64-bit IEEE 754 float. A sample can also be a **staleness marker**, which says that the series ended. A staleness marker is not an ordinary `NaN` value, and implementations MUST be able to tell them apart.

A **series** is a label set and a list of samples in increasing time order.

An expression has one of four types:

| Type | Value at one timestamp |
| --- | --- |
| scalar | One float |
| string | One string |
| instant vector | A set of label sets, each with one float |
| range vector | A set of label sets, each with a list of samples |

The label sets in a vector MUST be distinct. An operation that would produce the same label set twice at one timestamp MUST fail.

## Evaluation

An expression is evaluated at a timestamp `t`.

A range query with `start`, `end` and `step` evaluates the expression at `start`, `start + step`, and so on up to and including `end`. The value at each timestamp MUST be the same as if the expression had been evaluated at that timestamp alone. If evaluation fails at any timestamp, the whole query fails.

The result of a range query MUST be a scalar or an instant vector expression.

## Selectors

### Matchers

A selector returns the series that satisfy all its matchers. A matcher for a missing label compares against the empty string.

Regular expressions use [RE2 syntax](https://github.com/google/re2/wiki/Syntax). They MUST match the whole label value, and `.` MUST also match a newline.

A selector MUST have at least one matcher that does not match the empty string. `{job=~".*"}` is an error.

### Instant selectors

An instant selector with offset `o` looks at the samples in this window, where `lookback` is 5 minutes by default:

```text
(t - o - lookback, t - o]
```

The start is excluded and the end is included. For each series:

1. Take the latest sample in the window.
2. If there is none, or if it is a staleness marker, the series is not in the result.
3. Otherwise the result has the labels of the series and the value of the sample.

With `up{job="a"}` having the samples `1` at 0s and a staleness marker at 60s:

| Query | Evaluated at | Result |
| --- | --- | --- |
| `up` | 59.999s | `up{job="a"} 1` |
| `up` | 60s | empty |

### Range selectors

A range selector with range `r` and offset `o` returns the samples in this window:

```text
(t - o - r, t - o]
```

Staleness markers are removed. A series without any remaining samples is not in the result.

With samples every 15 seconds from 0s to 60s, `count_over_time(requests_total[1m])` at 60s is `4`, because the sample at 0s is excluded.

### Subqueries

A subquery `expr[r:s] offset o` evaluates `expr` at every multiple of `s` in the window `(t - o - r, t - o]`. The multiples are counted from the Unix epoch, not from the start of the window. The results form a range vector.

If `s` is omitted, the implementation chooses the default. Prometheus uses its global evaluation interval.

## Operators

### Precedence

From highest to lowest:

| Operators | Associativity |
| --- | --- |
| `^` | right |
| unary `+`, `-` | |
| `*`, `/`, `%`, `atan2` | left |
| `+`, `-` | left |
| `==`, `!=`, `<=`, `<`, `>=`, `>` | left |
| `and`, `unless` | left |
| `or` | left |

For example, `-2 ^ 2` is `-4` and `2 ^ 3 ^ 2` is `512`.

### Arithmetic

Arithmetic follows IEEE 754. Division by zero is not an error. `1 / 0` is `+Inf`, and `0 / 0` and `5 % 0` are `NaN`. The result of `%` has the sign of the left operand, so `-5 % 3` is `-2`.

Arithmetic on a vector removes the metric name.

### Comparison

Without `bool`, a comparison is a filter. It keeps the elements for which the comparison is true. For two vectors, the value is the value of the left side. For a vector and a scalar, it is the value of the vector element.

With `bool`, the value is `1` or `0`, nothing is filtered out, and the metric name is removed.

A comparison between two scalars MUST use `bool`.

With `errors{code="500"} 1` and `errors{code="503"} 2`:

| Query | Result |
| --- | --- |
| `errors > 1` | `errors{code="503"} 2` |
| `errors > bool 1` | `{code="500"} 0`, `{code="503"} 1` |

### Vector matching

Arithmetic and comparison operators between two vectors match elements by their **matching labels**:

* With `on(l1, …)`, the listed labels.
* With `ignoring(l1, …)`, all labels except the listed ones and `__name__`.
* With neither, all labels except `__name__`.

If either vector is empty, the result is empty. Otherwise one side is the "one" side. It is the left side for `group_right` and the right side in all other cases. The rules are:

1. If two elements on the "one" side have the same matching labels, the operation MUST fail. This applies even if nothing on the other side matches them.
2. An element without a match is not in the result.
3. Without `group_left` or `group_right`, the operation MUST fail if two elements on the left side match the same element on the right side.

The result labels are:

* Without `group_left` or `group_right`, the labels in `on`, or all labels except those in `ignoring`.
* With `group_left` or `group_right`, all labels of the "many" side. Each label listed in the modifier is copied from the "one" side, or removed if the "one" side does not have it.

The metric name is removed for arithmetic operators and for `bool`. If two elements in the same match group have the same result labels, the operation MUST fail.

With `errors{job="a", code="500"} 1`, `errors{job="a", code="503"} 2` and `limits{job="a", team="x"} 10`:

| Query | Result |
| --- | --- |
| `errors + on(job) limits` | error |
| `errors + on(job) group_left(team) limits` | `{job="a", code="500", team="x"} 11`, `{job="a", code="503", team="x"} 12` |

### Set operators

Set operators use the same matching labels. They keep labels and values unchanged and allow many elements on both sides.

* `a and b` returns the elements of `a` that have a match in `b`.
* `a unless b` returns the elements of `a` that have no match in `b`.
* `a or b` returns all elements of `a`, and the elements of `b` that have no match in `a`.

## Aggregations

An aggregation puts the elements of an instant vector into groups:

* With `by (l1, …)`, the group labels are the listed labels.
* With `without (l1, …)`, they are all labels except the listed ones and `__name__`.
* With neither, there is one group without labels.

Each group produces one element with the group labels. There are two exceptions. `topk` and `bottomk` return elements of the input with all their labels. `count_values` returns one element per distinct value in the group and adds that value as a label.

An aggregation over an empty vector is empty. In particular, `sum` and `count` do not return `0`.

## Rate, increase and delta

These functions take the samples of each series in a range selector window. A series with fewer than two samples is not in the result.

For `n` samples from `first` to `last` in a window from `start` to `end`:

1. Compute the change `d` as `last.value - first.value`. For `rate` and `increase`, also add the value before every counter reset. A counter reset is a sample with a lower value than the one before it.
2. Compute `sampled = last.time - first.time` and `average = sampled / (n - 1)`.
3. Compute how far to extrapolate at the start. This is `first.time - start` if that is less than `1.1 * average`, and `average / 2` otherwise.
4. For `rate` and `increase`, if `d > 0` and `first.value >= 0`, limit the result of step 3 to `sampled * first.value / d`. A counter is not extrapolated below zero.
5. Compute how far to extrapolate at the end in the same way as step 3, from `end - last.time`.
6. The result is `d * (sampled + extrapolation at the start + extrapolation at the end) / sampled`. For `rate`, divide it by the range in seconds.

The metric name is removed.

For example, `requests_total` has the samples `10`, `20`, `5` and `15` at 15s, 30s, 45s and 60s. `increase(requests_total[1m])` at 60s is computed like this:

* `d = 15 - 10 + 20 = 25`, because the counter was reset after `20`.
* `sampled = 45s` and `average = 15s`.
* The gap at the start is 15s. This is less than 16.5s, and less than the limit from step 4, which is `45s * 10 / 25 = 18s`.
* The gap at the end is 0s.
* The result is `25 * (45 + 15 + 0) / 45 = 33.33…`.

## Float precision

Implementations MAY differ from Prometheus in the last digits of a float, for example because of a different order of summation. This draft does not define a tolerance yet. The [PromQL compliance tests](https://github.com/prometheus/compliance/tree/main/promql) compare results with a relative tolerance.

## Open questions

* What tolerance should an implementation meet, and does it differ between functions?
* Which behaviors of Prometheus are intended, and which are accidents of the implementation? For example, a `NaN` between two samples hides a counter reset. `increase` over `1, 3, NaN, 0` is negative.
* Can a range query fail when each of its steps succeeds alone? This document says no. Prometheus v3.13.5 fails `sum_over_time({__name__=~"a|b"}[5m])` if two series have the same labels after the metric name is removed, even if they never overlap in time. Prometheus v3.16 and later only fail if they overlap.
* How are versions of this specification tied to versions of Prometheus?
* Should experimental features be specified before they are stable?
