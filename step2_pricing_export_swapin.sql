-- Step 2: Manual override table + Cloud Billing Pricing Data Export swap-in SQL
-- Project: <PROJECT_ID>
-- NOTE: Once BigQuery Pricing Data Export (cloud_pricing_export) is enabled in
-- Cloud Billing Console, replace <BILLING_PROJECT> and <BILLING_DATASET> below,
-- deploy v_sku_unit_prices_source, and schedule the daily cache refresh query.

-- 1. Optional manual override table (leave empty for automatic mapping)
CREATE TABLE IF NOT EXISTS `<PROJECT_ID>.ag_finops.dim_model_sku_map` (
  log_model_id STRING NOT NULL,
  context_tier STRING NOT NULL,
  token_bucket STRING NOT NULL,
  region_scope STRING NOT NULL,
  sku_id STRING NOT NULL,
  display_model_name STRING NOT NULL,
  model_provider STRING,
  notes STRING
);

-- 2. Source view normalizing Pricing Data Export to USD per 1M tokens
-- (Uncomment and replace <BILLING_PROJECT>.<BILLING_DATASET> once Pricing Export is enabled)
/*
CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_sku_unit_prices_source` AS
WITH latest_daily_export AS (
  SELECT
    DATE(pricing_as_of_time) AS effective_date,
    service.id AS service_id,
    sku.id AS sku_id,
    sku.description AS sku_description,
    'USD' AS currency_code,
    account_currency_code,
    list_price,
    billing_account_price,
    pricing_unit,
    pricing_unit_description,
    sku_granular_usage_units,
    export_time
  FROM `<BILLING_PROJECT>.<BILLING_DATASET>.cloud_pricing_export`
  WHERE DATE(_PARTITIONTIME) >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
    AND (
      LOWER(IFNULL(sku_granular_usage_units, '')) = 'tokens'
      OR REGEXP_CONTAINS(TRIM(sku.description), r'(?i)^(Gemini|Claude)')
    )
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY DATE(pricing_as_of_time), sku.id
    ORDER BY export_time DESC
  ) = 1
),
tier0 AS (
  SELECT
    e.effective_date,
    e.service_id,
    e.sku_id,
    e.sku_description,
    e.currency_code,
    e.account_currency_code,
    CASE
      WHEN LOWER(IFNULL(e.sku_granular_usage_units, '')) = 'tokens'
        AND lp.pricing_unit_quantity > 0
        THEN (lp.usd_amount / lp.pricing_unit_quantity) * 1e6
      WHEN LOWER(IFNULL(e.pricing_unit_description, '')) LIKE '%million%'
        OR LOWER(IFNULL(e.pricing_unit, '')) LIKE '%10^6%'
        THEN lp.usd_amount
      WHEN lp.pricing_unit_quantity = 1000
        THEN lp.usd_amount * 1000
      ELSE lp.usd_amount
    END AS list_price_per_1m,
    CASE
      WHEN bp.usd_amount IS NULL THEN NULL
      WHEN LOWER(IFNULL(e.sku_granular_usage_units, '')) = 'tokens'
        AND bp.pricing_unit_quantity > 0
        THEN (bp.usd_amount / bp.pricing_unit_quantity) * 1e6
      WHEN LOWER(IFNULL(e.pricing_unit_description, '')) LIKE '%million%'
        OR LOWER(IFNULL(e.pricing_unit, '')) LIKE '%10^6%'
        THEN bp.usd_amount
      WHEN bp.pricing_unit_quantity = 1000
        THEN bp.usd_amount * 1000
      ELSE bp.usd_amount
    END AS contract_price_per_1m
  FROM latest_daily_export e
  CROSS JOIN UNNEST(e.list_price.tiered_rates) AS lp
  LEFT JOIN UNNEST(e.billing_account_price.tiered_rates) AS bp
    ON lp.start_usage_amount = bp.start_usage_amount
  WHERE lp.start_usage_amount = 0
)
SELECT
  effective_date,
  service_id,
  sku_id,
  sku_description,
  currency_code,
  account_currency_code,
  CAST(list_price_per_1m AS NUMERIC) AS list_price_per_1m,
  CAST(COALESCE(contract_price_per_1m, list_price_per_1m) AS NUMERIC) AS effective_price_per_1m,
  CAST(
    SAFE_DIVIDE(
      list_price_per_1m - COALESCE(contract_price_per_1m, list_price_per_1m),
      NULLIF(list_price_per_1m, 0)
    ) * 100 AS NUMERIC
  ) AS effective_discount_pct,
  'BQ_PRICING_EXPORT' AS price_source
FROM tier0;

-- Daily BigQuery Scheduled Query (run once per day, e.g. 06:00 UTC)
CREATE OR REPLACE TABLE `<PROJECT_ID>.ag_finops.dim_sku_unit_prices_cache`
PARTITION BY effective_date
CLUSTER BY sku_id AS
SELECT * FROM `<PROJECT_ID>.ag_finops.v_sku_unit_prices_source`;

CREATE OR REPLACE TABLE `<PROJECT_ID>.ag_finops.dim_sku_latest_prices_cache`
CLUSTER BY sku_id AS
SELECT * FROM `<PROJECT_ID>.ag_finops.dim_sku_unit_prices_cache`
QUALIFY ROW_NUMBER() OVER (
  PARTITION BY sku_id ORDER BY effective_date DESC
) = 1;

CREATE OR REPLACE TABLE `<PROJECT_ID>.ag_finops.dim_auto_model_sku_map_cache`
CLUSTER BY region_scope, canonical_model_key, token_bucket AS
SELECT * FROM `<PROJECT_ID>.ag_finops.v_auto_model_sku_map_source`;
*/
