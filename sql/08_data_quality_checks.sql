-- 08_data_quality_checks.sql
-- Run these before trusting anything in 01-07. Each returns a count that
-- should be zero, near-zero, or within a stated range; anything else means an
-- assumption above is wrong.

-- Check 1: date coverage and per-day event volume.
-- Expectation: contiguous days from 2020-11-01 to 2021-01-31, no gaps. A
-- missing shard would silently shrink every denominator in the repo.
SELECT
  MIN(PARSE_DATE('%Y%m%d', event_date)) AS first_day,
  MAX(PARSE_DATE('%Y%m%d', event_date)) AS last_day,
  COUNT(DISTINCT event_date)            AS days_present,
  DATE_DIFF(MAX(PARSE_DATE('%Y%m%d', event_date)),
            MIN(PARSE_DATE('%Y%m%d', event_date)), DAY) + 1 AS days_expected
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131';


-- Check 2: events missing a ga_session_id.
-- Every query in this repo groups by session and drops NULLs with HAVING.
-- This quantifies what that drops.
SELECT
  COUNT(*)                                                   AS total_events,
  COUNTIF((SELECT value.int_value FROM UNNEST(event_params)
           WHERE key = 'ga_session_id') IS NULL)             AS missing_session_id,
  ROUND(SAFE_DIVIDE(
    COUNTIF((SELECT value.int_value FROM UNNEST(event_params)
             WHERE key = 'ga_session_id') IS NULL), COUNT(*)), 5) AS share_missing
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131';


-- Check 3: purchase events without revenue, and revenue without a purchase.
-- Either direction breaks 05. Expectation: both small.
SELECT
  COUNTIF(event_name = 'purchase')                             AS purchase_events,
  COUNTIF(event_name = 'purchase'
          AND IFNULL(ecommerce.purchase_revenue_in_usd, 0) = 0) AS purchase_no_revenue,
  COUNTIF(event_name != 'purchase'
          AND IFNULL(ecommerce.purchase_revenue_in_usd, 0) > 0) AS revenue_not_purchase,
  COUNTIF(event_name = 'purchase'
          AND (SELECT value.string_value FROM UNNEST(event_params)
               WHERE key = 'transaction_id') IS NULL)           AS purchase_no_txn_id
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131';


-- Check 4: session id collisions across users.
-- ga_session_id is NOT globally unique -- it is unique within a user. Every
-- query here groups by (user_pseudo_id, session_id) for that reason. This
-- confirms the assumption is necessary rather than paranoid.
WITH s AS (
  SELECT DISTINCT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id') AS session_id
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
)
SELECT
  COUNT(*)                        AS user_session_pairs,
  COUNT(DISTINCT session_id)      AS distinct_session_ids,
  COUNT(*) - COUNT(DISTINCT session_id) AS ids_shared_across_users
FROM s
WHERE session_id IS NOT NULL;


-- Check 5: users whose first_touch timestamp falls outside the data window.
-- These are returning visitors acquired before the window opened. They are
-- legitimate, but they cannot be assigned to a cohort in 04, so 04 must
-- exclude them rather than treat them as a week-0 cohort.
SELECT
  COUNT(DISTINCT user_pseudo_id) AS users,
  COUNT(DISTINCT IF(DATE(TIMESTAMP_MICROS(user_first_touch_timestamp))
                    < DATE '2020-11-01', user_pseudo_id, NULL))
                                 AS first_touch_before_window,
  COUNT(DISTINCT IF(user_first_touch_timestamp IS NULL,
                    user_pseudo_id, NULL))
                                 AS first_touch_null
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131';


-- Check 6: funnel monotonicity.
-- In an ORDERED funnel each step must be a subset of the previous one, so the
-- counts must be non-increasing. The unordered funnel in 01 need NOT satisfy
-- this, and if it does not, that is the size of the ordering artifact.
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                  AS session_id,
    MAX(IF(event_name = 'view_item', 1, 0))        AS viewed,
    MAX(IF(event_name = 'add_to_cart', 1, 0))      AS carted,
    MAX(IF(event_name = 'begin_checkout', 1, 0))   AS checkout,
    MAX(IF(event_name = 'purchase', 1, 0))         AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
)
SELECT
  COUNTIF(carted = 1 AND viewed = 0)      AS cart_without_view,
  COUNTIF(checkout = 1 AND carted = 0)    AS checkout_without_cart,
  COUNTIF(purchased = 1 AND checkout = 0) AS purchase_without_checkout,
  COUNTIF(purchased = 1 AND carted = 0)   AS purchase_without_cart
FROM sessions;
