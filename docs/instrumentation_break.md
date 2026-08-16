# Instrumentation break: `add_to_cart`, November 2020

**Status:** confirmed, dated to the December 1 2020 boundary, affects every
cart-derived metric in this repo and in the companion `experiment-failure-modes`
calibration.

## What was found

Of the 5,692 purchase events in the full 2020-11-01 to 2021-01-31 window,
2,235 (39.3%) belong to users with **no `add_to_cart` event anywhere in the
window** — not in a prior session, not at all.

Splitting that by month and device shows it is not a behaviour:

| Month | Desktop | Mobile | Tablet |
|---|---|---|---|
| Nov 2020 | 66.5% | 64.6% | 63.2% |
| Dec 2020 | 16.6% | 18.3% | 13.6% |
| Jan 2021 | 17.7% | 18.3% | 20.7% |

A roughly four-fold drop at the December boundary, arriving on the same day
across all three device categories.

## Why it is an instrumentation change and not behaviour

Three pieces of evidence:

1. **Device-uniform.** A platform-specific tracking bug would hit one device
   category. This hits all three by the same factor on the same date.
2. **Not general under-tracking.** Of the no-cart buyers, only 0.5–3.3% also
   lack a `view_item` event. Their sessions are otherwise instrumented
   normally; it is `add_to_cart` specifically that was not firing.
3. **Step-shaped, not gradual.** A behavioural shift (holiday buyers using a
   different checkout path) would ramp. This is a level shift at a month
   boundary, which is what a tag deployment looks like.

## What it is not

The missing-`transaction_id` defect (15.9% of purchases overall, check 3 in
`08_data_quality_checks.sql`) is **separate**. Its month profile moves
independently — 33.8% missing in November desktop, 3.0% in December desktop,
29.7% in January desktop — so the two defects do not share a cause and fixing
one would not have fixed the other.

## Consequences

**Any cart-derived metric computed over the full window averages across the
break.** The December jump would read as a product win to anyone who did not
check by month. Affected:

- `01_funnel_scope.sql` — the cart step and everything downstream of it
- `02_funnel_ordering.sql` — cart-to-purchase lag and the attribution sweep
- `07_experiment_power.sql` — the `add_to_cart` MDE column
- **`experiment-failure-modes` calibration** — the `add_to_cart` session rate
  of 0.0674 and the intraclass correlation of +0.188 were both measured on the
  pooled window

The rate is the vulnerable quantity. The ICC is a within-user correlation and
is less sensitive to a level shift, but neither should be quoted from the
pooled window without a restricted-window check.

## Resolution adopted

**Cart-derived metrics use `_TABLE_SUFFIX BETWEEN '20201201' AND '20210131'`**
— 62 days, which is ample. Purchase- and revenue-derived metrics may use the
full 92-day window, since `purchase` shows no comparable break.

Every affected query carries the restricted window inline with a comment
pointing here, rather than relying on the reader to know.

## Revised figure

On the clean window the share of purchases with no cart event is approximately
**17.5%**, not 39.3%. That is a plausible real behaviour — repeat buyers
resuming a saved cart, or a direct-to-checkout path — rather than a broken
metric.

This materially weakens an earlier concern that `add_to_cart` is unusable as a
surrogate for purchase because it fails to fire for two buyers in five. On the
clean window it is roughly one in six.

## Reproducing

The diagnostic that found this is `09_instrumentation_check.sql`. It should be
run against any new metric before that metric is trusted across the full
window; a break like this is invisible in a pooled aggregate and obvious in a
month-by-device split.
