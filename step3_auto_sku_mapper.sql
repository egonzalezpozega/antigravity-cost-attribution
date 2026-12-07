-- Step 3: Deploy the automatic SKU mapper
-- Project: <PROJECT_ID>

CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_auto_model_sku_map_source` AS
WITH latest_skus AS (
  SELECT
    effective_date,
    service_id,
    sku_id,
    TRIM(sku_description) AS sku_description,
    effective_price_per_1m
  FROM `<PROJECT_ID>.ag_finops.dim_sku_latest_prices_cache`
),
parsed AS (
  SELECT
    effective_date,
    service_id,
    sku_id,
    sku_description,
    REGEXP_REPLACE(
      TRIM(
        COALESCE(
          REGEXP_EXTRACT(
            LOWER(sku_description),
            r'^(gemini\s+\d+(?:[.\s]\d+)?\s+(?:flash\s+lite|pro|flash|\w+))'
          ),
          REGEXP_EXTRACT(
            LOWER(sku_description),
            r'^(claude\s+(?:opus|sonnet|haiku)\s+\d+(?:[.\s]\d+)?)'
          ),
          REGEXP_REPLACE(
            REGEXP_EXTRACT(
              LOWER(sku_description),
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
      WHEN REGEXP_CONTAINS(sku_description, r'(?i)(\(Long\)|200001\s+to)')
        THEN 'LONG_CONTEXT'
      ELSE 'STANDARD'
    END AS context_tier,
    CASE
      WHEN REGEXP_CONTAINS(
        sku_description,
        r'(?i)(Input Text Caching|Text Input Caching|Input Cache Read)'
      ) THEN 'INPUT_CACHED_READ'
      WHEN REGEXP_CONTAINS(sku_description, r'(?i)(Text Output|Output Tokens)')
        THEN 'OUTPUT'
      WHEN REGEXP_CONTAINS(sku_description, r'(?i)(Text Input|Input Tokens)')
        THEN 'INPUT_UNCACHED'
      ELSE NULL
    END AS token_bucket,
    CASE
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'(?:—|-)\s*eu(?:\s*(?:—|-)|$)')
        THEN 'EU'
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'(?:—|-)\s*us(?:\s*(?:—|-)|$)')
        THEN 'US'
      ELSE 'GLOBAL'
    END AS region_scope,
    IF(REGEXP_CONTAINS(sku_description, r'\bGA\b'), 1, 0) AS is_ga_sku,
    IF(REGEXP_CONTAINS(sku_description, r'(?i)\bOnline\b'), 1, 0) AS is_online_sku
  FROM latest_skus
  WHERE REGEXP_CONTAINS(
      sku_description,
      r'(?i)^(Gemini\s+\d|Claude\s+(?:Opus|Sonnet|Haiku|\d)).*(Input|Caching|Cache Read|Output)'
    )
    AND NOT REGEXP_CONTAINS(
      sku_description,
      r'(?i)(Batch|Flex|Priority|Deferred|Off-?Peak|Audio|Video|Image|Live|Tuned|Tuning|Embed|Ground|Storage|Cache Write|Thinking Text Output|Thinking On|Transcribe|asia-|europe-|southamerica-|me-|australia-|northamerica-|africa-)'
    )
    AND (
      NOT REGEXP_CONTAINS(sku_description, r'(?i)\bRegional\b')
      OR REGEXP_CONTAINS(LOWER(sku_description), r'(?:—|-)\s*(?:eu|us)(?:\s*(?:—|-)|$)')
    )
)
SELECT
  canonical_model_key,
  context_tier,
  token_bucket,
  region_scope,
  sku_id,
  sku_description,
  CONCAT(
    INITCAP(REGEXP_REPLACE(canonical_model_key, r'(\d)\s+(\d)', r'\1.\2')),
    IF(context_tier = 'LONG_CONTEXT', ' (>200K)', '')
  ) AS auto_display_model_name
FROM parsed
WHERE canonical_model_key IS NOT NULL
  AND token_bucket IS NOT NULL
QUALIFY ROW_NUMBER() OVER (
  PARTITION BY canonical_model_key, context_tier, token_bucket, region_scope
  ORDER BY is_ga_sku DESC, is_online_sku DESC, effective_date DESC, sku_id ASC
) = 1;

-- Materialize the compact SKU map cache (~10 KB) for zero runtime regex overhead
CREATE OR REPLACE TABLE `<PROJECT_ID>.ag_finops.dim_auto_model_sku_map_cache`
CLUSTER BY region_scope, canonical_model_key, token_bucket AS
SELECT * FROM `<PROJECT_ID>.ag_finops.v_auto_model_sku_map_source`;

CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_auto_model_sku_map` AS
SELECT * FROM `<PROJECT_ID>.ag_finops.dim_auto_model_sku_map_cache`;
