-- Step 5 (Bonus): Reconcile against Cloud Billing usage export
-- Deploy after enabling Standard/Detailed Cloud Billing Usage Export in Cloud Console.
-- Replace <BILLING_PROJECT> and <BILLING_DATASET> with your Billing Export location.
-- Linked Billing Account ID: <BILLING_ACCOUNT_ID>

-- 1. Granular daily reconciliation by model and token bucket (USD-normalized)
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_reconciliation_sku_daily` AS
WITH log_overage AS (
  SELECT
    usage_date,
    canonical_model_key,
    ANY_VALUE(model_name) AS model_name,
    ANY_VALUE(model_provider) AS model_provider,
    token_bucket,
    SUM(tokens) AS log_overage_tokens,
    ROUND(SUM(IFNULL(estimated_cost_usd, 0)), 6) AS log_overage_cost_usd,
    COALESCE(
      MIN(IF(context_tier = 'STANDARD', effective_price_per_1m, NULL)),
      MIN(effective_price_per_1m)
    ) AS unit_price_per_1m
  FROM `<PROJECT_ID>.ag_finops.v_user_cost_attribution_daily`
  WHERE quota_type = 'OVERAGE_QUOTA'
  GROUP BY 1, 2, 5
),
billing_raw AS (
  SELECT
    DATE(usage_start_time) AS usage_date,
    sku.id AS sku_id,
    TRIM(sku.description) AS sku_description,
    REGEXP_REPLACE(
      TRIM(
        COALESCE(
          REGEXP_EXTRACT(
            LOWER(TRIM(sku.description)),
            r'^(gemini\s+\d+(?:[.\s]\d+)?\s+(?:flash\s+lite|pro|flash|\w+))'
          ),
          REGEXP_EXTRACT(
            LOWER(TRIM(sku.description)),
            r'^(claude\s+(?:opus|sonnet|haiku)\s+\d+(?:[.\s]\d+)?)'
          ),
          REGEXP_REPLACE(
            REGEXP_EXTRACT(
              LOWER(TRIM(sku.description)),
              r'^(claude\s+\d+(?:[.\s]\d+)?\s+(?:opus|sonnet|haiku))'
            ),
            r'^claude\s+(\d+(?:[.\s]\d+)?)\s+(opus|sonnet|haiku)$',
            r'claude \2 \1'
          )
        )
      ),
      r'[.\s]+',
      ' '
    ) AS canonical_model_key,
    CASE
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)Input Cache Write')
        THEN 'INPUT_CACHE_WRITE'
      WHEN REGEXP_CONTAINS(
        sku.description,
        r'(?i)(Input Text Caching|Text Input Caching|Input Cache Read)'
      ) THEN 'INPUT_CACHED_READ'
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)(Text Output|Output Tokens)')
        THEN 'OUTPUT'
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)(Text Input|Input Tokens)')
        THEN 'INPUT_UNCACHED'
      ELSE NULL
    END AS billing_bucket,
    CAST(
      ROUND(
        SUM(
          CASE
            WHEN LOWER(IFNULL(usage.unit, '')) IN ('count', 'tokens')
              THEN usage.amount
            WHEN LOWER(IFNULL(usage.pricing_unit, '')) LIKE '%10^6%'
              OR LOWER(IFNULL(usage.pricing_unit, '')) LIKE '%million%'
              THEN usage.amount_in_pricing_units * 1e6
            WHEN LOWER(IFNULL(usage.pricing_unit, '')) LIKE '%1000%'
              THEN usage.amount_in_pricing_units * 1000
            ELSE usage.amount_in_pricing_units
          END
        )
      ) AS INT64
    ) AS billing_tokens,
    ROUND(
      SUM(cost / COALESCE(NULLIF(currency_conversion_rate, 0), 1.0)),
      6
    ) AS billing_gross_usd,
    ROUND(
      SUM(
        (cost + IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) AS c), 0))
        / COALESCE(NULLIF(currency_conversion_rate, 0), 1.0)
      ),
      6
    ) AS billing_net_usd
  FROM `<BILLING_PROJECT>.<BILLING_DATASET>.gcp_billing_export_v1_<BILLING_ACCOUNT_ID>`
  WHERE project.id = '<PROJECT_ID>'
    AND DATE(_PARTITIONTIME) >= DATE_SUB(CURRENT_DATE(), INTERVAL 92 DAY)
    AND DATE(usage_start_time) >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
    AND REGEXP_CONTAINS(
      TRIM(sku.description),
      r'(?i)^(Gemini\s+\d|Claude\s+(?:Opus|Sonnet|Haiku|\d)).*(Input|Caching|Cache Read|Cache Write|Output)'
    )
    AND NOT REGEXP_CONTAINS(
      TRIM(sku.description),
      r'(?i)(Batch|Flex|Priority|Deferred|Off-?Peak|Audio|Video|Image|Live|Tuned|Tuning|Embed|Ground|Storage)'
    )
  GROUP BY 1, 2, 3, 4, 5
),
billing_by_bucket AS (
  SELECT
    usage_date,
    canonical_model_key,
    IF(billing_bucket = 'INPUT_CACHE_WRITE', 'INPUT_UNCACHED', billing_bucket) AS token_bucket,
    SUM(billing_tokens) AS billing_tokens,
    ROUND(SUM(billing_gross_usd), 6) AS billing_gross_usd,
    ROUND(SUM(billing_net_usd), 6) AS billing_net_usd,
    SUM(IF(billing_bucket = 'INPUT_CACHE_WRITE', billing_tokens, 0)) AS claude_cache_write_tokens,
    ROUND(
      SUM(IF(billing_bucket = 'INPUT_CACHE_WRITE', billing_gross_usd, 0)), 6
    ) AS claude_cache_write_gross_usd
  FROM billing_raw
  WHERE canonical_model_key IS NOT NULL AND billing_bucket IS NOT NULL
  GROUP BY 1, 2, 3
)
SELECT
  COALESCE(l.usage_date, b.usage_date) AS usage_date,
  COALESCE(l.canonical_model_key, b.canonical_model_key) AS canonical_model_key,
  COALESCE(
    l.model_name,
    INITCAP(REGEXP_REPLACE(b.canonical_model_key, r'(\d)\s+(\d)', r'\1.\2'))
  ) AS model_name,
  COALESCE(
    l.model_provider,
    IF(STARTS_WITH(b.canonical_model_key, 'claude'), 'Anthropic', 'Google')
  ) AS model_provider,
  COALESCE(l.token_bucket, b.token_bucket) AS token_bucket,
  IFNULL(l.log_overage_tokens, 0) AS log_overage_tokens,
  IFNULL(b.billing_tokens, 0) AS billing_export_tokens,
  IFNULL(b.billing_tokens, 0) - IFNULL(l.log_overage_tokens, 0) AS token_delta,
  IFNULL(l.log_overage_cost_usd, 0) AS log_overage_cost_usd,
  IFNULL(b.billing_gross_usd, 0) AS billing_export_gross_usd,
  IFNULL(b.billing_net_usd, 0) AS billing_export_net_usd,
  IFNULL(b.claude_cache_write_tokens, 0) AS claude_cache_write_tokens,
  ROUND(
    IF(
      IFNULL(b.claude_cache_write_tokens, 0) > 0
      AND l.unit_price_per_1m IS NOT NULL,
      b.claude_cache_write_gross_usd
      - (b.claude_cache_write_tokens / 1e6 * l.unit_price_per_1m),
      0
    ),
    6
  ) AS claude_cache_write_uplift_usd,
  ROUND(IFNULL(b.billing_gross_usd, 0) - IFNULL(l.log_overage_cost_usd, 0), 6) AS gross_variance_usd
FROM log_overage AS l
FULL OUTER JOIN billing_by_bucket AS b
  ON l.usage_date = b.usage_date
  AND l.canonical_model_key = b.canonical_model_key
  AND l.token_bucket = b.token_bucket;

-- 2. Executive daily reconciliation by model
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_reconciliation_model_daily` AS
WITH in_pool AS (
  SELECT
    usage_date,
    canonical_model_key,
    ROUND(SUM(IFNULL(estimated_cost_usd, 0)), 4) AS log_in_pool_cost_usd
  FROM `<PROJECT_ID>.ag_finops.v_user_cost_attribution_daily`
  WHERE quota_type = 'REGULAR_QUOTA'
  GROUP BY 1, 2
),
agg AS (
  SELECT
    usage_date,
    canonical_model_key,
    ANY_VALUE(model_name) AS model_name,
    ANY_VALUE(model_provider) AS model_provider,
    SUM(log_overage_tokens) AS log_overage_tokens,
    SUM(billing_export_tokens) AS billing_export_tokens,
    SUM(token_delta) AS token_delta,
    ROUND(SUM(log_overage_cost_usd), 4) AS log_overage_cost_usd,
    ROUND(SUM(billing_export_gross_usd), 4) AS billing_export_gross_usd,
    ROUND(SUM(billing_export_net_usd), 4) AS billing_export_net_usd,
    SUM(claude_cache_write_tokens) AS claude_cache_write_tokens,
    ROUND(SUM(claude_cache_write_uplift_usd), 4) AS claude_cache_write_uplift_usd,
    ROUND(SUM(gross_variance_usd), 4) AS gross_variance_usd
  FROM `<PROJECT_ID>.ag_finops.v_reconciliation_sku_daily`
  GROUP BY 1, 2
)
SELECT
  a.usage_date,
  a.model_name,
  a.model_provider,
  IFNULL(p.log_in_pool_cost_usd, 0) AS log_in_pool_cost_usd,
  a.log_overage_tokens,
  a.billing_export_tokens,
  a.token_delta,
  a.log_overage_cost_usd,
  a.billing_export_gross_usd,
  a.billing_export_net_usd,
  a.claude_cache_write_tokens,
  a.claude_cache_write_uplift_usd,
  a.gross_variance_usd,
  ROUND(a.gross_variance_usd - a.claude_cache_write_uplift_usd, 4) AS unexplained_variance_usd,
  ROUND(
    SAFE_DIVIDE(
      a.gross_variance_usd - a.claude_cache_write_uplift_usd,
      NULLIF(a.billing_export_gross_usd, 0)
    ) * 100,
    4
  ) AS unexplained_variance_pct,
  CASE
    WHEN ABS(a.gross_variance_usd) <= 0.01 AND a.token_delta = 0
      THEN 'EXACT_MATCH'
    WHEN ABS(a.gross_variance_usd - a.claude_cache_write_uplift_usd) <= 0.01
      AND a.token_delta = 0
      THEN 'EXACT_MATCH_AFTER_CLAUDE_CACHE_WRITE'
    WHEN a.usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY)
      AND a.billing_export_tokens < a.log_overage_tokens
      THEN 'PENDING_BILLING_EXPORT'
    ELSE 'INVESTIGATE_VARIANCE'
  END AS reconciliation_status
FROM agg AS a
LEFT JOIN in_pool AS p
  ON a.usage_date = p.usage_date
  AND a.canonical_model_key = p.canonical_model_key;
