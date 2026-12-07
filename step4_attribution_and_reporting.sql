-- Step 4: Deploy the Materialized View, attribution, and reporting views
-- Project: <PROJECT_ID>
-- Region Scope: GLOBAL

-- 1. Incremental Materialized View (typed columnar reads, 5-min refresh)
CREATE MATERIALIZED VIEW IF NOT EXISTS `<PROJECT_ID>.ag_finops.mv_user_tokens_daily`
PARTITION BY DATE(usage_day_ts)
CLUSTER BY user_id, log_model_id
OPTIONS (
  enable_refresh = true,
  refresh_interval_minutes = 5
)
AS
SELECT
  TIMESTAMP_TRUNC(timestamp, DAY) AS usage_day_ts,
  labels.user_id AS user_id,
  labels.model AS log_model_id,
  labels.model_provider AS model_provider,
  labels.client_name AS client_name,
  jsonpayload_v1_inferenceresponselog.metadata.quotatype AS quota_type,
  IF(
    IFNULL(SAFE_CAST(
      jsonpayload_v1_inferenceresponselog.metadata.prompttokencount
      AS INT64
    ), 0) > 200000,
    'LONG_CONTEXT',
    'STANDARD'
  ) AS context_tier,
  COUNT(*) AS request_count,
  SUM(
    GREATEST(
      IFNULL(SAFE_CAST(
        jsonpayload_v1_inferenceresponselog.metadata.prompttokencount
        AS INT64
      ), 0)
      - IFNULL(SAFE_CAST(
        jsonpayload_v1_inferenceresponselog.metadata.cachedcontenttokencount
        AS INT64
      ), 0),
      0
    )
  ) AS uncached_input_tokens,
  SUM(
    IFNULL(SAFE_CAST(
      jsonpayload_v1_inferenceresponselog.metadata.cachedcontenttokencount
      AS INT64
    ), 0)
  ) AS cached_input_tokens,
  SUM(
    IFNULL(SAFE_CAST(
      jsonpayload_v1_inferenceresponselog.metadata.candidatestokencount
      AS INT64
    ), 0)
    + IFNULL(SAFE_CAST(
      jsonpayload_v1_inferenceresponselog.metadata.thoughtstokencount
      AS INT64
    ), 0)
  ) AS output_tokens
FROM
  `<PROJECT_ID>.ag_finops_raw.businessaicode_googleapis_com_inference_response`
WHERE timestamp IS NOT NULL
  AND labels.model IS NOT NULL
GROUP BY 1, 2, 3, 4, 5, 6, 7;

-- 2. Unpivoted token view (strips "user:" prefix; deduplicates request_count)
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_user_tokens_daily` AS
WITH unpivoted AS (
  SELECT
    DATE(usage_day_ts) AS usage_date,
    REGEXP_REPLACE(IFNULL(user_id, 'unknown'), r'^user:', '') AS user_email,
    log_model_id,
    IFNULL(model_provider, 'unknown') AS model_provider,
    IFNULL(client_name, 'unknown') AS client_name,
    IFNULL(quota_type, 'UNKNOWN_QUOTA') AS quota_type,
    context_tier,
    token_bucket,
    request_count,
    tokens
  FROM `<PROJECT_ID>.ag_finops.mv_user_tokens_daily`
  UNPIVOT (
    tokens FOR token_bucket IN (
      uncached_input_tokens AS 'INPUT_UNCACHED',
      cached_input_tokens AS 'INPUT_CACHED_READ',
      output_tokens AS 'OUTPUT'
    )
  )
  WHERE tokens > 0
)
SELECT
  usage_date,
  user_email,
  log_model_id,
  model_provider,
  client_name,
  quota_type,
  context_tier,
  token_bucket,
  IF(
    ROW_NUMBER() OVER (
      PARTITION BY usage_date, user_email, log_model_id, model_provider,
        client_name, quota_type, context_tier
      ORDER BY token_bucket
    ) = 1,
    request_count,
    0
  ) AS request_count,
  tokens
FROM unpivoted;

-- 3. Cost attribution view (REGION_SCOPE = 'GLOBAL')
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_user_cost_attribution_daily` AS
WITH manual_override AS (
  SELECT * FROM `<PROJECT_ID>.ag_finops.dim_model_sku_map`
  WHERE region_scope IN ('GLOBAL', 'GLOBAL')
    AND sku_id IS NOT NULL
    AND sku_id != ''
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY log_model_id, context_tier, token_bucket
    ORDER BY IF(region_scope = 'GLOBAL', 0, 1)
  ) = 1
),
auto_map AS (
  SELECT * FROM `<PROJECT_ID>.ag_finops.dim_auto_model_sku_map_cache`
  WHERE region_scope IN ('GLOBAL', 'GLOBAL')
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY canonical_model_key, context_tier, token_bucket
    ORDER BY IF(region_scope = 'GLOBAL', 0, 1)
  ) = 1
),
tokens_with_key AS (
  SELECT
    t.*,
    REGEXP_REPLACE(
      REGEXP_REPLACE(
        TRIM(
          REGEXP_REPLACE(
            LOWER(t.log_model_id),
            r'(?:@20\d{6}|-(?:thinking|preview|exp|experimental|latest|ga|20\d{6}|\d{2}-\d{2}|\d{3}))\b',
            ''
          )
        ),
        r'[-._\s]+',
        ' '
      ),
      r'^claude (\d+(?: \d+)?) (opus|sonnet|haiku)$',
      r'claude \2 \1'
    ) AS canonical_model_key
  FROM `<PROJECT_ID>.ag_finops.v_user_tokens_daily` t
),
resolved AS (
  SELECT
    t.*,
    COALESCE(m_ex.sku_id, m_st.sku_id, a_ex.sku_id, a_st.sku_id) AS resolved_sku_id,
    COALESCE(
      m_ex.display_model_name, m_st.display_model_name,
      a_ex.auto_display_model_name, a_st.auto_display_model_name,
      t.log_model_id
    ) AS resolved_model_name,
    COALESCE(mu_ex.sku_id, mu_st.sku_id, au_ex.sku_id, au_st.sku_id) AS uncached_ref_sku_id,
    CASE
      WHEN COALESCE(m_ex.sku_id, m_st.sku_id) IS NOT NULL THEN 'MANUAL_OVERRIDE'
      WHEN a_ex.sku_id IS NOT NULL THEN 'AUTO_REGEX'
      WHEN a_st.sku_id IS NOT NULL THEN 'AUTO_REGEX_FLAT_FALLBACK'
      ELSE 'UNMAPPED'
    END AS match_method
  FROM tokens_with_key t
  LEFT JOIN manual_override m_ex
    ON t.log_model_id = m_ex.log_model_id
    AND t.context_tier = m_ex.context_tier
    AND t.token_bucket = m_ex.token_bucket
  LEFT JOIN manual_override m_st
    ON t.log_model_id = m_st.log_model_id
    AND m_st.context_tier = 'STANDARD'
    AND t.token_bucket = m_st.token_bucket
  LEFT JOIN auto_map a_ex
    ON t.canonical_model_key = a_ex.canonical_model_key
    AND t.context_tier = a_ex.context_tier
    AND t.token_bucket = a_ex.token_bucket
  LEFT JOIN auto_map a_st
    ON t.canonical_model_key = a_st.canonical_model_key
    AND a_st.context_tier = 'STANDARD'
    AND t.token_bucket = a_st.token_bucket
  LEFT JOIN manual_override mu_ex
    ON t.token_bucket = 'INPUT_CACHED_READ'
    AND t.log_model_id = mu_ex.log_model_id
    AND t.context_tier = mu_ex.context_tier
    AND mu_ex.token_bucket = 'INPUT_UNCACHED'
  LEFT JOIN manual_override mu_st
    ON t.token_bucket = 'INPUT_CACHED_READ'
    AND t.log_model_id = mu_st.log_model_id
    AND mu_st.context_tier = 'STANDARD'
    AND mu_st.token_bucket = 'INPUT_UNCACHED'
  LEFT JOIN auto_map au_ex
    ON t.token_bucket = 'INPUT_CACHED_READ'
    AND t.canonical_model_key = au_ex.canonical_model_key
    AND t.context_tier = au_ex.context_tier
    AND au_ex.token_bucket = 'INPUT_UNCACHED'
  LEFT JOIN auto_map au_st
    ON t.token_bucket = 'INPUT_CACHED_READ'
    AND t.canonical_model_key = au_st.canonical_model_key
    AND au_st.context_tier = 'STANDARD'
    AND au_st.token_bucket = 'INPUT_UNCACHED'
)
SELECT
  r.usage_date,
  r.user_email,
  r.log_model_id,
  r.canonical_model_key,
  r.resolved_model_name AS model_name,
  r.model_provider,
  r.client_name,
  r.quota_type,
  r.context_tier,
  r.token_bucket,
  r.resolved_sku_id AS sku_id,
  r.match_method,
  COALESCE(p_day.sku_description, p_lat.sku_description) AS sku_description,
  'USD' AS currency_code,
  COALESCE(p_day.price_source, p_lat.price_source, 'UNMAPPED') AS price_source,
  r.request_count,
  r.tokens,
  COALESCE(p_day.list_price_per_1m, p_lat.list_price_per_1m) AS list_price_per_1m,
  COALESCE(p_day.effective_price_per_1m, p_lat.effective_price_per_1m) AS effective_price_per_1m,
  ROUND(
    (r.tokens / 1e6) * COALESCE(p_day.list_price_per_1m, p_lat.list_price_per_1m),
    6
  ) AS list_cost_usd,
  ROUND(
    (r.tokens / 1e6) * COALESCE(p_day.effective_price_per_1m, p_lat.effective_price_per_1m),
    6
  ) AS estimated_cost_usd,
  CASE
    WHEN r.token_bucket = 'INPUT_CACHED_READ'
      AND COALESCE(pu_day.effective_price_per_1m, pu_lat.effective_price_per_1m) IS NOT NULL
      AND COALESCE(p_day.effective_price_per_1m, p_lat.effective_price_per_1m) IS NOT NULL
      THEN ROUND(
        GREATEST(
          (r.tokens / 1e6) * (
            COALESCE(pu_day.effective_price_per_1m, pu_lat.effective_price_per_1m)
            - COALESCE(p_day.effective_price_per_1m, p_lat.effective_price_per_1m)
          ),
          0
        ),
        6
      )
    ELSE CAST(0 AS NUMERIC)
  END AS estimated_cache_savings_usd,
  (r.resolved_sku_id IS NULL
    OR COALESCE(p_day.effective_price_per_1m, p_lat.effective_price_per_1m) IS NULL)
    AS is_unmapped_or_unpriced
FROM resolved r
LEFT JOIN `<PROJECT_ID>.ag_finops.dim_sku_unit_prices_cache` p_day
  ON r.resolved_sku_id = p_day.sku_id AND r.usage_date = p_day.effective_date
LEFT JOIN `<PROJECT_ID>.ag_finops.dim_sku_latest_prices_cache` p_lat
  ON r.resolved_sku_id = p_lat.sku_id
LEFT JOIN `<PROJECT_ID>.ag_finops.dim_sku_unit_prices_cache` pu_day
  ON r.uncached_ref_sku_id = pu_day.sku_id AND r.usage_date = pu_day.effective_date
LEFT JOIN `<PROJECT_ID>.ag_finops.dim_sku_latest_prices_cache` pu_lat
  ON r.uncached_ref_sku_id = pu_lat.sku_id;

-- 4. Primary BI reporting view
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_report_user_model_daily` AS
SELECT
  usage_date,
  user_email,
  model_name,
  log_model_id,
  model_provider,
  client_name,
  STRING_AGG(
    DISTINCT IF(match_method = 'AUTO_REGEX_FLAT_FALLBACK', 'AUTO_REGEX', match_method),
    ', '
    ORDER BY IF(match_method = 'AUTO_REGEX_FLAT_FALLBACK', 'AUTO_REGEX', match_method)
  ) AS match_methods,
  SUM(request_count) AS request_count,
  SUM(IF(token_bucket = 'INPUT_UNCACHED', tokens, 0)) AS input_uncached_tokens,
  SUM(IF(token_bucket = 'INPUT_CACHED_READ', tokens, 0)) AS input_cached_tokens,
  SUM(IF(token_bucket = 'OUTPUT', tokens, 0)) AS output_tokens,
  SUM(tokens) AS total_tokens,
  ROUND(
    SAFE_DIVIDE(
      SUM(IF(token_bucket = 'INPUT_CACHED_READ', tokens, 0)),
      NULLIF(
        SUM(IF(token_bucket IN ('INPUT_UNCACHED', 'INPUT_CACHED_READ'), tokens, 0)),
        0
      )
    ) * 100,
    2
  ) AS cache_hit_rate_pct,
  ROUND(
    SUM(IF(token_bucket = 'INPUT_UNCACHED', IFNULL(estimated_cost_usd, 0), 0)),
    4
  ) AS uncached_input_cost_usd,
  ROUND(
    SUM(IF(token_bucket = 'INPUT_CACHED_READ', IFNULL(estimated_cost_usd, 0), 0)),
    4
  ) AS cached_read_cost_usd,
  ROUND(
    SUM(IF(token_bucket = 'OUTPUT', IFNULL(estimated_cost_usd, 0), 0)),
    4
  ) AS output_cost_usd,
  ROUND(SUM(IFNULL(estimated_cache_savings_usd, 0)), 4) AS estimated_cache_savings_usd,
  ROUND(
    SUM(IF(quota_type = 'REGULAR_QUOTA', IFNULL(estimated_cost_usd, 0), 0)),
    4
  ) AS in_pool_cost_usd,
  ROUND(
    SUM(IF(quota_type = 'OVERAGE_QUOTA', IFNULL(estimated_cost_usd, 0), 0)),
    4
  ) AS overage_cost_usd,
  ROUND(SUM(IFNULL(list_cost_usd, 0)), 4) AS total_list_cost_usd,
  ROUND(SUM(IFNULL(estimated_cost_usd, 0)), 4) AS total_estimated_cost_usd,
  COUNTIF(is_unmapped_or_unpriced) AS unmapped_rows
FROM `<PROJECT_ID>.ag_finops.v_user_cost_attribution_daily`
GROUP BY 1, 2, 3, 4, 5, 6;

-- 5. Unmapped-model guardrail view
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_unmapped_model_tokens` AS
SELECT
  log_model_id,
  canonical_model_key,
  model_provider,
  context_tier,
  token_bucket,
  sku_id,
  match_method,
  MIN(usage_date) AS first_seen_date,
  MAX(usage_date) AS last_seen_date,
  COUNT(DISTINCT user_email) AS affected_users,
  SUM(tokens) AS unpriced_tokens
FROM `<PROJECT_ID>.ag_finops.v_user_cost_attribution_daily`
WHERE is_unmapped_or_unpriced
GROUP BY 1, 2, 3, 4, 5, 6, 7
ORDER BY unpriced_tokens DESC;
