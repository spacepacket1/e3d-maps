#!/usr/bin/env bash
set -euo pipefail

LOG_DIR="/Users/mini/e3d-maps/deploy/logs"
RUN_DIR="/Users/mini/e3d-maps/deploy/run"
mkdir -p "$LOG_DIR" "$RUN_DIR"

QWEN_HEALTH_URL="${QWEN_HEALTH_URL:-http://127.0.0.1:5050/health}"
WINDOW_STATE="$RUN_DIR/qwen_adapter_window.state"
NODE_BIN="${NODE_BIN:-/usr/local/bin/node}"

SCOUT_ADAPTER_PATH="${SCOUT_ADAPTER_PATH:-/Users/mini/clawd/e3d/adapters_scout_v1}"
HARVEST_ADAPTER_PATH="${HARVEST_ADAPTER_PATH:-/Users/mini/clawd/e3d/adapters_harvest_v1}"
MAPS_ADAPTER_PATH="${MAPS_ADAPTER_PATH:-/Users/mini/clawd/e3d/adapters_maps_v1}"
STORY_ADAPTER_PATH="${STORY_ADAPTER_PATH:-/Users/mini/clawd/e3d/adapters_story_v1}"
CORP_REPO_PATH="${CORP_REPO_PATH:-/Users/mini/e3d-corp}"

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"
}

wait_for_qwen() {
  local deadline=$(( $(date +%s) + 300 ))
  while (( $(date +%s) < deadline )); do
    if curl -sS --max-time 30 "$QWEN_HEALTH_URL" >/dev/null 2>&1; then
      return 0
    fi
    sleep 10
  done
  log "WARNING: Qwen health check did not return before deadline; continuing anyway."
}

mark_key() {
  local phase="$1"
  date '+%Y%m%d%H'"-$phase"
}

# Finer-grained than mark_key's hourly bucket - for a check cheap enough to
# run every loop tick (corp-fitsignal: near-instant when there's nothing new
# to promote), so it doesn't need a whole dedicated window to get a
# meaningfully faster cadence than once/hour.
mark_key_bucket() {
  local phase="$1" bucket_minutes="$2"
  local now_min bucket
  now_min=$((10#$(date '+%M')))
  bucket=$(( now_min / bucket_minutes ))
  date '+%Y%m%d%H'"-$phase-b$bucket"
}

already_ran() {
  local key="$1"
  [[ -f "$WINDOW_STATE" ]] && grep -qx "$key" "$WINDOW_STATE"
}

record_ran() {
  local key="$1"
  printf '%s\n' "$key" >> "$WINDOW_STATE"
  tail -n 96 "$WINDOW_STATE" > "$WINDOW_STATE.tmp"
  mv "$WINDOW_STATE.tmp" "$WINDOW_STATE"
}

run_trading_window() {
  local key
  key="$(mark_key trading)"
  if already_ran "$key"; then
    return 0
  fi
  log "window trading start: scout adapter then harvest adapter"
  wait_for_qwen
  (
    cd /Users/mini/e3d-agent-trading-floor
    export LLM_BASE_URL="${LLM_BASE_URL:-http://127.0.0.1:5050}"
    export LLM_MODEL="${LLM_MODEL:-mlx-community/Qwen2.5-7B-Instruct-4bit}"
    export LLM_TOOL_USE_OVERRIDE="${LLM_TOOL_USE_OVERRIDE:-0}"
    export SCOUT_ADAPTER_PATH
    export HARVEST_ADAPTER_PATH
    "$NODE_BIN" pipeline.js --once
  )
  record_ran "$key"
  log "window trading end"
}

run_maps_window() {
  local key
  key="$(mark_key maps)"
  if already_ran "$key"; then
    return 0
  fi
  log "window maps start: maps adapter"
  wait_for_qwen
  (
    cd /Users/mini/e3d-maps
    set -a
    [[ -f deploy/ai.e3d.maps-runner.env ]] && source deploy/ai.e3d.maps-runner.env
    set +a
    export MAPS_ADAPTER_PATH
    export MAPS_ADAPTER_NAME="${MAPS_ADAPTER_NAME:-maps-v0.1}"
    /opt/homebrew/bin/python3 -m agents.scheduler --once
  )
  record_ran "$key"
  log "window maps end"
}

run_story_window() {
  local key
  key="$(mark_key story)"
  if already_ran "$key"; then
    return 0
  fi
  log "window story start: story adapter"
  wait_for_qwen
  (
    cd /Users/mini/e3d/buildDB
    set -a
    [[ -f .env ]] && source .env
    set +a
    export LLM_PROVIDER=local
    export LOCAL_MODEL_URL="${LOCAL_MODEL_URL:-http://127.0.0.1:5050}"
    export STORY_ADAPTER_PATH
    # The window is ~24 min and enrichment takes ~15-20s/story, so 5 stories used
    # under 10% of it (utilization measured from llm_server.err.log). Fresh stories
    # were already current; the extra throughput burns down the ~427k-story backlog,
    # highest-score first. Override via env if the ClickHouse mutations pile up.
    export STORY_ENRICH_LIMIT="${STORY_ENRICH_LIMIT:-15}"
    export INTER_STORY_DELAY_MS="${INTER_STORY_DELAY_MS:-2000}"
    "$NODE_BIN" storyEnrichAI.js --limit "$STORY_ENRICH_LIMIT"
  )
  record_ran "$key"
  log "window story end"
}

# e3d-corp's daily discovery pass (opportunity.prospect over its configured
# research topics) - needs a real uninterrupted slot (observed ~20-25 min),
# so it gets a dedicated once/day window like trading, pre-empting maps for
# that one hour rather than competing with it.
run_corp_discovery_window() {
  local key
  key="$(mark_key corp-discovery)"
  if already_ran "$key"; then
    return 0
  fi
  log "window corp-discovery start: e3d-corp futco discovery pass"
  wait_for_qwen
  (
    cd "$CORP_REPO_PATH"
    set -a
    source .e3d-corp/instance/futco/futco.env
    set +a
    "$NODE_BIN" bin/e3d-corp run --instance futco
  )
  record_ran "$key"
  log "window corp-discovery end"
}

# Deliberately NOT one of the exclusive windows above - this is cheap enough
# to check every loop tick (it only reads the local event log; it makes an
# actual Jev/LLM call only when there's a genuine new strong-fit oppscan
# report to promote, which is rare at current lead volume). Checking every
# ~15 min instead of waiting for a dedicated hourly slot gets real leads
# into the Opportunity backlog faster, at effectively no added cost on the
# far more common tick where there's nothing to do.
run_corp_fitsignal_window() {
  local key
  key="$(mark_key_bucket corp-fitsignal 15)"
  if already_ran "$key"; then
    return 0
  fi
  # Only logged when it actually runs (past the already_ran check), not on
  # every idle tick - this fires every ~60s, so logging unconditionally
  # would flood the shared log with a line a second forever.
  log "window corp-fitsignal start"
  (
    cd "$CORP_REPO_PATH"
    set -a
    source .e3d-corp/instance/futco/futco.env
    set +a
    "$NODE_BIN" ops/reports/promoteOppscanFitSignals.js --instance futco
  )
  record_ran "$key"
  log "window corp-fitsignal end"
}

log "qwen adapter window runner started"

while true; do
  run_corp_fitsignal_window || log "ERROR: corp fitsignal window failed"

  minute="$(date '+%M')"
  minute=$((10#$minute))

  hour="$(date '+%H')"
  hour=$((10#$hour))
  # Swing-hold desk: trade at most 4x/day (00, 06, 12, 18), not every hour.
  if (( minute < 16 )) && (( hour % 6 == 0 )); then
    run_trading_window || log "ERROR: trading window failed"
    sleep 60
  elif (( hour == 7 )) && (( minute < 34 )); then
    run_corp_discovery_window || log "ERROR: corp discovery window failed"
    sleep 60
  elif (( minute < 34 )); then
    run_maps_window || log "ERROR: maps window failed"
    sleep 60
  elif (( minute < 58 )); then
    run_story_window || log "ERROR: story window failed"
    sleep 60
  else
    log "buffer window"
    sleep 60
  fi
done
