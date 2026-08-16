-- 06_product_affinity.sql
-- Question: which products are bought together more often than their
-- individual popularity would predict?
--
-- Raw co-occurrence counts just rank the popular items against each other. The
-- useful quantity is LIFT: P(A and B) / (P(A) * P(B)). Lift > 1 means the pair
-- co-occurs more than independence predicts.
--
-- BigQuery features: UNNEST on the repeated `items` record, self-join on
-- transaction with an item_id inequality to get unordered pairs without
-- duplicates.
--
-- KNOWN DATA ISSUE (from 08, check 3): 906 of 5,692 purchase events (15.9%)
-- have no transaction_id. This analysis keys on transaction_id, so it silently
-- drops that sixth of orders. The exclusion is not random -- if missing ids
-- concentrate in any particular checkout path, the affinity ranking is biased
-- toward the paths that do emit ids. Quantified in the coverage query below;
-- run it before quoting any lift figure.

WITH purchases AS (
  SELECT
    (SELECT value.string_value FROM UNNEST(event_params)
     WHERE key = 'transaction_id')  AS transaction_id,
    item.item_name                  AS item_name
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`,
       UNNEST(items) AS item
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
    AND event_name = 'purchase'
    AND item.item_name IS NOT NULL
),
distinct_items AS (
  SELECT DISTINCT transaction_id, item_name
  FROM purchases
  WHERE transaction_id IS NOT NULL
),
n_orders AS (
  SELECT COUNT(DISTINCT transaction_id) AS total FROM distinct_items
),
item_freq AS (
  SELECT item_name, COUNT(DISTINCT transaction_id) AS orders
  FROM distinct_items
  GROUP BY item_name
),
pairs AS (
  SELECT
    a.item_name AS item_a,
    b.item_name AS item_b,
    COUNT(DISTINCT a.transaction_id) AS orders_together
  FROM distinct_items a
  JOIN distinct_items b
    ON a.transaction_id = b.transaction_id
   AND a.item_name < b.item_name       -- unordered pairs, no self-pairs
  GROUP BY item_a, item_b
)
SELECT
  p.item_a,
  p.item_b,
  p.orders_together,
  fa.orders AS orders_a,
  fb.orders AS orders_b,
  ROUND(SAFE_DIVIDE(p.orders_together, n.total), 5)        AS p_both,
  ROUND(SAFE_DIVIDE(p.orders_together, fa.orders), 4)      AS confidence_a_to_b,
  ROUND(
    SAFE_DIVIDE(p.orders_together / n.total,
                (fa.orders / n.total) * (fb.orders / n.total)), 2) AS lift
FROM pairs p
JOIN item_freq fa ON fa.item_name = p.item_a
JOIN item_freq fb ON fb.item_name = p.item_b
CROSS JOIN n_orders n
WHERE p.orders_together >= 15          -- floor: lift on 2 orders is noise
ORDER BY lift DESC
LIMIT 30;


-- ---------------------------------------------------------------------------
-- Top items by revenue and by order count. Included because the two rankings
-- disagree, and which one a merchandiser wants depends on the question.
-- ---------------------------------------------------------------------------
SELECT
  item.item_name,
  COUNT(DISTINCT (SELECT value.string_value FROM UNNEST(event_params)
                  WHERE key = 'transaction_id'))     AS orders,
  SUM(item.quantity)                                 AS units,
  ROUND(SUM(item.item_revenue_in_usd), 2)            AS revenue,
  ROUND(SAFE_DIVIDE(SUM(item.item_revenue_in_usd),
                    SUM(item.quantity)), 2)          AS revenue_per_unit
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`,
     UNNEST(items) AS item
WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
  AND event_name = 'purchase'
GROUP BY item.item_name
ORDER BY revenue DESC
LIMIT 25;


-- ---------------------------------------------------------------------------
-- Coverage check for the exclusion above: how many orders and how much revenue
-- does the missing-transaction_id population represent, and does it differ
-- from the retained population on order value?
-- ---------------------------------------------------------------------------
SELECT
  COUNTIF(txn IS NOT NULL)                                   AS orders_with_id,
  COUNTIF(txn IS NULL)                                       AS orders_without_id,
  ROUND(SAFE_DIVIDE(COUNTIF(txn IS NULL), COUNT(*)), 4)      AS share_dropped,
  ROUND(AVG(IF(txn IS NOT NULL, revenue, NULL)), 2)          AS mean_value_with_id,
  ROUND(AVG(IF(txn IS NULL, revenue, NULL)), 2)              AS mean_value_without_id
FROM (
  SELECT
    (SELECT value.string_value FROM UNNEST(event_params)
     WHERE key = 'transaction_id')                AS txn,
    ecommerce.purchase_revenue_in_usd             AS revenue
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20210131'
    AND event_name = 'purchase'
);
