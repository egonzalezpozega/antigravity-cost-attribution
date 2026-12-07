#!/usr/bin/env bash
# Step 1: Provision APIs, BigQuery datasets, and partitioned Cloud Logging sink
# Project: <PROJECT_ID>
set -euo pipefail

export PROJECT_ID="<PROJECT_ID>"
export BQ_LOCATION="US"
export RAW_DATASET="ag_finops_raw"
export FINOPS_DATASET="ag_finops"
export SINK_NAME="ag-inference-response-to-bq"

gcloud services enable \
  bigquery.googleapis.com \
  logging.googleapis.com \
  cloudbilling.googleapis.com \
  --project="${PROJECT_ID}"

bq --project_id="${PROJECT_ID}" mk --location="${BQ_LOCATION}" \
  --dataset "${PROJECT_ID}:${RAW_DATASET}" || true
bq --project_id="${PROJECT_ID}" mk --location="${BQ_LOCATION}" \
  --dataset "${PROJECT_ID}:${FINOPS_DATASET}" || true

SINK_FILTER="logName=\"projects/${PROJECT_ID}/logs/businessaicode.googleapis.com%2Finference_response\""
SINK_DEST="bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${RAW_DATASET}"

gcloud logging sinks create "${SINK_NAME}" "${SINK_DEST}" \
  --log-filter="${SINK_FILTER}" \
  --use-partitioned-tables \
  --project="${PROJECT_ID}"

WRITER_SA=$(gcloud logging sinks describe "${SINK_NAME}" \
  --project="${PROJECT_ID}" \
  --format="value(writerIdentity)")

bq --project_id="${PROJECT_ID}" query --use_legacy_sql=false \
  "GRANT \`roles/bigquery.dataEditor\` ON SCHEMA \`${PROJECT_ID}\`.${RAW_DATASET} TO \"${WRITER_SA}\";"
