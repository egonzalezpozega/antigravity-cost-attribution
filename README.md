# Antigravity Per-User Cost Attribution & `/statusline` FinOps Toolkit

A serverless, near-real-time BigQuery FinOps pipeline and Antigravity CLI (`/statusline`) integration that attributes **Google Antigravity** token consumption, included seat-pool usage vs. pay-as-you-go overage spend, and prompt-caching savings down to each individual developer, model, and client surface.

> **Scope Boundary:** This pipeline tracks Google Antigravity usage logged through `businessaicode.googleapis.com/inference_response`. It does not track or attribute usage from other Gemini Enterprise workloads (such as the Gemini Enterprise web app or non-Antigravity agents) that do not emit this inference log.

---

## Architecture & Data Flow

```mermaid
flowchart LR
  AG["Google Antigravity<br/>(App / IDE / CLI)"] -->|"inference_response logs"| Sink["Cloud Logging Sink<br/>(Partitioned)"]
  Sink -->|"Streaming (~3s)"| Raw["ag_finops_raw.<br/>businessaicode_googleapis_com_<br/>inference_response"]
  Raw -->|"5-min Incremental MV"| MV["ag_finops.<br/>mv_user_tokens_daily"]

  PriceSrc["Cloud Billing Pricing Export<br/>(or Day-1 v1beta API Bootstrap)"] -->|"Daily / Bootstrap"| PriceCache["ag_finops.<br/>dim_sku_unit_prices_cache<br/>+ dim_auto_model_sku_map_cache"]

  MV --> Attr["ag_finops.<br/>v_user_cost_attribution_daily"]
  PriceCache --> Attr

  Attr --> BIView["ag_finops.<br/>v_report_user_model_daily"]
  Attr --> Guard["ag_finops.<br/>v_unmapped_model_tokens"]
  Attr -->|"Optional Step 5"| Recon["ag_finops.<br/>v_reconciliation_model_daily"]

  BIView --> Looker["Looker Studio / Looker<br/>(3-Page FinOps Dashboard)"]
  BIView -->|"SESSION_USER() Filter"| MyView["ag_finops.<br/>v_my_usage_summary"]
  MyView -->|"5-min Cached Async Refresh"| Statusline["Antigravity CLI<br/>/statusline (statusline.sh)"]
```

### What This Toolkit Accomplishes
- **Near-real-time attribution:** Streams `inference_response` logs straight into a partitioned BigQuery table and aggregates them every 5 minutes in an incremental Materialized View (`mv_user_tokens_daily`).
- **Accurate token & cache accounting:** Subtracts `cachedContentTokenCount` from `promptTokenCount` (preventing double-billing cached reads at uncached rates), adds `thoughtsTokenCount` to `candidatesTokenCount` (reasoning tokens bill at output rates), and computes estimated prompt-cache dollar savings.
- **Included pool vs. PayGo split:** Separates `REGULAR_QUOTA` (included seat pool) from `OVERAGE_QUOTA` (billed pay-as-you-go) so seat license fees are never double-counted.
- **Automated live pricing & SKU mapping:** Normalizes list and negotiated contract prices per 1M tokens in USD and auto-maps Gemini and Claude models (including `STANDARD` vs. `LONG_CONTEXT` >200K tiers and `GLOBAL`/`US`/`EU` endpoints) with zero manual CSV upkeep—while supporting Day-1 API bootstrapping before BigQuery Billing Export populates.
- **Self-service developer visibility (`/statusline`):** Exposes a row-level-filtered `v_my_usage_summary` view (`SESSION_USER()`) paired with a fast, cached Antigravity CLI status bar (`statusline.sh`) so developers see their own live session context, daily/7-day tokens, in-pool vs. overage spend, and cache hit rate directly in the terminal.

---

## Prerequisites & IAM Roles

### 1. Required Settings & APIs
- **Metadata logging enabled** in **Gemini Enterprise → Settings → AI developer tools** (`devToolsConfig.loggingConfig.metadataLoggingEnabled = true`).
  - *Privacy note:* Prompts and responses logging (`promptAndResponseLoggingEnabled`) is **not** required by any view in this pipeline. If it is enabled for other compliance reasons, keep `ag_finops_raw` restricted to pipeline admins (see dataset isolation below).
- **APIs enabled on `<PROJECT_ID>`:** `bigquery.googleapis.com`, `logging.googleapis.com`, `cloudbilling.googleapis.com` (enabled automatically by `setup_bq_finops.sh`), plus `bigquerydatatransfer.googleapis.com` if scheduling daily cache refreshes from `cloud_pricing_export`.
- **Keep `_Default` intact for native Gemini Enterprise dashboards:** Do **not** add an exclusion filter for `inference_response` on the `_Default` Cloud Logging bucket if you use the native **Gemini Enterprise → Developer tools metrics → User details (Preview)** tab, which reads those logs from `_Default` via Log Analytics.

### 2. IAM Roles (Least Privilege)

| Persona | Required Roles | Scope |
|---|---|---|
| **Pipeline Admin** (runs `setup_bq_finops.sh`) | `roles/logging.configWriter`, `roles/bigquery.admin`, `roles/serviceusage.serviceUsageAdmin`, `roles/billing.viewer` (or `roles/bigquery.dataViewer` on billing export dataset) | Host `<PROJECT_ID>` (+ billing export dataset if used) |
| **BI / FinOps Viewer** (Looker Studio / Looker) | `roles/bigquery.jobUser` on `<PROJECT_ID>` + `roles/bigquery.dataViewer` on **`ag_finops` only** | Never grant access to `ag_finops_raw` |
| **Developer** (`/statusline` self-service) | `roles/bigquery.jobUser` on `<PROJECT_ID>` + `roles/bigquery.dataViewer` on **`ag_finops.v_my_usage_summary`** (or `ag_finops`) | Sees only their own rows via `SESSION_USER()` |

---

## Core Scripts

### 1. `setup_bq_finops.sh` — End-to-End BigQuery Deployment
An idempotent Bash deployment script that provisions the complete pipeline (Steps 1–6 from the guide + the optional `/statusline` self-service view) in a single command.

**What it deploys:**
1. **Step 1 — Infrastructure:** Enables required APIs, creates `ag_finops_raw` and `ag_finops`, creates the partitioned Cloud Logging sink `ag-inference-response-to-bq`, grants `roles/bigquery.dataEditor` on `ag_finops_raw` to the sink's writer service account, and auto-detects the linked Cloud Billing Account ID.
2. **Step 2 — Pricing Caches:** Creates `dim_model_sku_map` (override table), populates `dim_sku_unit_prices_cache`, `dim_sku_latest_prices_cache`, and `v_sku_unit_prices` via either:
   - **Billing Export mode** (when `--billing-project` and `--billing-dataset` are passed): reads `<BILLING_PROJECT>.<BILLING_DATASET>.cloud_pricing_export` directly.
   - **Day-1 Bootstrap mode** (default when no billing export is provided): invokes `bootstrap_pricing_v1beta.py` to seed live list and contract prices from the Cloud Billing API.
3. **Step 3 — Automatic SKU Mapper:** Deploys `v_auto_model_sku_map_source`, `dim_auto_model_sku_map_cache`, and `v_auto_model_sku_map` (preferring `GA` and `Online` SKUs for Gemini and Claude).
4. **Step 4 — Materialized View & Reporting Views:** Verifies `ag_finops_raw.businessaicode_googleapis_com_inference_response` exists, ensures all required nullable `metadata` fields (`quotatype`, `prompttokencount`, `cachedcontenttokencount`, `candidatestokencount`, `thoughtstokencount`) exist on the struct, and deploys `mv_user_tokens_daily`, `v_user_tokens_daily`, `v_user_cost_attribution_daily`, `v_report_user_model_daily`, `v_unmapped_model_tokens`, and (unless `--no-statusline-view` is set) `v_my_usage_summary`.
5. **Step 5 (Bonus) — Billing Reconciliation:** Automatically deploys `v_reconciliation_sku_daily` and `v_reconciliation_model_daily` if `gcp_billing_export_v1_<ACCOUNT_ID>` exists in the supplied billing export dataset.
6. **Step 6 — Retention & Verification:** Applies `partition_expiration_days` (default `180`) on the raw sink table and runs the health checks (`v_unmapped_model_tokens` and `v_report_user_model_daily`).

> **First-Run Note (Two-Pass Behavior):** Cloud Logging only auto-creates `ag_finops_raw.businessaicode_googleapis_com_inference_response` when the first post-sink Antigravity inference call arrives. If that table does not exist yet on your first run, `setup_bq_finops.sh` completes Steps 1–3 and exits cleanly with instructions—send one prompt in Antigravity, then re-run the exact same command to finish Steps 4–6.

#### CLI Flags

| Flag | Default | Description |
|---|---|---|
| `--project-id <ID>` | *(required)* | Host GCP project running Antigravity / Gemini Enterprise |
| `--bq-location <LOC>` | `US` | BigQuery dataset location (`US`, `EU`, etc.) |
| `--region-scope <SCOPE>` | `GLOBAL` | SKU region scope matching your endpoint (`GLOBAL`, `US`, or `EU`) |
| `--raw-dataset <NAME>` | `ag_finops_raw` | Raw Cloud Logging sink dataset |
| `--finops-dataset <NAME>` | `ag_finops` | Curated FinOps tables, Materialized View, and views dataset |
| `--sink-name <NAME>` | `ag-inference-response-to-bq` | Cloud Logging sink name |
| `--retention-days <N>` | `180` | Raw table `partition_expiration_days` (`0` = unlimited) |
| `--billing-project <ID>` | *(none)* | Project containing BigQuery Cloud Billing export |
| `--billing-dataset <NAME>` | *(none)* | Dataset containing `cloud_pricing_export` / `gcp_billing_export_v1_*` |
| `--billing-account-id <ID>` | *(auto-detected)* | Cloud Billing Account ID (`XXXXXX-XXXXXX-XXXXXX`) |
| `--no-statusline-view` | *(off)* | Skip deploying `ag_finops.v_my_usage_summary` |
| `--bq-label <K:V>` | *(none)* | Optional BigQuery job/dataset label |

#### Usage Examples

```bash
# Option A: Day-1 Bootstrap (no BigQuery Billing Export enabled yet)
./setup_bq_finops.sh --project-id <PROJECT_ID>

# Option B: With existing BigQuery Billing Pricing & Usage Export
./setup_bq_finops.sh \
  --project-id <PROJECT_ID> \
  --billing-project <BILLING_PROJECT> \
  --billing-dataset <BILLING_DATASET> \
  --bq-location US \
  --region-scope GLOBAL \
  --retention-days 180
```

---

### 2. `bootstrap_pricing_v1beta.py` — Day-1 Cloud Billing API Pricing Bootstrap
BigQuery Pricing Data Export takes 24–48 hours after activation to publish its first partition. `bootstrap_pricing_v1beta.py` eliminates that wait by seeding `dim_sku_unit_prices_cache` with live Google Cloud SKU prices using the exact same schema as `cloud_pricing_export`.

**How it works:**
- Discovers AI services (`Vertex AI`, `Gemini API`, `Claude*`, etc.) on the linked Cloud Billing account via `cloudbilling.googleapis.com/v1beta/billingAccounts/<BILLING_ACCOUNT>/services`.
- Enumerates matching Gemini and Claude token SKUs and fetches account-specific `listPrice` and `contractPrice` via `v1beta/billingAccounts/<BILLING_ACCOUNT>/skus/<SKU_ID>/price` (with an automatic fallback to public `v1` catalog `pricingInfo` if a SKU lacks a `v1beta` override or hits rate limits).
- Normalizes all prices to **USD per 1M tokens** and writes newline-delimited JSON ready for `bq load`.

#### Standalone Usage & Environment Variables

```bash
PROJECT_ID="<PROJECT_ID>" \
BILLING_ACCOUNT="<BILLING_ACCOUNT_ID>" \
OUTPUT_NDJSON="/tmp/sku_unit_prices.ndjson" \
python3 ./bootstrap_pricing_v1beta.py
```

#### Switching to `cloud_pricing_export` Later (Zero Downtime)
Once you enable **Billing → Billing export → Pricing** in the Google Cloud Console and its first daily partition appears, simply re-run `setup_bq_finops.sh` with `--billing-project` and `--billing-dataset` (or use `step2_pricing_export_swapin.sql`) and schedule the daily cache refresh query (`06:00 UTC`) in BigQuery Scheduled Queries. No downstream views need to change.

---

### 3. `statusline.sh` — Antigravity CLI (`/statusline`) FinOps Bar
A lightweight Python script designed for the Antigravity CLI (`agy`) custom `/statusline` hook. It combines live per-session telemetry piped on `stdin` with each developer's own daily and rolling 7-day FinOps metrics from `ag_finops.v_my_usage_summary`.

**Example rendered output:**
```text
Gemini 4 Neon | Ctx 42% | Today: 256.4k ($0.78 pool / $0.00 paygo) | 7d: 1.42M ($4.12) | Cache: 64% (saved $2.85)
```

**Design & Performance Guardrails:**
- **Sub-100ms non-blocking reads:** `agy` invokes `/statusline` up to every 300 ms and kills scripts exceeding 5 seconds (disabling the bar after 30 consecutive failures). `statusline.sh` reads `~/.cache/ag-finops-status.json` immediately and only spawns a detached `--refresh` background worker (guarded by a 60s lockfile) when the cache exceeds the 5-minute TTL—matching `mv_user_tokens_daily`'s 5-minute refresh interval.
- **Row-level privacy:** Queries `ag_finops.v_my_usage_summary`, which enforces `WHERE LOWER(user_email) = LOWER(SESSION_USER())`.
- **Resilient error handling & backoff:** Always exits `0`, captures both `stderr` and `stdout` from `bq`, and classifies failures cleanly:

| Failure Condition | Displayed Status | Retry Backoff |
|---|---|---|
| Missing BigQuery IAM (`403` / `Access Denied` / `bigquery.jobs.create` / `bigquery.tables.getData`) | `FinOps: no BQ access` | 30 min (`1800s`) |
| Expired / missing gcloud auth (`401` / `reauthentication` / `invalid_grant`) | `FinOps: run gcloud auth login` | 10 min (`600s`) |
| `bq` CLI not found on `PATH` | `FinOps: bq not installed` | 30 min (`1800s`) |
| Query timeout (`>30s`) / transient error | `FinOps: BQ timeout` / `FinOps: unavailable` | 5 min (`300s`) |

#### Developer Setup
1. Copy `statusline.sh` into the Antigravity CLI config directory and make it executable:
   ```bash
   cp ./statusline.sh ~/.gemini/antigravity-cli/statusline.sh
   chmod +x ~/.gemini/antigravity-cli/statusline.sh
   ```
2. Set `AG_FINOPS_PROJECT` in your shell profile (e.g., `~/.zshrc`) if deploying to a project other than the script's default:
   ```bash
   export AG_FINOPS_PROJECT="<PROJECT_ID>"
   ```
3. Enable it inside `agy`:
   ```text
   /statusline ~/.gemini/antigravity-cli/statusline.sh
   ```
   Or configure `~/.gemini/antigravity-cli/settings.json` directly:
   ```json
   {
     "statusLine": {
       "type": "command",
       "command": "~/.gemini/antigravity-cli/statusline.sh",
       "enabled": true,
       "stack_with_default": true
     }
   }
   ```
4. *(Optional)* Test manually from any terminal:
   ```bash
   ~/.gemini/antigravity-cli/statusline.sh --refresh
   echo '{"model":{"display_name":"Gemini 4 Neon"},"context_window":{"used_percentage":42}}' \
     | ~/.gemini/antigravity-cli/statusline.sh
   ```

#### Environment Overrides
- `AG_FINOPS_PROJECT` — Target BigQuery project ID
- `AG_FINOPS_CACHE_TTL` — Normal refresh TTL in seconds (default: `300`)
- `AG_FINOPS_PERM_BACKOFF` — Backoff on `403` / missing `bq` in seconds (default: `1800`)
- `AG_FINOPS_AUTH_BACKOFF` — Backoff on `401` / auth errors in seconds (default: `600`)
- `AG_FINOPS_NO_COLOR=1` (or `NO_COLOR=1`) — Disable ANSI color codes

---

## Deployed BigQuery Objects Reference

| Layer | Object | Type | Purpose |
|---|---|---|---|
| Raw ingestion | `ag_finops_raw.businessaicode_googleapis_com_inference_response` | Partitioned Table | Auto-created by Cloud Logging sink; `DATE(timestamp)` partitioned (`180`-day expiration) |
| Aggregation | `ag_finops.mv_user_tokens_daily` | Materialized View | Incremental 5-min refresh aggregating uncached input, cached read, and output+reasoning tokens |
| Live pricing | `ag_finops.dim_sku_unit_prices_cache`, `dim_sku_latest_prices_cache`, `v_sku_unit_prices` | Tables + View | USD-normalized list and contract prices per 1M tokens |
| SKU mapping | `ag_finops.dim_model_sku_map`, `v_auto_model_sku_map_source`, `dim_auto_model_sku_map_cache`, `v_auto_model_sku_map` | Tables + Views | Automatic Gemini/Claude regex SKU matcher + manual override table |
| Attribution | `ag_finops.v_user_tokens_daily`, `v_user_cost_attribution_daily` | Views | Unpivoted token buckets joined to SKU pricing and cache-savings calculations |
| BI reporting | `ag_finops.v_report_user_model_daily` | View | Primary BI view (1 row per `usage_date`, `user_email`, `model_name`, `client_name`) |
| Guardrail | `ag_finops.v_unmapped_model_tokens` | View | Surfaces any model ID missing a SKU or unit price |
| Self-service | `ag_finops.v_my_usage_summary` | View | `SESSION_USER()`-scoped Today & 7-day summary for `/statusline` |
| Reconciliation *(optional)* | `ag_finops.v_reconciliation_sku_daily`, `v_reconciliation_model_daily` | Views | Compares `OVERAGE_QUOTA` logs against `gcp_billing_export_v1_*` (isolating Claude cache-write uplift) |

---

## BI Reporting (Looker Studio & Managed Looker)

Connect Looker Studio (or Looker) to **`<PROJECT_ID>.ag_finops.v_report_user_model_daily`** and add a report-level date filter bound to **`usage_date`** for automatic BigQuery partition pruning.

### Recommended Calculated Fields
- **`Active Users`** (Number): `COUNT_DISTINCT(user_email)`
- **`Weighted Cache Hit %`** (Percent):
  ```sql
  CASE WHEN SUM(input_uncached_tokens) + SUM(input_cached_tokens) > 0
    THEN SUM(input_cached_tokens) / (SUM(input_uncached_tokens) + SUM(input_cached_tokens))
    ELSE 0 END
  ```
- **`Overage Share %`** (Percent):
  ```sql
  CASE WHEN SUM(total_estimated_cost_usd) > 0
    THEN SUM(overage_cost_usd) / SUM(total_estimated_cost_usd)
    ELSE 0 END
  ```
- **`Cost / 1M Tokens`** (Currency USD):
  ```sql
  CASE WHEN SUM(total_tokens) > 0
    THEN (SUM(total_estimated_cost_usd) / SUM(total_tokens)) * 1000000
    ELSE 0 END
  ```

### Recommended 3-Page Layout
1. **Executive Overview:** 6 KPI scorecards (`total_estimated_cost_usd`, `in_pool_cost_usd`, `overage_cost_usd`, `estimated_cache_savings_usd`, `Weighted Cache Hit %`, `Active Users`), Daily Spend Trend (`Stacked column chart`), Cost Mix by Model (`Stacked bar chart`), Spend Share by Model (`Donut chart`), and Top Developers by Spend (`Stacked bar chart`).
2. **Per-User Drilldown & Matrix:** Developer FinOps Chargeback Leaderboard (`Table` with summary row), Developer × Model Spend Matrix (`Pivot table with heatmap`), and Developer Efficiency (`Bubble chart`: `total_tokens` vs. `total_estimated_cost_usd`, sized by `overage_cost_usd`).
3. **Caching Economics & Health:** Prompt Caching Trend (`Combo chart`), Prompt Caching ROI by Model (`Table with bars`), Daily Spend Trend by Model (`Time series`), and Daily Token Volume by Type (`Stacked column chart`).

---

## Operations & Maintenance

- **Monthly unmapped-model check:** Query `SELECT * FROM <PROJECT_ID>.ag_finops.v_unmapped_model_tokens`. If a newly introduced third-party model appears, insert override rows into `ag_finops.dim_model_sku_map`.
- **Retention note:** Expiring partitions on `ag_finops_raw.businessaicode_googleapis_com_inference_response` also removes those dates from `mv_user_tokens_daily`. For multi-year trend reporting alongside short raw retention, schedule a monthly query appending closed-month rows from `v_report_user_model_daily` into a summary archive table.
- **Standalone reference SQL:** Individual per-step files (`step1_provision.sh`, `step2_pricing_export_swapin.sql`, `step3_auto_sku_mapper.sql`, `step4_attribution_and_reporting.sql`, `step5_reconciliation_template.sql`, `step6_verification_and_retention.sql`, `step7_self_service_statusline_view.sql`) are also included in this directory for auditing or modular deployment.
