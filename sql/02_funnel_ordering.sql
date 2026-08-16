-- 02_funnel_ordering.sql
-- Question: once the funnel is scoped correctly (see 01), how much of it
-- survives enforcing event ORDER, and how long do buyers actually take?
--
-- Two separate corrections stack here, and they are easy to confuse:
--   scope    -- session vs user vs purchase-anchored (handled in 01)
--   ordering -- did step k actually occur after step k-1
-- A funnel can be correctly scoped and still wrong about order. This file
-- fixes ordering at the USER level, so a cart in session 1 correctly precedes
-- a checkout in session 3.
--
-- WINDOW RESTRICTED. `add_to_cart` did not fire reliably before 2020-12-01
-- (66% of November purchases have no cart event, vs 17% after; device-uniform
-- step change at the month boundary). Cart-derived metrics therefore use
-- 20201201-20210131. See docs/instrumentation_break.md and
-- 09_instrumentation_check.sql.

-- ===========================================================================
-- A. User-level ordered funnel, cross-session.
--
-- Each step uses the FIRST occurrence of that event for the user, anywhere in
-- the window. Step k counts only if its first occurrence is at or after step
-- k-1's. Compared against the unordered version so the ordering artifact is
-- visible rather than assumed away.
-- ===========================================================================
WITH user_steps AS (
  SELECT
    user_pseudo_id,
    MIN(IF(event_name = 'view_item',      event_timestamp, NULL)) AS t_view,
    MIN(IF(event_name = 'add_to_cart',    event_timestamp, NULL)) AS t_cart,
    MIN(IF(event_name = 'begin_checkout', event_timestamp, NULL)) AS t_checkout,
    MIN(IF(event_name = 'purchase',       event_timestamp, NULL)) AS t_purchase
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'  -- restricted; see docs/instrumentation_break.md
  GROUP BY user_pseudo_id
),
flags AS (
  SELECT
    COUNT(*)                                                   AS all_users,
    COUNTIF(t_view IS NOT NULL)                                AS u_view,
    COUNTIF(t_cart IS NOT NULL)                                AS u_cart,
    COUNTIF(t_checkout IS NOT NULL)                            AS u_checkout,
    COUNTIF(t_purchase IS NOT NULL)                            AS u_purchase,
    COUNTIF(t_view IS NOT NULL)                                AS o_view,
    COUNTIF(t_cart >= t_view)                                  AS o_cart,
    COUNTIF(t_checkout >= t_cart AND t_cart >= t_view)         AS o_checkout,
    COUNTIF(t_purchase >= t_checkout AND t_checkout >= t_cart
            AND t_cart >= t_view)                              AS o_purchase
  FROM user_steps
)
SELECT 1 AS step_order, 'view_item' AS step,
       u_view AS unordered, o_view AS ordered,
       ROUND(SAFE_DIVIDE(o_view, u_view), 4) AS ordered_share FROM flags
UNION ALL
SELECT 2, 'add_to_cart',    u_cart,     o_cart,
       ROUND(SAFE_DIVIDE(o_cart, u_cart), 4) FROM flags
UNION ALL
SELECT 3, 'begin_checkout', u_checkout, o_checkout,
       ROUND(SAFE_DIVIDE(o_checkout, u_checkout), 4) FROM flags
UNION ALL
SELECT 4, 'purchase',       u_purchase, o_purchase,
       ROUND(SAFE_DIVIDE(o_purchase, u_purchase), 4) FROM flags
ORDER BY step_order;


-- ===========================================================================
-- B. Cart-to-purchase lag, split by whether the purchase happened in the same
-- session as the cart.
--
-- This is the quantity a session-scoped funnel destroys. If the prior-session
-- lag distribution has real mass beyond a few hours, then any experiment
-- measuring "cart rate" as a proxy for revenue is measuring a leading
-- indicator with a multi-day lag -- which changes how long the test must run.
-- ===========================================================================
WITH base AS (
  SELECT
    user_pseudo_id,
    event_name,
    event_timestamp,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id') AS session_id
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'  -- restricted; see docs/instrumentation_break.md
    AND event_name IN ('add_to_cart', 'purchase')
),
purchases AS (
  SELECT user_pseudo_id, session_id AS purchase_session, event_timestamp AS t_purchase
  FROM base WHERE event_name = 'purchase' AND session_id IS NOT NULL
),
carts AS (
  SELECT user_pseudo_id, session_id AS cart_session, event_timestamp AS t_cart
  FROM base WHERE event_name = 'add_to_cart' AND session_id IS NOT NULL
),
matched AS (
  SELECT
    p.user_pseudo_id,
    p.t_purchase,
    MAX(c.t_cart)                                                AS t_last_cart,
    MAX(IF(c.cart_session = p.purchase_session, c.t_cart, NULL)) AS t_same_session_cart
  FROM purchases p
  LEFT JOIN carts c
    ON  c.user_pseudo_id = p.user_pseudo_id
    AND c.t_cart <= p.t_purchase
  GROUP BY p.user_pseudo_id, p.purchase_session, p.t_purchase
),
labelled AS (
  SELECT
    IF(t_same_session_cart IS NOT NULL, 'same_session', 'prior_session') AS cart_scope,
    (t_purchase - t_last_cart) / 1e6 / 3600 AS hours_from_cart
  FROM matched
  WHERE t_last_cart IS NOT NULL
)
SELECT
  cart_scope,
  COUNT(*)                                                          AS purchases,
  ROUND(AVG(hours_from_cart), 2)                                    AS mean_hours,
  ROUND(APPROX_QUANTILES(hours_from_cart, 100)[OFFSET(25)], 3)      AS p25_hours,
  ROUND(APPROX_QUANTILES(hours_from_cart, 100)[OFFSET(50)], 3)      AS median_hours,
  ROUND(APPROX_QUANTILES(hours_from_cart, 100)[OFFSET(75)], 3)      AS p75_hours,
  ROUND(APPROX_QUANTILES(hours_from_cart, 100)[OFFSET(95)], 3)      AS p95_hours,
  ROUND(MAX(hours_from_cart), 2)                                    AS max_hours
FROM labelled
GROUP BY cart_scope
ORDER BY cart_scope;


-- ===========================================================================
-- C. How much conversion would a fixed attribution window miss?
--
-- Directly actionable: if an experiment attributes purchases to a cart only
-- within N hours, this is the share of real conversions it drops. The answer
-- sets a floor on experiment duration.
-- ===========================================================================
WITH base AS (
  SELECT
    user_pseudo_id,
    event_name,
    event_timestamp,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id') AS session_id
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'  -- restricted; see docs/instrumentation_break.md
    AND event_name IN ('add_to_cart', 'purchase')
),
matched AS (
  SELECT
    p.user_pseudo_id,
    (p.event_timestamp - MAX(c.event_timestamp)) / 1e6 / 3600 AS hours_from_cart
  FROM base p
  LEFT JOIN base c
    ON  c.user_pseudo_id = p.user_pseudo_id
    AND c.event_name = 'add_to_cart'
    AND c.event_timestamp <= p.event_timestamp
  WHERE p.event_name = 'purchase' AND p.session_id IS NOT NULL
  GROUP BY p.user_pseudo_id, p.event_timestamp
),
windows AS (
  SELECT 1 AS window_hours UNION ALL SELECT 6 UNION ALL SELECT 24
  UNION ALL SELECT 72 UNION ALL SELECT 168 UNION ALL SELECT 720
)
SELECT
  w.window_hours,
  COUNTIF(m.hours_from_cart IS NOT NULL
          AND m.hours_from_cart <= w.window_hours)             AS attributed,
  COUNT(*)                                                     AS all_purchases,
  ROUND(SAFE_DIVIDE(COUNTIF(m.hours_from_cart IS NOT NULL
                            AND m.hours_from_cart <= w.window_hours),
                    COUNT(*)), 4)                              AS share_attributed
FROM windows w CROSS JOIN matched m
GROUP BY w.window_hours
ORDER BY w.window_hours;
