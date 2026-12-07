#!/usr/bin/env bash
# ==============================================================================
# Antigravity Per-User Cost Attribution — End-to-End BigQuery Setup Script
# ==============================================================================
# Idempotently deploys Steps 1–6 (+ optional self-service /statusline view)
# from the Google Cloud "Antigravity Per-User Cost Attribution" guide.
#
# Supports two pricing modes:
#   1. Billing Pricing Export mode (--billing-project & --billing-dataset)
#   2. Day-1 Cloud Billing API bootstrap mode (default when no export provided)
#
# Usage:
#   ./setup_bq_finops.sh --project-id <GCP_PROJECT_ID> [options]
#
# Run with --help for all flags.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults
PROJECT_ID="${PROJECT_ID:-}"
BQ_LOCATION="${BQ_LOCATION:-US}"
REGION_SCOPE="${REGION_SCOPE:-GLOBAL}"
RAW_DATASET="${RAW_DATASET:-ag_finops_raw}"
FINOPS_DATASET="${FINOPS_DATASET:-ag_finops}"
SINK_NAME="${SINK_NAME:-ag-inference-response-to-bq}"
RETENTION_DAYS="${RETENTION_DAYS:-180}"
BILLING_PROJECT="${BILLING_PROJECT:-}"
BILLING_DATASET="${BILLING_DATASET:-}"
BILLING_ACCOUNT_ID="${BILLING_ACCOUNT_ID:-}"
WITH_STATUSLINE_VIEW="${WITH_STATUSLINE_VIEW:-true}"
BQ_LABEL="${BQ_LABEL:-}"

usage() {
  cat <<'EOF'
Usage: ./setup_bq_finops.sh --project-id <PROJECT_ID> [options]

Required:
  --project-id <ID>          Host GCP project running Antigravity / Gemini Enterprise

Optional:
  --bq-location <LOC>        BigQuery dataset location (default: US)
  --region-scope <SCOPE>     SKU region scope: GLOBAL, US, or EU (default: GLOBAL)
  --raw-dataset <NAME>       Raw log sink dataset (default: ag_finops_raw)
  --finops-dataset <NAME>    Curated FinOps dataset (default: ag_finops)
  --sink-name <NAME>         Cloud Logging sink name (default: ag-inference-response-to-bq)
  --retention-days <N>       Partition expiration on raw logs; 0 = unlimited (default: 180)
  --billing-project <ID>     Project containing Cloud Billing BQ export (optional)
  --billing-dataset <NAME>   Dataset containing cloud_pricing_export / gcp_billing_export_v1_*
  --billing-account-id <ID>  Cloud Billing Account ID (auto-detected if omitted)
  --no-statusline-view       Skip deploying ag_finops.v_my_usage_summary
  --bq-label <K:V>           Optional BigQuery job/dataset label (e.g. team:finops)
  -h, --help                 Show this help message

Examples:
  # Day-1 Bootstrap (no BigQuery Billing Export yet):
  ./setup_bq_finops.sh --project-id my-antigravity-project

  # With existing BigQuery Billing Pricing + Usage Export:
  ./setup_bq_finops.sh \
    --project-id my-antigravity-project \
    --billing-project my-billing-proj \
    --billing-dataset billing_export
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id) PROJECT_ID="$2"; shift 2 ;;
    --bq-location) BQ_LOCATION="$2"; shift 2 ;;
    --region-scope) REGION_SCOPE="$(echo "$2" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --raw-dataset) RAW_DATASET="$2"; shift 2 ;;
    --finops-dataset) FINOPS_DATASET="$2"; shift 2 ;;
    --sink-name) SINK_NAME="$2"; shift 2 ;;
    --retention-days) RETENTION_DAYS="$2"; shift 2 ;;
    --billing-project) BILLING_PROJECT="$2"; shift 2 ;;
    --billing-dataset) BILLING_DATASET="$2"; shift 2 ;;
    --billing-account-id) BILLING_ACCOUNT_ID="$2"; shift 2 ;;
    --no-statusline-view) WITH_STATUSLINE_VIEW="false"; shift ;;
    --bq-label) BQ_LABEL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -z "${PROJECT_ID}" ]]; then
  echo "ERROR: --project-id is required." >&2
  usage
  exit 1
fi

if [[ "${REGION_SCOPE}" != "GLOBAL" && "${REGION_SCOPE}" != "US" && "${REGION_SCOPE}" != "EU" ]]; then
  echo "ERROR: --region-scope must be GLOBAL, US, or EU (got: ${REGION_SCOPE})." >&2
  exit 1
fi

BQ_LABEL_ARGS=()
if [[ -n "${BQ_LABEL}" ]]; then
  BQ_LABEL_ARGS=(--label "${BQ_LABEL}")
fi

run_bq_sql() {
  bq --project_id="${PROJECT_ID}" query --use_legacy_sql=false --location="${BQ_LOCATION}" "${BQ_LABEL_ARGS[@]}"
}

echo "=================================================================="
echo " Antigravity Per-User Cost Attribution Setup"
echo " Project:        ${PROJECT_ID}"
echo " BQ Location:    ${BQ_LOCATION} | Region Scope: ${REGION_SCOPE}"
echo " Datasets:       ${RAW_DATASET} (raw), ${FINOPS_DATASET} (curated)"
echo " Retention:      ${RETENTION_DAYS} days"
if [[ -n "${BILLING_PROJECT}" && -n "${BILLING_DATASET}" ]]; then
  echo " Pricing Source: ${BILLING_PROJECT}.${BILLING_DATASET}.cloud_pricing_export"
else
  echo " Pricing Source: Day-1 Cloud Billing API bootstrap (v1beta)"
fi
echo "=================================================================="

# ------------------------------------------------------------------------------
# Step 1: Provision APIs, Datasets, and Partitioned Cloud Logging Sink
# ------------------------------------------------------------------------------
echo ""
echo "[Step 1/6] Enabling APIs, provisioning datasets, and creating Cloud Logging sink..."
gcloud services enable \
  bigquery.googleapis.com \
  logging.googleapis.com \
  cloudbilling.googleapis.com \
  --project="${PROJECT_ID}"

if ! bq show --project_id="${PROJECT_ID}" "${PROJECT_ID}:${RAW_DATASET}" >/dev/null 2>&1; then
  bq --project_id="${PROJECT_ID}" mk --location="${BQ_LOCATION}" "${BQ_LABEL_ARGS[@]}" \
    --dataset "${PROJECT_ID}:${RAW_DATASET}"
else
  echo "  Dataset ${PROJECT_ID}:${RAW_DATASET} already exists."
fi

if ! bq show --project_id="${PROJECT_ID}" "${PROJECT_ID}:${FINOPS_DATASET}" >/dev/null 2>&1; then
  bq --project_id="${PROJECT_ID}" mk --location="${BQ_LOCATION}" "${BQ_LABEL_ARGS[@]}" \
    --dataset "${PROJECT_ID}:${FINOPS_DATASET}"
else
  echo "  Dataset ${PROJECT_ID}:${FINOPS_DATASET} already exists."
fi

SINK_FILTER="logName=\"projects/${PROJECT_ID}/logs/businessaicode.googleapis.com%2Finference_response\""
SINK_DEST="bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${RAW_DATASET}"

if gcloud logging sinks describe "${SINK_NAME}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "  Sink ${SINK_NAME} already exists."
else
  gcloud logging sinks create "${SINK_NAME}" "${SINK_DEST}" \
    --log-filter="${SINK_FILTER}" \
    --use-partitioned-tables \
    --project="${PROJECT_ID}"
fi

WRITER_SA=$(gcloud logging sinks describe "${SINK_NAME}" \
  --project="${PROJECT_ID}" \
  --format="value(writerIdentity)")
echo "  Granting roles/bigquery.dataEditor on ${RAW_DATASET} to ${WRITER_SA}..."
run_bq_sql <<SQL
GRANT \`roles/bigquery.dataEditor\`
ON SCHEMA \`${PROJECT_ID}\`.${RAW_DATASET}
TO "${WRITER_SA}";
SQL

# Auto-detect linked billing account if not supplied
if [[ -z "${BILLING_ACCOUNT_ID}" ]]; then
  TOKEN=$(gcloud auth print-access-token)
  BILLING_ACCOUNT_ID=$(curl -s -H "Authorization: Bearer ${TOKEN}" -H "X-Goog-User-Project: ${PROJECT_ID}" \
    "https://cloudbilling.googleapis.com/v1/projects/${PROJECT_ID}/billingInfo" \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('billingAccountName','').replace('billingAccounts/',''))")
fi
echo "  Linked Billing Account: ${BILLING_ACCOUNT_ID:-<none detected>}"

# ------------------------------------------------------------------------------
# Step 2: Canonical SKU Unit Price View & Caches
# ------------------------------------------------------------------------------
echo ""
echo "[Step 2/6] Deploying manual override table & SKU unit pricing caches..."
run_bq_sql <<SQL
CREATE TABLE IF NOT EXISTS \`${PROJECT_ID}.${FINOPS_DATASET}.dim_model_sku_map\` (
  log_model_id STRING NOT NULL,
  context_tier STRING NOT NULL,
  token_bucket STRING NOT NULL,
  region_scope STRING NOT NULL,
  sku_id STRING NOT NULL,
  display_model_name STRING NOT NULL,
  model_provider STRING,
  notes STRING
);
SQL

if [[ -n "${BILLING_PROJECT}" && -n "${BILLING_DATASET}" ]]; then
  echo "  Creating v_sku_unit_prices_source from ${BILLING_PROJECT}.${BILLING_DATASET}.cloud_pricing_export..."
  run_bq_sql <<SQL
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_sku_unit_prices_source\` AS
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
  FROM \`${BILLING_PROJECT}.${BILLING_DATASET}.cloud_pricing_export\`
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

CREATE OR REPLACE TABLE \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_unit_prices_cache\`
PARTITION BY effective_date
CLUSTER BY sku_id AS
SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_sku_unit_prices_source\`;
SQL
else
  if [[ -z "${BILLING_ACCOUNT_ID}" ]]; then
    echo "ERROR: Could not detect Billing Account ID. Pass --billing-account-id or --billing-project/--billing-dataset." >&2
    exit 1
  fi
  if [[ ! -f "${SCRIPT_DIR}/bootstrap_pricing_v1beta.py" ]]; then
    echo "ERROR: Missing ${SCRIPT_DIR}/bootstrap_pricing_v1beta.py for Day-1 pricing bootstrap." >&2
    exit 1
  fi
  TMP_NDJSON="$(mktemp /tmp/ag_sku_prices.XXXXXX.ndjson)"
  trap 'rm -f "${TMP_NDJSON}"' EXIT
  echo "  Bootstrapping live Gemini/Claude SKU prices via Cloud Billing API (${BILLING_ACCOUNT_ID})..."
  PROJECT_ID="${PROJECT_ID}" BILLING_ACCOUNT="${BILLING_ACCOUNT_ID}" OUTPUT_NDJSON="${TMP_NDJSON}" \
    python3 "${SCRIPT_DIR}/bootstrap_pricing_v1beta.py"

  bq --project_id="${PROJECT_ID}" load \
    --location="${BQ_LOCATION}" \
    --source_format=NEWLINE_DELIMITED_JSON \
    --replace \
    --time_partitioning_field=effective_date \
    --time_partitioning_type=DAY \
    --clustering_fields=sku_id \
    "${BQ_LABEL_ARGS[@]}" \
    "${PROJECT_ID}:${FINOPS_DATASET}.dim_sku_unit_prices_cache" \
    "${TMP_NDJSON}" \
    "effective_date:DATE,service_id:STRING,sku_id:STRING,sku_description:STRING,currency_code:STRING,account_currency_code:STRING,list_price_per_1m:NUMERIC,effective_price_per_1m:NUMERIC,effective_discount_pct:NUMERIC,price_source:STRING"
fi

run_bq_sql <<SQL
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_latest_prices_cache\`
CLUSTER BY sku_id AS
SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_unit_prices_cache\`
QUALIFY ROW_NUMBER() OVER (PARTITION BY sku_id ORDER BY effective_date DESC) = 1;

CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_sku_unit_prices\` AS
SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_unit_prices_cache\`;
SQL

# ------------------------------------------------------------------------------
# Step 3: Automatic SKU Mapper
# ------------------------------------------------------------------------------
echo ""
echo "[Step 3/6] Deploying automatic SKU mapper..."
run_bq_sql <<SQL
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_auto_model_sku_map_source\` AS
WITH latest_skus AS (
  SELECT
    effective_date,
    service_id,
    sku_id,
    TRIM(sku_description) AS sku_description,
    effective_price_per_1m
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_latest_prices_cache\`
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

CREATE OR REPLACE TABLE \`${PROJECT_ID}.${FINOPS_DATASET}.dim_auto_model_sku_map_cache\`
CLUSTER BY region_scope, canonical_model_key, token_bucket AS
SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_auto_model_sku_map_source\`;

CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_auto_model_sku_map\` AS
SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.dim_auto_model_sku_map_cache\`;
SQL

# ------------------------------------------------------------------------------
# Step 4: Materialized View, Attribution, and Reporting Views
# ------------------------------------------------------------------------------
echo ""
echo "[Step 4/6] Checking raw sink table & deploying Materialized View + reporting views..."
RAW_TABLE_FQN="${PROJECT_ID}:${RAW_DATASET}.businessaicode_googleapis_com_inference_response"

if ! bq show --project_id="${PROJECT_ID}" "${RAW_TABLE_FQN}" >/dev/null 2>&1; then
  echo ""
  echo "ACTION REQUIRED: Steps 1–3 are deployed, but ${RAW_TABLE_FQN} does not exist yet."
  echo "Send one prompt in Antigravity (routed to ${PROJECT_ID}) so the Cloud Logging sink"
  echo "auto-creates the partitioned raw table, then re-run this script to finish Steps 4–6."
  exit 0
fi

# Ensure nullable metadata fields expected by mv_user_tokens_daily exist on the struct
TMP_SCHEMA_IN="$(mktemp /tmp/ag_raw_schema_in.XXXXXX.json)"
TMP_SCHEMA_OUT="$(mktemp /tmp/ag_raw_schema_out.XXXXXX.json)"
bq show --project_id="${PROJECT_ID}" --schema --format=prettyjson "${RAW_TABLE_FQN}" > "${TMP_SCHEMA_IN}"
CHANGED=$(python3 - "${TMP_SCHEMA_IN}" "${TMP_SCHEMA_OUT}" <<'PY'
import json, sys
required = [
    "quotatype",
    "prompttokencount",
    "cachedcontenttokencount",
    "candidatestokencount",
    "thoughtstokencount",
]
with open(sys.argv[1]) as f:
    schema = json.load(f)
changed = False
for col in schema:
    if col.get("name") == "jsonpayload_v1_inferenceresponselog":
        for sub in col.get("fields", []):
            if sub.get("name") == "metadata":
                existing = {x.get("name") for x in sub.get("fields", [])}
                for field in required:
                    if field not in existing:
                        sub["fields"].append({"mode": "NULLABLE", "name": field, "type": "STRING"})
                        changed = True
with open(sys.argv[2], "w") as f:
    json.dump(schema, f, indent=2)
print("yes" if changed else "no")
PY
)
if [[ "${CHANGED}" == "yes" ]]; then
  echo "  Adding missing nullable metadata fields to raw sink table schema..."
  bq --project_id="${PROJECT_ID}" update "${RAW_TABLE_FQN}" "${TMP_SCHEMA_OUT}"
fi
rm -f "${TMP_SCHEMA_IN}" "${TMP_SCHEMA_OUT}"

run_bq_sql <<SQL
-- 1. Incremental Materialized View (5-minute refresh)
CREATE MATERIALIZED VIEW IF NOT EXISTS \`${PROJECT_ID}.${FINOPS_DATASET}.mv_user_tokens_daily\`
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
    IFNULL(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.prompttokencount AS INT64), 0) > 200000,
    'LONG_CONTEXT',
    'STANDARD'
  ) AS context_tier,
  COUNT(*) AS request_count,
  SUM(
    GREATEST(
      IFNULL(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.prompttokencount AS INT64), 0)
      - IFNULL(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.cachedcontenttokencount AS INT64), 0),
      0
    )
  ) AS uncached_input_tokens,
  SUM(
    IFNULL(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.cachedcontenttokencount AS INT64), 0)
  ) AS cached_input_tokens,
  SUM(
    IFNULL(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.candidatestokencount AS INT64), 0)
    + IFNULL(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.thoughtstokencount AS INT64), 0)
  ) AS output_tokens
FROM \`${PROJECT_ID}.${RAW_DATASET}.businessaicode_googleapis_com_inference_response\`
WHERE timestamp IS NOT NULL
  AND labels.model IS NOT NULL
GROUP BY 1, 2, 3, 4, 5, 6, 7;

-- 2. Unpivoted token view
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_tokens_daily\` AS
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
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.mv_user_tokens_daily\`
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

-- 3. Per-user daily cost attribution view
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_cost_attribution_daily\` AS
WITH manual_override AS (
  SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.dim_model_sku_map\`
  WHERE region_scope IN ('${REGION_SCOPE}', 'GLOBAL')
    AND sku_id IS NOT NULL
    AND sku_id != ''
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY log_model_id, context_tier, token_bucket
    ORDER BY IF(region_scope = '${REGION_SCOPE}', 0, 1)
  ) = 1
),
auto_map AS (
  SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.dim_auto_model_sku_map_cache\`
  WHERE region_scope IN ('${REGION_SCOPE}', 'GLOBAL')
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY canonical_model_key, context_tier, token_bucket
    ORDER BY IF(region_scope = '${REGION_SCOPE}', 0, 1)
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
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_tokens_daily\` t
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
  ROUND((r.tokens / 1e6) * COALESCE(p_day.list_price_per_1m, p_lat.list_price_per_1m), 6) AS list_cost_usd,
  ROUND((r.tokens / 1e6) * COALESCE(p_day.effective_price_per_1m, p_lat.effective_price_per_1m), 6) AS estimated_cost_usd,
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
LEFT JOIN \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_unit_prices_cache\` p_day
  ON r.resolved_sku_id = p_day.sku_id AND r.usage_date = p_day.effective_date
LEFT JOIN \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_latest_prices_cache\` p_lat
  ON r.resolved_sku_id = p_lat.sku_id
LEFT JOIN \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_unit_prices_cache\` pu_day
  ON r.uncached_ref_sku_id = pu_day.sku_id AND r.usage_date = pu_day.effective_date
LEFT JOIN \`${PROJECT_ID}.${FINOPS_DATASET}.dim_sku_latest_prices_cache\` pu_lat
  ON r.uncached_ref_sku_id = pu_lat.sku_id;

-- 4. Primary BI reporting view
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_report_user_model_daily\` AS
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
      NULLIF(SUM(IF(token_bucket IN ('INPUT_UNCACHED', 'INPUT_CACHED_READ'), tokens, 0)), 0)
    ) * 100,
    2
  ) AS cache_hit_rate_pct,
  ROUND(SUM(IF(token_bucket = 'INPUT_UNCACHED', IFNULL(estimated_cost_usd, 0), 0)), 4) AS uncached_input_cost_usd,
  ROUND(SUM(IF(token_bucket = 'INPUT_CACHED_READ', IFNULL(estimated_cost_usd, 0), 0)), 4) AS cached_read_cost_usd,
  ROUND(SUM(IF(token_bucket = 'OUTPUT', IFNULL(estimated_cost_usd, 0), 0)), 4) AS output_cost_usd,
  ROUND(SUM(IFNULL(estimated_cache_savings_usd, 0)), 4) AS estimated_cache_savings_usd,
  ROUND(SUM(IF(quota_type = 'REGULAR_QUOTA', IFNULL(estimated_cost_usd, 0), 0)), 4) AS in_pool_cost_usd,
  ROUND(SUM(IF(quota_type = 'OVERAGE_QUOTA', IFNULL(estimated_cost_usd, 0), 0)), 4) AS overage_cost_usd,
  ROUND(SUM(IFNULL(list_cost_usd, 0)), 4) AS total_list_cost_usd,
  ROUND(SUM(IFNULL(estimated_cost_usd, 0)), 4) AS total_estimated_cost_usd,
  COUNTIF(is_unmapped_or_unpriced) AS unmapped_rows
FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_cost_attribution_daily\`
GROUP BY 1, 2, 3, 4, 5, 6;

-- 5. Unmapped-model guardrail view
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_unmapped_model_tokens\` AS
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
FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_cost_attribution_daily\`
WHERE is_unmapped_or_unpriced
GROUP BY 1, 2, 3, 4, 5, 6, 7
ORDER BY unpriced_tokens DESC;
SQL

if [[ "${WITH_STATUSLINE_VIEW}" == "true" ]]; then
  echo "  Deploying self-service /statusline view (${FINOPS_DATASET}.v_my_usage_summary)..."
  run_bq_sql <<SQL
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_my_usage_summary\` AS
WITH scoped AS (
  SELECT *
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_report_user_model_daily\`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 6 DAY)
    AND LOWER(user_email) = LOWER(SESSION_USER())
)
SELECT
  SESSION_USER() AS viewer_email,
  CURRENT_DATE() AS as_of_utc_date,
  IFNULL(SUM(IF(usage_date = CURRENT_DATE(), request_count, 0)), 0) AS today_requests,
  IFNULL(SUM(IF(usage_date = CURRENT_DATE(), total_tokens, 0)), 0) AS today_tokens,
  ROUND(IFNULL(SUM(IF(usage_date = CURRENT_DATE(), in_pool_cost_usd, 0)), 0), 2) AS today_in_pool_usd,
  ROUND(IFNULL(SUM(IF(usage_date = CURRENT_DATE(), overage_cost_usd, 0)), 0), 2) AS today_overage_usd,
  ROUND(IFNULL(SUM(IF(usage_date = CURRENT_DATE(), total_estimated_cost_usd, 0)), 0), 2) AS today_total_usd,
  ROUND(IFNULL(SUM(IF(usage_date = CURRENT_DATE(), estimated_cache_savings_usd, 0)), 0), 2) AS today_cache_savings_usd,
  ROUND(
    IFNULL(
      SAFE_DIVIDE(
        SUM(IF(usage_date = CURRENT_DATE(), input_cached_tokens, 0)),
        NULLIF(SUM(IF(usage_date = CURRENT_DATE(), input_uncached_tokens + input_cached_tokens, 0)), 0)
      ) * 100,
      0
    ),
    1
  ) AS today_cache_hit_pct,
  IFNULL(SUM(request_count), 0) AS d7_requests,
  IFNULL(SUM(total_tokens), 0) AS d7_tokens,
  ROUND(IFNULL(SUM(in_pool_cost_usd), 0), 2) AS d7_in_pool_usd,
  ROUND(IFNULL(SUM(overage_cost_usd), 0), 2) AS d7_overage_usd,
  ROUND(IFNULL(SUM(total_estimated_cost_usd), 0), 2) AS d7_total_usd,
  ROUND(IFNULL(SUM(estimated_cache_savings_usd), 0), 2) AS d7_cache_savings_usd,
  ROUND(
    IFNULL(
      SAFE_DIVIDE(
        SUM(input_cached_tokens),
        NULLIF(SUM(input_uncached_tokens + input_cached_tokens), 0)
      ) * 100,
      0
    ),
    1
  ) AS d7_cache_hit_pct
FROM scoped;
SQL
fi

# ------------------------------------------------------------------------------
# Step 5 (Bonus): Billing Usage Export Reconciliation Views (if export present)
# ------------------------------------------------------------------------------
echo ""
echo "[Step 5/6] Checking optional Cloud Billing usage export reconciliation..."
if [[ -n "${BILLING_PROJECT}" && -n "${BILLING_DATASET}" && -n "${BILLING_ACCOUNT_ID}" ]]; then
  BILLING_ACCT_UNDERSCORE="${BILLING_ACCOUNT_ID//-/_}"
  USAGE_EXPORT_TABLE="${BILLING_PROJECT}:${BILLING_DATASET}.gcp_billing_export_v1_${BILLING_ACCT_UNDERSCORE}"
  if bq show --project_id="${PROJECT_ID}" "${USAGE_EXPORT_TABLE}" >/dev/null 2>&1; then
    echo "  Found ${USAGE_EXPORT_TABLE}; deploying reconciliation views..."
    run_bq_sql <<SQL
CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_reconciliation_sku_daily\` AS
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
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_cost_attribution_daily\`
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
          REGEXP_EXTRACT(LOWER(TRIM(sku.description)), r'^(gemini\s+\d+(?:[.\s]\d+)?\s+(?:flash\s+lite|pro|flash|\w+))'),
          REGEXP_EXTRACT(LOWER(TRIM(sku.description)), r'^(claude\s+(?:opus|sonnet|haiku)\s+\d+(?:[.\s]\d+)?)'),
          REGEXP_REPLACE(
            REGEXP_EXTRACT(LOWER(TRIM(sku.description)), r'^(claude\s+\d+(?:[.\s]\d+)?\s+(?:opus|sonnet|haiku))'),
            r'^claude\s+(\d+(?:[.\s]\d+)?)\s+(opus|sonnet|haiku)$',
            r'claude \2 \1'
          )
        )
      ),
      r'[.\s]+',
      ' '
    ) AS canonical_model_key,
    CASE
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)Input Cache Write') THEN 'INPUT_CACHE_WRITE'
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)(Input Text Caching|Text Input Caching|Input Cache Read)') THEN 'INPUT_CACHED_READ'
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)(Text Output|Output Tokens)') THEN 'OUTPUT'
      WHEN REGEXP_CONTAINS(sku.description, r'(?i)(Text Input|Input Tokens)') THEN 'INPUT_UNCACHED'
      ELSE NULL
    END AS billing_bucket,
    CAST(
      ROUND(
        SUM(
          CASE
            WHEN LOWER(IFNULL(usage.unit, '')) IN ('count', 'tokens') THEN usage.amount
            WHEN LOWER(IFNULL(usage.pricing_unit, '')) LIKE '%10^6%' OR LOWER(IFNULL(usage.pricing_unit, '')) LIKE '%million%' THEN usage.amount_in_pricing_units * 1e6
            WHEN LOWER(IFNULL(usage.pricing_unit, '')) LIKE '%1000%' THEN usage.amount_in_pricing_units * 1000
            ELSE usage.amount_in_pricing_units
          END
        )
      ) AS INT64
    ) AS billing_tokens,
    ROUND(SUM(cost / COALESCE(NULLIF(currency_conversion_rate, 0), 1.0)), 6) AS billing_gross_usd,
    ROUND(
      SUM((cost + IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) AS c), 0)) / COALESCE(NULLIF(currency_conversion_rate, 0), 1.0)),
      6
    ) AS billing_net_usd
  FROM \`${BILLING_PROJECT}.${BILLING_DATASET}.gcp_billing_export_v1_${BILLING_ACCT_UNDERSCORE}\`
  WHERE project.id = '${PROJECT_ID}'
    AND DATE(_PARTITIONTIME) >= DATE_SUB(CURRENT_DATE(), INTERVAL 92 DAY)
    AND DATE(usage_start_time) >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
    AND REGEXP_CONTAINS(TRIM(sku.description), r'(?i)^(Gemini\s+\d|Claude\s+(?:Opus|Sonnet|Haiku|\d)).*(Input|Caching|Cache Read|Cache Write|Output)')
    AND NOT REGEXP_CONTAINS(TRIM(sku.description), r'(?i)(Batch|Flex|Priority|Deferred|Off-?Peak|Audio|Video|Image|Live|Tuned|Tuning|Embed|Ground|Storage)')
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
    ROUND(SUM(IF(billing_bucket = 'INPUT_CACHE_WRITE', billing_gross_usd, 0)), 6) AS claude_cache_write_gross_usd
  FROM billing_raw
  WHERE canonical_model_key IS NOT NULL AND billing_bucket IS NOT NULL
  GROUP BY 1, 2, 3
)
SELECT
  COALESCE(l.usage_date, b.usage_date) AS usage_date,
  COALESCE(l.canonical_model_key, b.canonical_model_key) AS canonical_model_key,
  COALESCE(l.model_name, INITCAP(REGEXP_REPLACE(b.canonical_model_key, r'(\d)\s+(\d)', r'\1.\2'))) AS model_name,
  COALESCE(l.model_provider, IF(STARTS_WITH(b.canonical_model_key, 'claude'), 'Anthropic', 'Google')) AS model_provider,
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
      IFNULL(b.claude_cache_write_tokens, 0) > 0 AND l.unit_price_per_1m IS NOT NULL,
      b.claude_cache_write_gross_usd - (b.claude_cache_write_tokens / 1e6 * l.unit_price_per_1m),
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

CREATE OR REPLACE VIEW \`${PROJECT_ID}.${FINOPS_DATASET}.v_reconciliation_model_daily\` AS
WITH in_pool AS (
  SELECT
    usage_date,
    canonical_model_key,
    ROUND(SUM(IFNULL(estimated_cost_usd, 0)), 4) AS log_in_pool_cost_usd
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_user_cost_attribution_daily\`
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
  FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_reconciliation_sku_daily\`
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
  ROUND(SAFE_DIVIDE(a.gross_variance_usd - a.claude_cache_write_uplift_usd, NULLIF(a.billing_export_gross_usd, 0)) * 100, 4) AS unexplained_variance_pct,
  CASE
    WHEN ABS(a.gross_variance_usd) <= 0.01 AND a.token_delta = 0 THEN 'EXACT_MATCH'
    WHEN ABS(a.gross_variance_usd - a.claude_cache_write_uplift_usd) <= 0.01 AND a.token_delta = 0 THEN 'EXACT_MATCH_AFTER_CLAUDE_CACHE_WRITE'
    WHEN a.usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AND a.billing_export_tokens < a.log_overage_tokens THEN 'PENDING_BILLING_EXPORT'
    ELSE 'INVESTIGATE_VARIANCE'
  END AS reconciliation_status
FROM agg AS a
LEFT JOIN in_pool AS p
  ON a.usage_date = p.usage_date
  AND a.canonical_model_key = p.canonical_model_key;
SQL
  else
    echo "  Skipping Step 5 (${USAGE_EXPORT_TABLE} not found)."
  fi
else
  echo "  Skipping Step 5 (pass --billing-project and --billing-dataset once Billing Export is enabled)."
fi

# ------------------------------------------------------------------------------
# Step 6: Retention & Health Checks
# ------------------------------------------------------------------------------
echo ""
echo "[Step 6/6] Applying retention policy and running verification checks..."
if [[ "${RETENTION_DAYS}" -gt 0 ]]; then
  run_bq_sql <<SQL
ALTER TABLE \`${PROJECT_ID}.${RAW_DATASET}.businessaicode_googleapis_com_inference_response\`
SET OPTIONS (partition_expiration_days = ${RETENTION_DAYS});
SQL
fi

echo "--- Unmapped models / missing SKU prices (expect 0 rows) ---"
run_bq_sql <<SQL
SELECT * FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_unmapped_model_tokens\`;
SQL

echo "--- Daily per-user attribution preview ---"
run_bq_sql <<SQL
SELECT
  usage_date, user_email, model_name, request_count,
  total_tokens, cache_hit_rate_pct,
  in_pool_cost_usd, overage_cost_usd,
  estimated_cache_savings_usd, total_estimated_cost_usd,
  unmapped_rows
FROM \`${PROJECT_ID}.${FINOPS_DATASET}.v_report_user_model_daily\`
ORDER BY usage_date DESC, total_estimated_cost_usd DESC
LIMIT 20;
SQL

echo ""
echo "Setup complete for project ${PROJECT_ID}."
echo "Primary BI view: ${PROJECT_ID}.${FINOPS_DATASET}.v_report_user_model_daily"
