#!/usr/bin/env python3
"""
Step 2 (Day-1 Bootstrap): Fetch live Gemini & Claude token SKU pricing
from the Cloud Billing Account Pricing API (v1beta) for a given billing account
and load into BigQuery ag_finops.dim_sku_unit_prices_cache.

Matches the exact schema produced by v_sku_unit_prices_source (Guide pp. 11-12)
so switching to BigQuery Pricing Data Export (cloud_pricing_export) later
requires zero changes to downstream views.
"""
import concurrent.futures
import datetime
import json
import os
import re
import subprocess
import sys
import urllib.parse
import urllib.request

PROJECT_ID = os.environ.get("PROJECT_ID", "")
BILLING_ACCOUNT = os.environ.get("BILLING_ACCOUNT", "")
OUTPUT_NDJSON = os.environ.get(
    "OUTPUT_NDJSON",
    os.path.join(os.getcwd(), "sku_unit_prices_bootstrap.ndjson"),
)

SKU_PATTERN = re.compile(r"^\s*(gemini|claude)\b", re.IGNORECASE)


def get_access_token() -> str:
    env = os.environ.copy()
    existing = env.get("CLOUDSDK_METRICS_ENVIRONMENT", "")
    env["CLOUDSDK_METRICS_ENVIRONMENT"] = (
        f"{existing} datacloud.antigravity".strip()
    )
    out = subprocess.check_output(
        ["gcloud", "auth", "print-access-token"], env=env, text=True
    )
    return out.strip()


def api_get(url: str, token: str) -> dict:
    req = urllib.request.Request(
        url,
        headers={
            "Authorization": f"Bearer {token}",
            "X-Goog-User-Project": PROJECT_ID,
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def money_to_float(m: dict | None) -> float | None:
    if not m:
        return None
    units = int(m.get("units", 0) or 0)
    nanos = int(m.get("nanos", 0) or 0)
    return units + nanos / 1e9


def normalize_price_per_1m(
    amount: float | None,
    unit: str,
    unit_desc: str,
    unit_qty: float,
) -> float | None:
    if amount is None:
        return None
    u = (unit or "").lower()
    ud = (unit_desc or "").lower()
    if "million" in ud or "10^6" in u or unit_qty == 1_000_000:
        return amount
    if unit_qty > 0 and ("token" in ud or "count" in u or u in ("1", "cnt")):
        return (amount / unit_qty) * 1e6
    if unit_qty == 1000:
        return amount * 1000.0
    if unit_qty > 0 and unit_qty != 1:
        return (amount / unit_qty) * 1e6
    return amount


def list_matching_skus(token: str) -> list[dict]:
    # List Vertex AI + Gemini + Claude SKUs via v1beta billingAccountSkus
    # Use filter on billingAccountService or paginate all SKUs matching Gemini/Claude
    # First discover all services whose displayName mentions Vertex, Gemini, Claude, Anthropic
    services_url = (
        f"https://cloudbilling.googleapis.com/v1beta/billingAccounts/"
        f"{BILLING_ACCOUNT}/services?pageSize=5000"
    )
    svc_ids = set()
    next_token = None
    while True:
        u = services_url + (
            f"&pageToken={urllib.parse.quote(next_token)}" if next_token else ""
        )
        data = api_get(u, token)
        for s in data.get("billingAccountServices", []):
            dn = (s.get("displayName") or "").lower()
            if any(
                k in dn
                for k in ("vertex ai", "gemini", "claude", "anthropic", "opus", "sonnet", "haiku")
            ):
                svc_ids.add(s["serviceId"])
        next_token = data.get("nextPageToken")
        if not next_token:
            break

    print(f"Found {len(svc_ids)} candidate AI services: {sorted(svc_ids)}", file=sys.stderr)

    # Fetch SKUs per service using v1beta billingAccountSkus filter (or v1 service skus)
    matched = []
    seen = set()
    for svc_id in sorted(svc_ids):
        # Use v1beta filter if supported, else v1 services/{svc_id}/skus to get skuIds fast
        v1_url = f"https://cloudbilling.googleapis.com/v1/services/{svc_id}/skus?pageSize=5000"
        next_token = None
        while True:
            u = v1_url + (
                f"&pageToken={urllib.parse.quote(next_token)}" if next_token else ""
            )
            try:
                data = api_get(u, token)
            except Exception as e:
                print(f"Warning: v1 skus fetch failed for {svc_id}: {e}", file=sys.stderr)
                break
            for sku in data.get("skus", []):
                sku_id = sku.get("skuId")
                desc = sku.get("description", "")
                if sku_id and sku_id not in seen and SKU_PATTERN.search(desc):
                    seen.add(sku_id)
                    matched.append(
                        {
                            "service_id": svc_id,
                            "sku_id": sku_id,
                            "sku_description": desc,
                            "pricing_info": sku.get("pricingInfo", []),
                        }
                    )
            next_token = data.get("nextPageToken")
            if not next_token:
                break

    print(f"Matched {len(matched)} Gemini/Claude SKUs across candidate services.", file=sys.stderr)
    return matched


def fetch_v1beta_price(sku: dict, token: str, effective_date: str) -> dict | None:
    sku_id = sku["sku_id"]
    url = (
        f"https://cloudbilling.googleapis.com/v1beta/billingAccounts/"
        f"{BILLING_ACCOUNT}/skus/{sku_id}/price"
    )
    list_per_1m = None
    contract_per_1m = None
    currency_code = "USD"
    price_source = "CLOUD_BILLING_V1BETA_API"

    try:
        p = api_get(url, token)
        currency_code = p.get("currencyCode", "USD")
        rate = p.get("rate", {})
        unit_info = rate.get("unitInfo", {})
        unit = unit_info.get("unit", "")
        unit_desc = unit_info.get("unitDescription", "")
        unit_qty = float((unit_info.get("unitQuantity") or {}).get("value", 1) or 1)
        tiers = rate.get("tiers", [])
        tier0 = None
        for t in tiers:
            start_val = float((t.get("startAmount") or {}).get("value", 0) or 0)
            if start_val == 0:
                tier0 = t
                break
        if tier0 is None and tiers:
            tier0 = tiers[0]
        if tier0:
            lp = money_to_float(tier0.get("listPrice"))
            cp = money_to_float(tier0.get("contractPrice"))
            list_per_1m = normalize_price_per_1m(lp, unit, unit_desc, unit_qty)
            contract_per_1m = normalize_price_per_1m(cp, unit, unit_desc, unit_qty)
    except Exception:
        # Fallback to v1 catalog pricingInfo if v1beta price is unavailable for a SKU
        price_source = "CLOUD_BILLING_V1_CATALOG"
        pinfo = sku.get("pricing_info") or []
        if pinfo:
            expr = pinfo[0].get("pricingExpression", {})
            unit = expr.get("usageUnit", "")
            unit_desc = expr.get("usageUnitDescription", "")
            unit_qty = float(expr.get("baseUnitConversionFactor", 1) or 1)
            display_qty = float(expr.get("displayQuantity", 1) or 1)
            rates = expr.get("tieredRates", [])
            t0 = next((r for r in rates if (r.get("startUsageAmount", 0) or 0) == 0), rates[0] if rates else None)
            if t0:
                up = money_to_float(t0.get("unitPrice"))
                # v1 tieredRates unitPrice is per usageUnit; convert to per 1M tokens
                if "10^6" in unit.lower() or "million" in unit_desc.lower():
                    list_per_1m = up
                elif unit_qty > 0:
                    list_per_1m = (up / unit_qty) * 1e6 if up is not None else None
                else:
                    list_per_1m = up * display_qty if up is not None else None
                contract_per_1m = list_per_1m

    if list_per_1m is None:
        return None

    eff_per_1m = contract_per_1m if contract_per_1m is not None else list_per_1m
    disc_pct = (
        ((list_per_1m - eff_per_1m) / list_per_1m) * 100.0
        if list_per_1m > 0
        else 0.0
    )

    return {
        "effective_date": effective_date,
        "service_id": sku["service_id"],
        "sku_id": sku_id,
        "sku_description": sku["sku_description"],
        "currency_code": "USD",
        "account_currency_code": currency_code,
        "list_price_per_1m": f"{list_per_1m:.9f}",
        "effective_price_per_1m": f"{eff_per_1m:.9f}",
        "effective_discount_pct": f"{disc_pct:.9f}",
        "price_source": price_source,
    }


def main():
    if not PROJECT_ID or not BILLING_ACCOUNT:
        sys.exit("ERROR: Set PROJECT_ID and BILLING_ACCOUNT environment variables before running.")
    token = get_access_token()
    effective_date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    skus = list_matching_skus(token)
    rows = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as ex:
        futs = [ex.submit(fetch_v1beta_price, s, token, effective_date) for s in skus]
        for fut in concurrent.futures.as_completed(futs):
            row = fut.result()
            if row:
                rows.append(row)

    rows.sort(key=lambda r: (r["service_id"], r["sku_id"]))
    os.makedirs(os.path.dirname(OUTPUT_NDJSON), exist_ok=True)
    with open(OUTPUT_NDJSON, "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")

    print(f"Wrote {len(rows)} priced Gemini/Claude SKUs to {OUTPUT_NDJSON}", file=sys.stderr)
    # Print a quick preview of Neon / Flash Lite / Claude SKUs
    for r in rows:
        d = r["sku_description"].lower()
        if any(k in d for k in ("neon", "3.5 flash", "sonnet 5", "opus 5", "2.5 pro", "3 pro")):
            if any(k in d for k in ("text input", "text output", "input token", "output token", "caching", "cache read")):
                print(
                    f"  {r['sku_id']} | {r['sku_description']} | list=${float(r['list_price_per_1m']):.4f}/1M | eff=${float(r['effective_price_per_1m']):.4f}/1M | {r['price_source']}",
                    file=sys.stderr,
                )


if __name__ == "__main__":
    main()
