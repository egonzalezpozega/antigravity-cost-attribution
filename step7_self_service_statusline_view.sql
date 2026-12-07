-- Step 7 (Optional): Self-service developer usage view for Antigravity CLI /statusline
-- Project: <PROJECT_ID>
-- Security: Filters strictly to LOWER(user_email) = LOWER(SESSION_USER()) so each
-- developer only sees their own usage and spend, never teammates' data.

CREATE OR REPLACE VIEW `<PROJECT_ID>.ag_finops.v_my_usage_summary` AS
WITH scoped AS (
  SELECT *
  FROM `<PROJECT_ID>.ag_finops.v_report_user_model_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 6 DAY)
    AND LOWER(user_email) = LOWER(SESSION_USER())
)
SELECT
  SESSION_USER() AS viewer_email,
  CURRENT_DATE() AS as_of_utc_date,
  -- Today (UTC)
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
        NULLIF(
          SUM(IF(usage_date = CURRENT_DATE(), input_uncached_tokens + input_cached_tokens, 0)),
          0
        )
      ) * 100,
      0
    ),
    1
  ) AS today_cache_hit_pct,
  -- Rolling 7 Days (UTC, inclusive of today)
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
