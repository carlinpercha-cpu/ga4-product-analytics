-- 01_funnel_scope.sql
-- Question: what is the purchase funnel for this store?
--
-- The answer depends entirely on a scoping choice, and the standard choice is
-- wrong here. Data quality check 6 (see 08) found 2,000 sessions containing a
-- purchase with NO add_to_cart in the same session -- roughly 41% of all
-- purchasing sessions, and 5,145 sessions that began checkout without a cart
-- event. Carts persist across sessions: someone adds an item on Tuesday and
-- checks out on Thursday.
--
-- A session-scoped funnel therefore does not measure a funnel. Its
-- cart -> checkout step conversion exceeds 100% because the denominator is
-- missing carts that happened in earlier sessions. This file builds three
-- scopes and shows the disagreement rather than picking one silently.
--
--   A  session-scoped  -- the standard construction; invalid here, shown anyway
--   B  user-scoped     -- "how many people ever reach each step"
--   C  purchase-anchored lookback -- "did this buyer cart first, at any point"
--
-- C is the one that answers the merchandising question. B answers the
-- acquisition question. A answers nothing, and the point of including it is
-- that it looks perfectly reasonable until you check.
--
-- WINDOW RESTRICTED. `add_to_cart` did not fire reliably before 2020-12-01
-- (66% of November purchases have no cart event, vs 17% after; device-uniform
-- step change at the month boundary). Cart-derived metrics therefore use
-- 20201201-20210131. See docs/instrumentation_break.md and
-- 09_instrumentation_check.sql.

-- ===========================================================================
-- A. Session-scoped funnel (INVALID for this store -- retained as the foil)
-- ===========================================================================
WITH sessions AS (
  SELECT
    user_pseudo_id,
    (SELECT value.int_value FROM UNNEST(event_params)
     WHERE key = 'ga_session_id')                  AS session_id,
    MAX(IF(event_name = 'view_item', 1, 0))        AS viewed_item,
    MAX(IF(event_name = 'add_to_cart', 1, 0))      AS added_to_cart,
    MAX(IF(event_name = 'begin_checkout', 1, 0))   AS began_checkout,
    MAX(IF(event_name = 'purchase', 1, 0))         AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'  -- restricted; see docs/instrumentation_break.md
  GROUP BY user_pseudo_id, session_id
  HAVING session_id IS NOT NULL
),
step_counts AS (
  SELECT
    COUNT(*)            AS all_sessions,
    SUM(viewed_item)    AS view_item,
    SUM(added_to_cart)  AS add_to_cart,
    SUM(began_checkout) AS begin_checkout,
    SUM(purchased)      AS purchase
  FROM sessions
),
unpivoted AS (
  SELECT 0 AS step_order, 'all_sessions' AS step, all_sessions AS n FROM step_counts
  UNION ALL SELECT 1, 'view_item',      view_item      FROM step_counts
  UNION ALL SELECT 2, 'add_to_cart',    add_to_cart    FROM step_counts
  UNION ALL SELECT 3, 'begin_checkout', begin_checkout FROM step_counts
  UNION ALL SELECT 4, 'purchase',       purchase       FROM step_counts
)
SELECT
  step_order,
  step,
  n AS sessions,
  SAFE_DIVIDE(n, FIRST_VALUE(n) OVER (ORDER BY step_order)) AS share_of_all,
  SAFE_DIVIDE(n, LAG(n) OVER (ORDER BY step_order))         AS step_conversion,
  -- flag the impossibility: a true funnel step cannot exceed its predecessor
  SAFE_DIVIDE(n, LAG(n) OVER (ORDER BY step_order)) > 1     AS impossible_step
FROM unpivoted
ORDER BY step_order;


-- ===========================================================================
-- B. User-scoped funnel: did this person ever reach each step in the window?
-- Valid, but it answers a different question -- and it inherits the
-- device-scoping of user_pseudo_id, so one person on two devices is two users.
-- ===========================================================================
WITH users AS (
  SELECT
    user_pseudo_id,
    MAX(IF(event_name = 'view_item', 1, 0))      AS viewed_item,
    MAX(IF(event_name = 'add_to_cart', 1, 0))    AS added_to_cart,
    MAX(IF(event_name = 'begin_checkout', 1, 0)) AS began_checkout,
    MAX(IF(event_name = 'purchase', 1, 0))       AS purchased
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20210131'  -- restricted; see docs/instrumentation_break.md
  GROUP BY user_pseudo_id
),
step_counts AS (
  SELECT
    COUNT(*)            AS all_users,
    SUM(viewed_item)    AS view_item,
    SUM(added_to_cart)  AS add_to_cart,
    SUM(began_checkout) AS begin_checkout,
    SUM(purchased)      AS purchase
  FROM users
),
unpivoted AS (
  SELECT 0 AS step_order, 'all_users' AS step, all_users AS n FROM step_counts
  UNION ALL SELECT 1, 'view_item',      view_item      FROM step_counts
  UNION ALL SELECT 2, 'add_to_cart',    add_to_cart    FROM step_counts
  UNION ALL SELECT 3, 'begin_checkout', begin_checkout FROM step_counts
  UNION ALL SELECT 4, 'purchase',       purchase       FROM step_counts
)
SELECT
  step_order,
  step,
  n AS users,
  SAFE_DIVIDE(n, FIRST_VALUE(n) OVER (ORDER BY step_order)) AS share_of_all,
  SAFE_DIVIDE(n, LAG(n) OVER (ORDER BY step_order))         AS step_conversion,
  SAFE_DIVIDE(n, LAG(n) OVER (ORDER BY step_order)) > 1     AS impossible_step
FROM unpivoted
ORDER BY step_order;


-- ===========================================================================
-- C. Purchase-anchored lookback: for each purchase, did the buyer add to cart
-- at ANY earlier point, in this session or a previous one?
--
-- This is the construction that survives cross-session carts. It also
-- partitions purchases into the three cases that matter operationally:
-- same-session cart, prior-session cart, and no cart at all (which would be a
-- tracking gap rather than a behaviour).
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
    p.purchase_session,
    p.t_purchase,
    MAX(c.t_cart)                                              AS t_last_cart,
    MAX(IF(c.cart_session = p.purchase_session, c.t_cart, NULL)) AS t_same_session_cart
  FROM purchases p
  LEFT JOIN carts c
    ON  c.user_pseudo_id = p.user_pseudo_id
    AND c.t_cart <= p.t_purchase
  GROUP BY p.user_pseudo_id, p.purchase_session, p.t_purchase
)
SELECT
  COUNT(*)                                        AS purchase_events,
  COUNTIF(t_same_session_cart IS NOT NULL)        AS cart_same_session,
  COUNTIF(t_same_session_cart IS NULL
          AND t_last_cart IS NOT NULL)            AS cart_prior_session_only,
  COUNTIF(t_last_cart IS NULL)                    AS no_prior_cart,
  ROUND(SAFE_DIVIDE(COUNTIF(t_same_session_cart IS NOT NULL), COUNT(*)), 4)
                                                  AS share_same_session,
  ROUND(SAFE_DIVIDE(COUNTIF(t_same_session_cart IS NULL
                            AND t_last_cart IS NOT NULL), COUNT(*)), 4)
                                                  AS share_prior_session_only,
  ROUND(SAFE_DIVIDE(COUNTIF(t_last_cart IS NULL), COUNT(*)), 4)
                                                  AS share_no_cart
FROM matched;
