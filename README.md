# Antigravity Per-User Cost Attribution

Cloud Billing reports Google Antigravity pay-as-you-go overages only by project and SKU, not by developer. This toolkit routes Antigravity usage logs into BigQuery to estimate token volume, included seat-pool usage, pay-as-you-go overage spend, and prompt-cache savings for each developer. It also includes an optional terminal status bar (`/statusline`) for the Antigravity CLI.

Jump to your task: [Deploy the pipeline](#quick-start-deploy-the-pipeline) (admins) | [Add the terminal status bar](#terminal-status-bar) (developers) | [Build dashboards](#dashboards-in-looker-and-data-studio) (analysts)

> **Scope and estimates:** This pipeline tracks only Google Antigravity calls logged to `businessaicode.googleapis.com/inference_response`. It does not track the Gemini Enterprise web app or non-Antigravity agents. Cost numbers are internal estimates. Your Google Cloud invoice remains authoritative, and standard Cloud Logging and BigQuery charges apply.

---

## How It Works

![Antigravity Per-User Cost Attribution Architecture](docs/architecture.svg)

This toolkit provides four main capabilities:

- **Near-real-time tracking:** A partitioned Cloud Logging sink streams usage logs into BigQuery within seconds. A Materialized View aggregates daily token counts every 5 minutes.
- **Accurate token and cache math:** Cached prompt reads are subtracted from total input tokens to avoid double-billing. Reasoning tokens are added to output tokens because both bill at the output rate.
- **Seat-pool versus overage split:** Usage inside included seat quota (`REGULAR_QUOTA`) stays separate from billed pay-as-you-go overage (`OVERAGE_QUOTA`).
- **Live USD pricing with zero manual CSV upkeep:** Daily pricing caches normalize list and negotiated contract rates per 1M tokens in USD. Regex rules automatically map Gemini and Claude models across standard (`STANDARD`) and long-context (`LONG_CONTEXT`, over 200K tokens) tiers for `GLOBAL`, `US`, and `EU` endpoints.

---

## Quick Start: Deploy the Pipeline

Run the setup script once to provision the logging sink, BigQuery datasets, pricing caches, and reporting views. The script is safe to re-run.

### Prerequisites

Confirm these settings and local tools before you deploy:

- **Metadata logging enabled:** Turn on **Metadata logging** in **Gemini Enterprise → Settings → AI developer tools** (`devToolsConfig.loggingConfig.metadataLoggingEnabled = true`).
  - Prompts and responses logging (`promptAndResponseLoggingEnabled`) is not required. If your security policy enables it, restrict the raw dataset (`ag_finops_raw`) to pipeline admins.
- **Local CLI tools installed:** Install and authenticate `gcloud`, `bq`, `python3`, and `curl`.
- **Google Cloud APIs:** The setup script enables BigQuery (`bigquery.googleapis.com`), Cloud Logging (`logging.googleapis.com`), and Cloud Billing (`cloudbilling.googleapis.com`) automatically. Enable BigQuery Data Transfer (`bigquerydatatransfer.googleapis.com`) if you schedule daily pricing refreshes.

> **IMPORTANT:** If you use the native **Gemini Enterprise → Developer tools metrics → User details (Preview)** tab, keep `inference_response` logs in the `_Default` Cloud Logging bucket. Do not exclude them from `_Default`.

Grant least-privilege IAM roles by persona as listed in the table below:

| Persona | Required Roles | Scope |
| :--- | :--- | :--- |
| **Pipeline Admin** | `roles/logging.configWriter`, `roles/bigquery.admin`, `roles/serviceusage.serviceUsageAdmin`, `roles/billing.viewer` (or `roles/bigquery.dataViewer` on the billing dataset) | Host `<PROJECT_ID>` and optional billing export dataset |
| **BI / Cost Analyst** | `roles/bigquery.jobUser` on `<PROJECT_ID>` and `roles/bigquery.dataViewer` on `ag_finops` | Grant `ag_finops` only. Never grant `ag_finops_raw` |
| **Developer** (`/statusline`) | `roles/bigquery.jobUser` on `<PROJECT_ID>` and `roles/bigquery.dataViewer` on `ag_finops.v_my_usage_summary` | Returns only the caller's rows via `SESSION_USER()` |

### Deploy in 3 Steps

1. Clone this repository and open its directory:

   ```bash
   git clone https://github.com/egonzalezpozega/antigravity-cost-attribution.git
   cd antigravity-cost-attribution
   ```

2. Run `setup_bq_finops.sh` with your Google Cloud host project ID.

   For **Day-1 startup** (no BigQuery Billing Export enabled yet), pull live pricing from the Cloud Billing API:

   ```bash
   ./setup_bq_finops.sh --project-id <PROJECT_ID>
   ```

   If you already have **BigQuery Billing Pricing and Usage Export**, pass that project and dataset:

   ```bash
   ./setup_bq_finops.sh \
     --project-id <PROJECT_ID> \
     --billing-project <BILLING_PROJECT> \
     --billing-dataset <BILLING_DATASET> \
     --bq-location US \
     --region-scope GLOBAL \
     --retention-days 180
   ```

3. On a brand-new setup, send one prompt in Antigravity and re-run the same command.

> **NOTE:** Cloud Logging creates the raw destination table only after the first post-sink Antigravity prompt arrives. On a first run without existing logs, `setup_bq_finops.sh` finishes Steps 1–3 and exits with instructions so you can send a test prompt and re-run to finish Steps 4–6.

### Switch to BigQuery Pricing Export Later

BigQuery Pricing Data Export takes 24 to 48 hours to publish its first partition. When `cloud_pricing_export` is ready, follow these two steps with zero downtime to downstream views:

1. Re-run `setup_bq_finops.sh` with `--billing-project` and `--billing-dataset`.
2. Schedule the daily cache refresh SQL from [`step2_pricing_export_swapin.sql`](step2_pricing_export_swapin.sql) (for example, `06:00 UTC`) in BigQuery Scheduled Queries.

---

## Terminal Status Bar

The `statusline.sh` script adds a live cost and context bar to the Antigravity CLI (`agy`). Each developer sees only their own data because the backing view (`ag_finops.v_my_usage_summary`) filters rows to `LOWER(user_email) = LOWER(SESSION_USER())`.

Example output in the terminal:

```text
Gemini 4 Neon | Ctx 42% | Today: 256.4k ($0.78 pool / $0.00 paygo) | 7d: 1.42M ($4.12) | Cache: 64% (saved $2.85)
```

### Install and Enable

Ensure `python3` and `bq` are on your `PATH`, and confirm your account has the **Developer** IAM roles above.

1. Copy the script into the Antigravity CLI directory and make it executable:

   ```bash
   cp ./statusline.sh ~/.gemini/antigravity-cli/statusline.sh
   chmod +x ~/.gemini/antigravity-cli/statusline.sh
   ```

2. Export `AG_FINOPS_PROJECT` in your shell profile (for example, `~/.zshrc`). This variable is required because the script has no default project:

   ```bash
   export AG_FINOPS_PROJECT="<PROJECT_ID>"
   ```

3. Enable the status bar inside `agy`:

   ```text
   /statusline ~/.gemini/antigravity-cli/statusline.sh
   ```

   Alternatively, add this block to `~/.gemini/antigravity-cli/settings.json`:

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

4. Test the script manually from your terminal:

   ```bash
   ~/.gemini/antigravity-cli/statusline.sh --refresh
   echo '{"model":{"display_name":"Gemini 4 Neon"},"context_window":{"used_percentage":42}}' \
     | ~/.gemini/antigravity-cli/statusline.sh
   ```

### Performance Guardrails and Status Messages

The Antigravity CLI calls `/statusline` up to every 300 ms and kills scripts after 5 seconds (disabling the bar after 30 failures). To stay under 100 ms, `statusline.sh` reads a local cache file (`~/.cache/ag-finops-status.json`) and refreshes BigQuery asynchronously every 5 minutes using a 60-second lockfile. The script always exits `0` and shows a short status message on errors:

| Condition | Displayed Status | Retry Backoff |
| :--- | :--- | :--- |
| `AG_FINOPS_PROJECT` is not set | `FinOps: set AG_FINOPS_PROJECT` | Immediate after export |
| First run before cache populates | `FinOps: syncing...` | Background refresh active |
| Missing BigQuery permissions (`403` / `Access Denied`) | `FinOps: no BQ access` | 30 min (`1800s`) |
| Expired or missing `gcloud` login (`401` / `invalid_grant`) | `FinOps: run gcloud auth login` | 10 min (`600s`) |
| `bq` CLI missing from `PATH` | `FinOps: bq not installed` | 30 min (`1800s`) |
| Query timeout (`> 30s`) or transient error | `FinOps: BQ timeout` or `FinOps: unavailable` | 5 min (`300s`) |

### Environment Variables

Configure `statusline.sh` using the environment variables below:

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `AG_FINOPS_PROJECT` | *(required)* | Google Cloud project ID hosting `ag_finops` |
| `AG_FINOPS_CACHE_TTL` | `300` | Cache lifetime in seconds (matches 5-minute view refresh) |
| `AG_FINOPS_CACHE_FILE` | `~/.cache/ag-finops-status.json` | Path to local JSON cache file |
| `AG_FINOPS_PERM_BACKOFF` | `1800` | Retry delay in seconds after `403` or missing `bq` |
| `AG_FINOPS_AUTH_BACKOFF` | `600` | Retry delay in seconds after `401` or auth errors |
| `AG_FINOPS_NO_COLOR=1` / `NO_COLOR=1` | *(unset)* | Disable ANSI color codes |

---

## Dashboards in Looker and Data Studio

Connect Looker or Data Studio to `<PROJECT_ID>.ag_finops.v_report_user_model_daily`. Add a report-level date filter on `usage_date` so BigQuery scans only the selected dates.

### Recommended 3-Page Layout

Organize dashboards into three pages to serve leadership, engineering managers, and cost analysts:

| Page | Recommended Charts | Decision Unlocked |
| :--- | :--- | :--- |
| **1. Executive Overview** | 6 KPI cards (total spend, seat-pool spend, overage spend, cache savings, Weighted Cache Hit %, Active Users), Daily Spend Trend (stacked column), Cost Mix by Model (stacked bar), Spend Share by Model (donut), Top Developers by Spend (stacked bar) | Track total spend, see when seat pools exhaust, and spot top models and power users |
| **2. Per-User Drilldown** | Developer Cost Leaderboard table (with summary row), Developer × Model Spend Matrix (heatmap pivot), Developer Efficiency bubble chart (`total_tokens` vs. `total_estimated_cost_usd`, sized by `overage_cost_usd`) | Enable team showback, compare first-party vs. third-party model use, and spot high-cost outliers |
| **3. Caching Economics** | Prompt Caching Trend (combo chart), Prompt Caching ROI by Model (table with bars), Daily Spend Trend by Model (time series), Daily Token Volume by Type (stacked column) | Quantify cache dollar savings, track model adoption, and catch token spikes early |

<details>
<summary><b>Recommended Calculated Fields (SQL Formulas)</b></summary>

Add these four calculated fields in your BI tool:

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

</details>

---

## Operations and Maintenance

Follow these operational checks to keep attribution accurate over time:

- **Check for unmapped models monthly:** Run `SELECT * FROM <PROJECT_ID>.ag_finops.v_unmapped_model_tokens`. If a new third-party model appears, insert a manual override row into `ag_finops.dim_model_sku_map`.
- **Plan around raw log retention:** Setting `partition_expiration_days` (default `180`) on the raw table also drops those older dates from `mv_user_tokens_daily`. If you need multi-year trends with shorter raw retention, schedule a monthly query to append closed-month rows from `v_report_user_model_daily` into an archive table.
- **Reconcile against Cloud Billing (optional Step 5):** When you pass `--billing-project` and `--billing-dataset`, `setup_bq_finops.sh` automatically deploys reconciliation views if `gcp_billing_export_v1_<ACCOUNT_ID>` exists. Cloud Billing exports trail real-time logs by 4 to 24 hours, so exclude today (UTC) when reviewing tie-out variance.

---

## Reference

### CLI Flags for `setup_bq_finops.sh`

All options supported by `setup_bq_finops.sh` are listed below:

| Flag | Default | Description |
| :--- | :--- | :--- |
| `--project-id <ID>` | *(required)* | Host Google Cloud project running Antigravity / Gemini Enterprise |
| `--bq-location <LOC>` | `US` | BigQuery dataset location (`US`, `EU`, or other multi-region/region) |
| `--region-scope <SCOPE>` | `GLOBAL` | SKU region scope matching your endpoint (`GLOBAL`, `US`, or `EU`) |
| `--raw-dataset <NAME>` | `ag_finops_raw` | Raw Cloud Logging sink dataset |
| `--finops-dataset <NAME>` | `ag_finops` | Curated dataset for caches, Materialized View, and reporting views |
| `--sink-name <NAME>` | `ag-inference-response-to-bq` | Partitioned Cloud Logging sink name |
| `--retention-days <N>` | `180` | Raw table `partition_expiration_days` (`0` disables expiration) |
| `--billing-project <ID>` | *(none)* | Project containing BigQuery Cloud Billing export |
| `--billing-dataset <NAME>` | *(none)* | Dataset containing `cloud_pricing_export` or `gcp_billing_export_v1_*` |
| `--billing-account-id <ID>` | *(auto-detected)* | Cloud Billing Account ID (`XXXXXX-XXXXXX-XXXXXX`) |
| `--no-statusline-view` | *(off)* | Skip creating `ag_finops.v_my_usage_summary` |
| `--bq-label <K:V>` | *(none)* | Optional BigQuery job and dataset label |

### BigQuery Objects Deployed

The pipeline creates the datasets, tables, and views listed below:

| Layer | Object | Type | Purpose |
| :--- | :--- | :--- | :--- |
| Raw ingestion | `ag_finops_raw.businessaicode_googleapis_com_inference_response` | Table | Partitioned by `DATE(timestamp)` (`180`-day expiration), auto-created by the sink |
| Token aggregation | `ag_finops.mv_user_tokens_daily` | Materialized View | 5-minute incremental daily rollup of uncached input, cached read, and output plus reasoning tokens |
| Token unpivot | `ag_finops.v_user_tokens_daily` | View | Splits daily totals into separate rows for uncached input, cached read, and output tokens |
| Live pricing cache | `ag_finops.dim_sku_unit_prices_cache` | Table | Daily USD list and contract unit prices per 1M tokens |
| Latest pricing cache | `ag_finops.dim_sku_latest_prices_cache` | Table | Most recent price per SKU for fallback beyond the 90-day lookback |
| Pricing view | `ag_finops.v_sku_unit_prices` | View | Stable read view over `dim_sku_unit_prices_cache` |
| Manual SKU overrides | `ag_finops.dim_model_sku_map` | Table | Optional override mappings for custom or new third-party models |
| Auto SKU mapper | `ag_finops.v_auto_model_sku_map_source` | View | Regex parser matching Gemini and Claude `GA`/`Online` SKU descriptions |
| Auto SKU cache | `ag_finops.dim_auto_model_sku_map_cache` | Table | Materialized SKU lookup cache (exposed via `ag_finops.v_auto_model_sku_map`) |
| Cost attribution | `ag_finops.v_user_cost_attribution_daily` | View | Joins tokens to SKUs and unit rates to compute spend and prompt-cache savings |
| BI reporting | `ag_finops.v_report_user_model_daily` | View | Primary BI view (1 row per date, user email, model, and client) |
| Guardrail | `ag_finops.v_unmapped_model_tokens` | View | Lists any model ID missing a SKU mapping or unit price |
| Self-service | `ag_finops.v_my_usage_summary` | View | Today and rolling 7-day summary scoped to `SESSION_USER()` |
| Reconciliation *(opt.)* | `ag_finops.v_reconciliation_sku_daily` | View | Compares `OVERAGE_QUOTA` logs against billed SKUs in `gcp_billing_export_v1_*` |
| Reconciliation *(opt.)* | `ag_finops.v_reconciliation_model_daily` | View | Daily model tie-out isolating Claude 5-minute cache-write pricing differences |

### Repository Files

Each script and SQL file in this repository serves a specific step:

| File | Purpose |
| :--- | :--- |
| [`setup_bq_finops.sh`](setup_bq_finops.sh) | End-to-end deployment script running Steps 1–6 plus the `/statusline` view |
| [`bootstrap_pricing_v1beta.py`](bootstrap_pricing_v1beta.py) | Day-1 Cloud Billing API (`v1beta` with `v1` fallback) pricing fetcher for `bq load` |
| [`statusline.sh`](statusline.sh) | Antigravity CLI (`/statusline`) cached cost and session telemetry bar |
| [`step1_provision.sh`](step1_provision.sh) | Standalone Step 1: APIs, datasets, partitioned sink, and writer IAM grant |
| [`step2_pricing_export_swapin.sql`](step2_pricing_export_swapin.sql) | Standalone Step 2: `dim_model_sku_map`, `cloud_pricing_export` view, and daily refresh query |
| [`step3_auto_sku_mapper.sql`](step3_auto_sku_mapper.sql) | Standalone Step 3: automatic Gemini and Claude SKU mapper and cache |
| [`step4_attribution_and_reporting.sql`](step4_attribution_and_reporting.sql) | Standalone Step 4: Materialized View, attribution, BI reporting, and guardrail views |
| [`step5_reconciliation_template.sql`](step5_reconciliation_template.sql) | Standalone Step 5: optional Cloud Billing usage export reconciliation views |
| [`step6_verification_and_retention.sql`](step6_verification_and_retention.sql) | Standalone Step 6: post-deployment health checks and 180-day partition expiration |
| [`step7_self_service_statusline_view.sql`](step7_self_service_statusline_view.sql) | Standalone Step 7: `SESSION_USER()`-scoped `v_my_usage_summary` view |

<details>
<summary><b>Standalone Pricing Bootstrap Usage (<code>bootstrap_pricing_v1beta.py</code>)</b></summary>

`setup_bq_finops.sh` runs this script automatically in Day-1 mode. To generate a newline-delimited JSON pricing file standalone, pass your project and billing account IDs:

```bash
PROJECT_ID="<PROJECT_ID>" \
BILLING_ACCOUNT="<BILLING_ACCOUNT_ID>" \
OUTPUT_NDJSON="/tmp/sku_unit_prices.ndjson" \
python3 ./bootstrap_pricing_v1beta.py
```

The script queries `cloudbilling.googleapis.com/v1beta/billingAccounts/<BILLING_ACCOUNT>/services`, fetches account-specific `listPrice` and `contractPrice` values (falling back to public `v1` catalog `pricingInfo` when needed), and normalizes prices to USD per 1M tokens.

</details>
