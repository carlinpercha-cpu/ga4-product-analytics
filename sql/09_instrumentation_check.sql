-- 09_instrumentation_check.sql
-- Run this against any event before trusting a metric derived from it across
-- the full window. A level shift in event firing is invisible in a pooled
-- aggregate and obvious in a month-by-device split.
--
-- This is the query that found the November add_to_cart break. See
-- docs/instrumentation_break.md.

-- ===========================================================================
-- A. Event firing rate per session, by month and device.
--
-- Read the columns together. A real behavioural shift moves gradually and
-- usually differs by device. An instrumentation change is a step at a date
-- boundary, identical across devices.
-- ===========================================================================
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                    AS session_id,
    DATE_TRUNC(PARSE_DATE('%Y%m%d', event_date), MONTH) AS month,
    MAX(device.category)                             AS device,
    MAX(IF(event_name = 'view_item', 1, 0))          AS view_item,
    MAX(IF(event_name = 'add_to_cart', 1, 0))        AS add_to_cart,
    MAX(IF(event_name = 'begin_checkout', 1, 0))     AS begin_checkout,
    MAX(IF(event_name = 'purchase', 1, 0))           AS purchase
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id, month
  HAVING session_id IS NOT NULL
)
SELECT
  month,
  device,
  COUNT(*)                                            AS sessions,
  ROUND(AVG(view_item), 4)                            AS rate_view_item,
  ROUND(AVG(add_to_cart), 4)                          AS rate_add_to_cart,
  ROUND(AVG(begin_checkout), 4)                       AS rate_begin_checkout,
  ROUND(AVG(purchase), 4)                             AS rate_purchase,
  -- ratio of cart to view: stable if both are instrumented consistently
  ROUND(SAFE_DIVIDE(AVG(add_to_cart), AVG(view_item)), 4) AS cart_per_view
FROM sessions
GROUP BY month, device
ORDER BY month, sessions DESC;


-- ===========================================================================
-- B. Daily resolution around the suspected boundary.
--
-- Monthly aggregation cannot distinguish a step from a ramp. This narrows the
-- change to a day, which is what separates a tag deployment from a gradual
-- behavioural shift.
-- ===========================================================================
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')              AS session_id,
    PARSE_DATE('%Y%m%d', event_date)           AS day,
    MAX(IF(event_name = 'view_item', 1, 0))    AS view_item,
    MAX(IF(event_name = 'add_to_cart', 1, 0))  AS add_to_cart
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201120' AND '20201215'
  GROUP BY user_pseudo_id, session_id, day
  HAVING session_id IS NOT NULL
)
SELECT
  day,
  COUNT(*)                                                AS sessions,
  ROUND(AVG(view_item), 4)                                AS rate_view_item,
  ROUND(AVG(add_to_cart), 4)                              AS rate_add_to_cart,
  ROUND(SAFE_DIVIDE(AVG(add_to_cart), AVG(view_item)), 4) AS cart_per_view
FROM sessions
GROUP BY day
ORDER BY day;


-- ===========================================================================
-- C. Purchases with no cart event, by month and device.
--
-- The original diagnostic. Kept because it states the consequence in the units
-- that matter -- share of BUYERS the cart metric fails to observe -- rather
-- than in event rates.
-- ===========================================================================
WITH base AS (
  SELECT
    user_pseudo_id, event_name,
    PARSE_DATE('%Y%m%d', event_date) AS day,
    device.category AS device,
    (SELECT value.string_value FROM UNNEST(event_params)
     WHERE key = 'transaction_id') AS txn
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
    AND event_name IN ('add_to_cart', 'purchase', 'view_item')
),
carted AS (SELECT DISTINCT user_pseudo_id FROM base WHERE event_name = 'add_to_cart'),
viewed AS (SELECT DISTINCT user_pseudo_id FROM base WHERE event_name = 'view_item')
SELECT
  DATE_TRUNC(p.day, MONTH)                                  AS month,
  p.device,
  COUNT(*)                                                  AS purchases,
  COUNTIF(c.user_pseudo_id IS NULL)                         AS no_cart_ever,
  ROUND(SAFE_DIVIDE(COUNTIF(c.user_pseudo_id IS NULL), COUNT(*)), 4)
                                                            AS share_no_cart,
  ROUND(SAFE_DIVIDE(COUNTIF(c.user_pseudo_id IS NULL AND v.user_pseudo_id IS NULL),
                    NULLIF(COUNTIF(c.user_pseudo_id IS NULL), 0)), 4)
                                                            AS of_those_also_no_view,
  ROUND(SAFE_DIVIDE(COUNTIF(c.user_pseudo_id IS NULL AND p.txn IS NULL),
                    NULLIF(COUNTIF(c.user_pseudo_id IS NULL), 0)), 4)
                                                            AS of_those_no_txn_id
FROM base p
LEFT JOIN carted c USING (user_pseudo_id)
LEFT JOIN viewed v USING (user_pseudo_id)
WHERE p.event_name = 'purchase'
GROUP BY month, device
ORDER BY month, purchases DESC;


-- ===========================================================================
-- D. Recalibration on the clean window.
--
-- The parameters `experiment-failure-modes` is calibrated on, restricted to
-- 2020-12-01 onward. Compare against the pooled-window values in that repo's
-- calibration/observed_params.json:
--     add_to_cart session rate  0.06742  (pooled)
--     purchase session rate     0.01346  (pooled)
--     daily users               3469     (pooled)
-- The purchase rate should be stable; the cart rate should rise.
-- ===========================================================================
WITH sessions AS (
  SELECT
    user_pseudo_id,
    PARSE_DATE('%Y%m%d', event_date) AS day,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')             AS session_id,
    MAX(IF(event_name = 'add_to_cart', 1, 0)) AS atc,
    MAX(IF(event_name = 'purchase', 1, 0))    AS purch
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'
  GROUP BY user_pseudo_id, session_id, day
  HAVING session_id IS NOT NULL
),
per_user AS (
  SELECT user_pseudo_id, COUNT(*) AS n, SUM(atc) AS sa, SUM(purch) AS sp
  FROM sessions GROUP BY user_pseudo_id
)
SELECT
  (SELECT COUNT(*) FROM sessions)                                  AS sessions,
  (SELECT COUNT(*) FROM per_user)                                  AS users,
  (SELECT ROUND(AVG(users), 0) FROM
     (SELECT day, COUNT(DISTINCT user_pseudo_id) AS users
      FROM sessions GROUP BY day))                                 AS daily_users,
  (SELECT ROUND(SAFE_DIVIDE(SUM(atc), COUNT(*)), 5) FROM sessions)   AS rate_add_to_cart,
  (SELECT ROUND(SAFE_DIVIDE(SUM(purch), COUNT(*)), 5) FROM sessions) AS rate_purchase,
  (SELECT ROUND(AVG(n), 4) FROM per_user)                          AS sessions_per_user_mean,
  (SELECT ROUND(SAFE_DIVIDE(VAR_SAMP(n), AVG(n)), 4) FROM per_user) AS sessions_per_user_dispersion;


-- ===========================================================================
-- E. Stratified ICC on the clean window, for both metrics.
--
-- Same estimator of record as the companion repo: hold cluster size fixed so
-- the size-rate confound cannot operate, then pool by inverse variance.
--     rho = (var(s) / (n * p * (1 - p)) - 1) / (n - 1),  p = mean(s) / n
-- Pooled-window values to compare against: add_to_cart +0.188, purchase +0.039.
-- ===========================================================================
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')             AS session_id,
    MAX(IF(event_name = 'add_to_cart', 1, 0)) AS atc,
    MAX(IF(event_name = 'purchase', 1, 0))    AS purch
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
),
per_user AS (
  SELECT user_pseudo_id, COUNT(*) AS n, SUM(atc) AS sa, SUM(purch) AS sp
  FROM sessions GROUP BY user_pseudo_id
)
SELECT
  n, COUNT(*) AS k_users,
  AVG(sa) AS mean_atc,   VAR_SAMP(sa) AS var_atc,
  AVG(sp) AS mean_purch, VAR_SAMP(sp) AS var_purch
FROM per_user
WHERE n BETWEEN 2 AND 4
GROUP BY n ORDER BY n;
