#!/usr/bin/env bash
set -euo pipefail

# === CONFIG ===
DATA_DIR="/opt/env-sensor-data"
DAILY_SRC="${DATA_DIR}/daily_export.parquet"
DAILY_SRC_STAGING="${DATA_DIR}/daily_export_staging.parquet"
DATE_UTC="$(date -u +%Y-%m-%d)"
LOG="/home/aha48/sensor_readings_upload.log"

# S3 destination
AWS_PROFILE="env-sensors"
S3_BUCKET="s3://spinup-002f52-yale-env-sensor-poc-data"

# Fabric destination (service principal auth)
FABRIC_APP_ID="c8060d79-3927-46b2-943e-d13020cfcefe"
FABRIC_TENANT_ID="dd8cbebb-2139-4df8-b411-4e3e87abeb5c"
FABRIC_CERT="/home/aha48/fabric-service-principal-combined.pem"

# Fabric landing areas. DEV listed first so that if TEST has issues,
# the DEV flow (which Power BI depends on) is already done before we
# touch TEST. Add or remove entries here to change destinations.
FABRIC_BASES=(
  "https://edafileuploads.dfs.core.windows.net/cultural-heritage-environmental-monitoring-dev/Incoming"
  "https://edafileuploads.dfs.core.windows.net/cultural-heritage-environmental-monitoring-tst/Incoming"
)

# Add the PROD landing area on/after the go-live delivery date (first PROD drop is
# 2026-06-16, carrying the 15th's data). DEV/TST stay enabled as a safety net.
# Touch ${DATA_DIR}/PROD_UPLOAD_OFF to disable the PROD upload without editing this file.
PROD_BASE="https://edafileuploads.dfs.core.windows.net/cultural-heritage-environmental-monitoring-prd/Incoming"
PROD_START_YMD=20260616
PROD_KILL_FILE="${DATA_DIR}/PROD_UPLOAD_OFF"

# Areas that receive reference/threshold files (not the readings parquet).
# New file types start in DEV only; DM promotes by editing this file to e.g.
# "dev,tst" or "dev,tst,prd". Missing file means DEV only.
THRESHOLD_AREAS_FILE="${DATA_DIR}/threshold_upload_areas"
THRESHOLD_AREAS="dev"
if [[ -f "$THRESHOLD_AREAS_FILE" ]]; then
  THRESHOLD_AREAS="$(tr -d '[:space:]' < "$THRESHOLD_AREAS_FILE")"
fi
if [[ ! -f "$PROD_KILL_FILE" ]] && (( $(date -u +%Y%m%d) >= PROD_START_YMD )); then
  FABRIC_BASES+=( "$PROD_BASE" )
fi

# Databricks landing areas (parallel run alongside Fabric, from 2026-11-10,
# per Michael Dunlap). Same service principal and cert. Appended after Fabric
# so a Databricks problem never delays a Fabric drop. Area gating works the
# same way (dev/tst/prd parsed from the container name).
DATABRICKS_BASES=(
  "https://azureedastorage.dfs.core.windows.net/cultural-heritage-environmental-monitoring-dev/Incoming"
  "https://azureedastorage.dfs.core.windows.net/cultural-heritage-environmental-monitoring-tst/Incoming"
)

# Databricks PROD (separate storage account) starts with the 2026-12-10 UTC run,
# per Azm, and receives the same readings file as Fabric PROD.
# Touch ${DATA_DIR}/DATABRICKS_PROD_UPLOAD_OFF to disable it without editing this file.
DATABRICKS_PROD_BASE="https://azureedaprodstorage.dfs.core.windows.net/cultural-heritage-environmental-monitoring-prd/Incoming"
DATABRICKS_PROD_START_YMD=20261210
DATABRICKS_PROD_KILL_FILE="${DATA_DIR}/DATABRICKS_PROD_UPLOAD_OFF"
if [[ ! -f "$DATABRICKS_PROD_KILL_FILE" ]] && (( $(date -u +%Y%m%d) >= DATABRICKS_PROD_START_YMD )); then
  DATABRICKS_BASES+=( "$DATABRICKS_PROD_BASE" )
fi
FABRIC_BASES+=( "${DATABRICKS_BASES[@]}" )

# ---------------------------------------------------------------------------
# Helper: upload a file to S3 and to every configured Fabric landing area
# ---------------------------------------------------------------------------
upload_file() {
  local src_file="$1"
  local s3_dest="$2"
  local dest_filename="$3"
  local label="$4"
  local areas="${5:-dev,tst,prd}"

  if [ ! -f "$src_file" ]; then
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] ERROR: ${label} file not found: ${src_file}" >> "$LOG"
    return 1
  fi

  # Upload to S3 (skipped when s3_dest is empty)
  if [ -z "$s3_dest" ]; then
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Skipping S3 for ${label} (no S3 destination)." >> "$LOG"
    RESULT_S3="skipped"
  elif { echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Uploading ${label} to S3: ${s3_dest}" >> "$LOG"; aws s3 cp "$src_file" "$s3_dest" --profile "$AWS_PROFILE" >> "$LOG" 2>&1; }; then
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] S3 ${label} upload complete." >> "$LOG"
    RESULT_S3="ok"
  else
    RESULT_S3="failed"
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] ERROR: S3 ${label} upload failed." >> "$LOG"
    # Don't return; still try Fabric. S3 failure shouldn't block Fabric uploads.
  fi

  # Upload to every Fabric landing area. Track per-destination success.
  local fabric_failures=0
  local fabric_attempts=0
  for base in "${FABRIC_BASES[@]}"; do
    fabric_attempts=$((fabric_attempts + 1))
    local fabric_dest="${base}/${dest_filename}"
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Uploading ${label} to Fabric: ${fabric_dest}" >> "$LOG"
    local area
    area="$(echo "$base" | sed -E 's#.*monitoring-([a-z]+)/Incoming#\1#')"
    # Status key: Fabric areas stay "dev"/"tst"/"prd"; Databricks areas get a
    # "databricks-" prefix so they don't overwrite the Fabric result.
    local key="$area"
    [[ "$base" != *edafileuploads* ]] && key="databricks-${area}"
    # Gate on the destination key: "dev"/"tst"/"prd" for Fabric,
    # "databricks-dev"/"databricks-tst"/"databricks-prd" for Databricks.
    if [[ ",${areas}," != *",${key},"* ]]; then
      echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Skipping ${label} for ${area} (not in ${areas})." >> "$LOG"
      fabric_attempts=$((fabric_attempts - 1))
      continue
    fi
    if azcopy copy "$src_file" "$fabric_dest" >> "$LOG" 2>&1; then
      echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Fabric ${label} upload complete: ${fabric_dest}" >> "$LOG"
      RESULT_FABRIC="${RESULT_FABRIC}${RESULT_FABRIC:+,}\"${key}\":\"ok\""
    else
      RESULT_FABRIC="${RESULT_FABRIC}${RESULT_FABRIC:+,}\"${key}\":\"failed\""
      echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] ERROR: Fabric ${label} upload failed: ${fabric_dest}" >> "$LOG"
      fabric_failures=$((fabric_failures + 1))
    fi
  done

  # Exit nonzero only if every Fabric destination failed.
  if [ "$fabric_failures" -gt 0 ] && [ "$fabric_failures" -eq "$fabric_attempts" ]; then
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] ERROR: All ${fabric_attempts} Fabric destinations failed for ${label}." >> "$LOG"
    return 1
  elif [ "$fabric_failures" -gt 0 ]; then
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] WARNING: ${fabric_failures} of ${fabric_attempts} Fabric destinations failed for ${label}." >> "$LOG"
  fi
}

# === MAIN ===
RESULT_S3="not_attempted"
RESULT_FABRIC=""
echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Starting upload..." >> "$LOG"
echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Fabric destinations: ${#FABRIC_BASES[@]}" >> "$LOG"

# Authenticate to Fabric via service principal (once, up front)
echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Authenticating to Fabric..." >> "$LOG"
azcopy login --service-principal --application-id "$FABRIC_APP_ID" --tenant-id "$FABRIC_TENANT_ID" --certificate-path "$FABRIC_CERT" >> "$LOG" 2>&1

# --- Daily incremental upload (delta only) ---
delivery_ok=0
if upload_file \
  "$DAILY_SRC" \
  "${S3_BUCKET}/daily/sensor_readings_${DATE_UTC}.parquet" \
  "sensor_readings_${DATE_UTC}.parquet" \
  "daily-incremental" "prd,databricks-dev,databricks-tst,databricks-prd"; then
  # Databricks DEV/TST get the PROD readings file (from 2026-11-16, per Azm)
  # so DM can validate counts against PROD Fabric. Databricks PROD gets it too
  # (from 2026-12-10). Delivery health follows Fabric prd only, so a Databricks
  # success can't mask a PROD failure.
  [[ "$RESULT_FABRIC" != *'"prd":"failed"'* ]] && delivery_ok=1
fi
READINGS_S3="$RESULT_S3"

# Staging readings (wider building allowlist) to Fabric DEV and TST only.
if [ -f "$DAILY_SRC_STAGING" ]; then
  upload_file "$DAILY_SRC_STAGING" "" \
    "sensor_readings_${DATE_UTC}.parquet" \
    "daily-incremental-staging" "dev,tst" || true
  READINGS_FABRIC="$RESULT_FABRIC"
else
  READINGS_FABRIC="$RESULT_FABRIC"
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] WARNING: ${DAILY_SRC_STAGING} not found; dev/tst get no readings this run." >> "$LOG"
fi

# --- Coris threshold reference tables ----------------------------------------
# Written by 3-export-daily.py with a UTC date stamp. Reference data, so a
# failure here is logged but does not affect delivery_ok: the parquet is the
# delivery that matters and a missing reference table should not read as a
# total delivery failure.
# Threshold areas apply to both platforms: "dev" means Fabric dev and Databricks dev.
TH_AREAS="${THRESHOLD_AREAS},$(sed 's/[^,]*/databricks-&/g' <<< "$THRESHOLD_AREAS")"
for _t in coris_alert_rules coris_alert_sensor_assignments coris_alert_tickets; do
  _src="${DATA_DIR}/${_t}_${DATE_UTC}.csv"
  if [ -f "$_src" ]; then
    upload_file "$_src" \
      "${S3_BUCKET}/reference/${_t}_${DATE_UTC}.csv" \
      "${_t}_${DATE_UTC}.csv" \
      "threshold-${_t}" "$TH_AREAS" || true
  else
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] WARNING: ${_src} not found, skipping." >> "$LOG"
  fi
done

echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] All uploads complete." >> "$LOG"

# --- Delivery status for the dashboard ---------------------------------------
# Written on every run, success or failure. The dashboard mounts DATA_DIR
# read-only and cannot see this log, so this file is the only way delivery
# state reaches it. Absence of this file means the upload never ran.
STATUS_FILE="${DATA_DIR}/delivery_status.json"
_bytes=0
[ -f "$DAILY_SRC" ] && _bytes=$(stat -c%s "$DAILY_SRC")
cat > "${STATUS_FILE}.tmp" << JSONEOF
{
  "run_utc": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "delivery_ok": ${delivery_ok},
  "filename": "sensor_readings_${DATE_UTC}.parquet",
  "source_file": "${DAILY_SRC}",
  "bytes": ${_bytes},
  "s3": "${READINGS_S3}",
  "fabric": {${READINGS_FABRIC}}
}
JSONEOF
mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Wrote ${STATUS_FILE}" >> "$LOG"

# --- Off-box heartbeat -------------------------------------------------------
# Ping only when the delivery actually succeeded. Silence is the alert: if this
# ping stops arriving, healthchecks.io notifies from outside Yale, which still
# works when the VM is unreachable. See /opt/env-sensor-data/.healthcheck
HC_CONF="${DATA_DIR}/.healthcheck"
if [ "$delivery_ok" -eq 1 ] && [ -r "$HC_CONF" ]; then
  # shellcheck disable=SC1090
  . "$HC_CONF"
  if [ -n "${HEALTHCHECK_URL:-}" ]; then
    if curl -fsS -m 15 --retry 3 -o /dev/null "$HEALTHCHECK_URL"; then
      echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Heartbeat sent." >> "$LOG"
    else
      echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] WARNING: heartbeat ping failed." >> "$LOG"
    fi
  fi
elif [ "$delivery_ok" -ne 1 ]; then
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Delivery failed; heartbeat withheld." >> "$LOG"
else
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] WARNING: delivery succeeded but $HC_CONF is missing or unreadable; heartbeat NOT sent." >> "$LOG"
fi
