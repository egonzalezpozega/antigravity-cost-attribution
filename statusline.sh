#!/usr/bin/env python3
"""
Antigravity CLI (/statusline) custom FinOps & Session Telemetry status bar.

Combines:
  1. Live session telemetry piped by `agy` on stdin (model, context %, state).
  2. Cached developer FinOps summary from BigQuery
     (`<PROJECT_ID>.ag_finops.v_my_usage_summary`), refreshed
     asynchronously in the background at most once every 5 minutes (matching
     mv_user_tokens_daily's 5-minute refresh interval).

Design guardrails:
  - Foreground always completes in <100ms (well under agy's 5s hard kill).
  - Never queries BigQuery synchronously; uses an atomic cache + 60s lockfile.
  - Classifies BigQuery IAM (403), auth (401/reauth), and missing-CLI errors
    with clean status text and automatic backoff (30m on 403/missing CLI).
  - Always exits 0 so agy never auto-disables the statusline.
"""
import json
import os
import subprocess
import sys
import time

PROJECT_ID = os.environ.get("AG_FINOPS_PROJECT", "").strip()
VIEW_FQN = f"`{PROJECT_ID}.ag_finops.v_my_usage_summary`" if PROJECT_ID else ""
CACHE_TTL_SEC = int(os.environ.get("AG_FINOPS_CACHE_TTL", "300"))
PERM_BACKOFF_SEC = int(os.environ.get("AG_FINOPS_PERM_BACKOFF", "1800"))
AUTH_BACKOFF_SEC = int(os.environ.get("AG_FINOPS_AUTH_BACKOFF", "600"))
CACHE_DIR = os.path.expanduser("~/.cache")
CACHE_FILE = os.environ.get(
    "AG_FINOPS_CACHE_FILE", os.path.join(CACHE_DIR, "ag-finops-status.json")
)
LOCK_FILE = f"{CACHE_FILE}.lock"
NO_COLOR = bool(os.environ.get("NO_COLOR") or os.environ.get("AG_FINOPS_NO_COLOR"))

# ANSI colors
RESET = "" if NO_COLOR else "\033[0m"
BOLD = "" if NO_COLOR else "\033[1m"
DIM = "" if NO_COLOR else "\033[2m"
CYAN = "" if NO_COLOR else "\033[36m"
GREEN = "" if NO_COLOR else "\033[32m"
YELLOW = "" if NO_COLOR else "\033[33m"
RED = "" if NO_COLOR else "\033[31m"

ERROR_DISPLAY = {
    "missing_project": ("FinOps: set AG_FINOPS_PROJECT", YELLOW),
    "permission_denied": ("FinOps: no BQ access", YELLOW),
    "auth_required": ("FinOps: run gcloud auth login", YELLOW),
    "bq_missing": ("FinOps: bq not installed", YELLOW),
    "timeout": ("FinOps: BQ timeout", DIM),
    "unavailable": ("FinOps: unavailable", DIM),
}


def fmt_tokens(val) -> str:
    try:
        n = float(val or 0)
    except (TypeError, ValueError):
        return "0"
    if n >= 1_000_000:
        return f"{n / 1_000_000:.2f}M"
    if n >= 1_000:
        return f"{n / 1_000:.1f}k"
    return f"{int(n)}"


def fmt_usd(val) -> str:
    try:
        n = float(val or 0)
    except (TypeError, ValueError):
        n = 0.0
    return f"${n:.2f}"


def classify_error(raw_msg: str) -> tuple[str, int]:
    """Return (error_code, retry_after_sec) from bq stderr/stdout text."""
    low = (raw_msg or "").lower()
    if any(
        k in low
        for k in (
            "reauthentication",
            "re-authenticate",
            "invalid_grant",
            "gcloud auth",
            "unauthenticated",
            "credentials",
            "401",
            "not logged in",
            "refresh token",
        )
    ):
        return "auth_required", AUTH_BACKOFF_SEC
    if any(
        k in low
        for k in (
            "access denied",
            "permission_denied",
            "permission denied",
            "does not have",
            "bigquery.jobs.create",
            "bigquery.tables.getdata",
            "forbidden",
            "403",
        )
    ):
        return "permission_denied", PERM_BACKOFF_SEC
    return "unavailable", CACHE_TTL_SEC


def refresh_cache_now() -> None:
    """Runs inside detached background worker (--refresh)."""
    if not PROJECT_ID:
        return
    os.makedirs(os.path.dirname(CACHE_FILE) or CACHE_DIR, exist_ok=True)
    # Lockfile check (stale after 60s)
    try:
        if os.path.exists(LOCK_FILE) and (time.time() - os.path.getmtime(LOCK_FILE)) < 60:
            return
        with open(LOCK_FILE, "w", encoding="utf-8") as lf:
            lf.write(str(os.getpid()))
    except OSError:
        return

    payload: dict
    try:
        cmd = [
            "bq",
            f"--project_id={PROJECT_ID}",
            "query",
            "--use_legacy_sql=false",
            "--format=json",
            "--quiet",
            "--label",
            "datacloud:antigravity",
            f"SELECT * FROM {VIEW_FQN}",
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if res.returncode != 0:
            combined = f"{res.stderr or ''}\n{res.stdout or ''}".strip()
            err_code, retry_after = classify_error(combined)
            payload = {
                "fetched_at": time.time(),
                "retry_after_sec": retry_after,
                "status": "error",
                "error_code": err_code,
                "error": combined[:240],
                "data": {},
            }
        else:
            rows = json.loads((res.stdout or "").strip() or "[]")
            payload = {
                "fetched_at": time.time(),
                "retry_after_sec": CACHE_TTL_SEC,
                "status": "ok",
                "error_code": None,
                "data": rows[0] if rows else {},
            }
    except FileNotFoundError:
        payload = {
            "fetched_at": time.time(),
            "retry_after_sec": PERM_BACKOFF_SEC,
            "status": "error",
            "error_code": "bq_missing",
            "error": "bq CLI not found on PATH",
            "data": {},
        }
    except subprocess.TimeoutExpired:
        payload = {
            "fetched_at": time.time(),
            "retry_after_sec": CACHE_TTL_SEC,
            "status": "error",
            "error_code": "timeout",
            "error": "BigQuery query timed out after 30s",
            "data": {},
        }
    except Exception as exc:
        err_code, retry_after = classify_error(str(exc))
        payload = {
            "fetched_at": time.time(),
            "retry_after_sec": retry_after,
            "status": "error",
            "error_code": err_code,
            "error": str(exc)[:240],
            "data": {},
        }

    # On transient/auth errors, preserve prior good data if available (except on 403 revoked access)
    if payload["status"] == "error" and payload.get("error_code") != "permission_denied":
        try:
            with open(CACHE_FILE, "r", encoding="utf-8") as f:
                prev = json.load(f)
            if prev.get("data"):
                payload["data"] = prev["data"]
        except Exception:
            pass

    tmp = f"{CACHE_FILE}.tmp.{os.getpid()}"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(payload, f)
        os.replace(tmp, CACHE_FILE)
    except OSError:
        pass
    finally:
        try:
            os.remove(LOCK_FILE)
        except OSError:
            pass


def maybe_spawn_refresh(cache: dict | None) -> None:
    now = time.time()
    fetched_at = float(cache.get("fetched_at", 0)) if cache else 0.0
    ttl = int(cache.get("retry_after_sec", CACHE_TTL_SEC)) if cache else CACHE_TTL_SEC
    if (now - fetched_at) < ttl:
        return
    if os.path.exists(LOCK_FILE) and (now - os.path.getmtime(LOCK_FILE)) < 60:
        return
    try:
        subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), "--refresh"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except Exception:
        pass


def read_stdin_json() -> dict:
    try:
        if sys.stdin.isatty():
            return {}
        raw = sys.stdin.read().strip()
        return json.loads(raw) if raw else {}
    except Exception:
        return {}


def render() -> None:
    event = read_stdin_json()

    cache = None
    if PROJECT_ID:
        try:
            with open(CACHE_FILE, "r", encoding="utf-8") as f:
                cache = json.load(f)
        except Exception:
            cache = None
        maybe_spawn_refresh(cache)

    parts = []

    # 1. Live session fields from agy stdin JSON
    model_obj = event.get("model")
    if isinstance(model_obj, dict):
        model_name = model_obj.get("display_name") or model_obj.get("name") or model_obj.get("id")
    else:
        model_name = model_obj or event.get("modelName")
    if model_name:
        parts.append(f"{BOLD}{CYAN}{model_name}{RESET}")

    ctx = event.get("context_window")
    if isinstance(ctx, dict) and ctx.get("used_percentage") is not None:
        try:
            pct = float(ctx["used_percentage"])
            ctx_color = RED if pct >= 85 else (YELLOW if pct >= 65 else GREEN)
            parts.append(f"Ctx {ctx_color}{pct:.0f}%{RESET}")
        except (TypeError, ValueError):
            pass

    # 2. Cached BigQuery FinOps metrics (v_my_usage_summary)
    if not PROJECT_ID:
        parts.append(f"{YELLOW}FinOps: set AG_FINOPS_PROJECT{RESET}")
        sep = f" {DIM}|{RESET} "
        print(sep.join(parts))
        return

    data = (cache or {}).get("data") or {}
    status = (cache or {}).get("status")
    err_code = (cache or {}).get("error_code")

    if data:
        today_tok = fmt_tokens(data.get("today_tokens"))
        today_pool = fmt_usd(data.get("today_in_pool_usd"))
        today_over = float(data.get("today_overage_usd") or 0)
        today_over_str = (
            f"{RED}{fmt_usd(today_over)} paygo{RESET}"
            if today_over > 0
            else f"{DIM}$0.00 paygo{RESET}"
        )
        d7_tok = fmt_tokens(data.get("d7_tokens"))
        d7_total = fmt_usd(data.get("d7_total_usd"))
        cache_pct = float(data.get("d7_cache_hit_pct") or 0)
        cache_save = fmt_usd(data.get("d7_cache_savings_usd"))

        parts.append(f"Today: {BOLD}{today_tok}{RESET} ({GREEN}{today_pool} pool{RESET} / {today_over_str})")
        parts.append(f"7d: {BOLD}{d7_tok}{RESET} ({d7_total})")
        stale_tag = f" {YELLOW}(stale){RESET}" if status == "error" else ""
        parts.append(f"Cache: {CYAN}{cache_pct:.0f}%{RESET} {DIM}(saved {cache_save}){RESET}{stale_tag}")
    elif status == "error":
        label, color = ERROR_DISPLAY.get(err_code, ("FinOps: unavailable", DIM))
        parts.append(f"{color}{label}{RESET}")
    else:
        parts.append(f"{DIM}FinOps: syncing...{RESET}")

    sep = f" {DIM}|{RESET} "
    print(sep.join(parts))


def main() -> None:
    try:
        if len(sys.argv) > 1 and sys.argv[1] == "--refresh":
            refresh_cache_now()
        else:
            render()
    except Exception:
        print("Antigravity FinOps")


if __name__ == "__main__":
    main()
