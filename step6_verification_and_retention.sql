-- Step 6: Verification health checks & 180-day partition expiration
-- Project: <PROJECT_ID>

-- 1. Confirm zero unmapped models or missing SKU prices
SELECT * FROM `<PROJECT_ID>.ag_finops.v_unmapped_model_tokens`;

-- 2. Verify daily per-user attribution (tokens and USD)
SELECT
  usage_date, user_email, model_name,
  total_tokens, cache_hit_rate_pct,
  in_pool_cost_usd, overage_cost_usd,
  estimated_cache_savings_usd, total_estimated_cost_usd
FROM `<PROJECT_ID>.ag_finops.v_report_user_model_daily`
ORDER BY usage_date DESC, total_estimated_cost_usd DESC
LIMIT 50;

-- 3. Configure 180-day partition expiration on raw log table
ALTER TABLE `<PROJECT_ID>.ag_finops_raw.businessaicode_googleapis_com_inference_response`
SET OPTIONS (partition_expiration_days = 180);
