#!/usr/bin/env bash
# Deliver every retryable I1 request present at tick start once. Terminal
# permanent_failure rows remain inspectable but are never selected. One bad
# request must not starve later requests; new concurrent intake is left for its
# targeted drain or the next periodic tick.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=env_paths.sh
source "${SCRIPT_DIR}/env_paths.sh"
# shellcheck source=_executor_batch_outbox_lib.sh
source "${SCRIPT_DIR}/_executor_batch_outbox_lib.sh"
ensure_state_dirs

DRAIN_ONE_SCRIPT="${DRAIN_EXECUTOR_BATCH_OUTBOX_ONCE_SCRIPT:-${SCRIPT_DIR}/drain_executor_batch_outbox.sh}"

snapshot_batch_ids() {
  local outbox_json legacy_queue_json

  exec 9>"${LOCK_FILE}"
  flock 9
  outbox_json="$(load_executor_batch_outbox_locked)"
  outbox_json="$(quarantine_invalid_executor_acceptance_locked "${outbox_json}")"
  outbox_json="$(compact_executor_accepted_outbox_locked "${outbox_json}")"
  outbox_json="$(reconcile_executor_accepted_hot_entries_locked "${outbox_json}")"
  legacy_queue_json="$(load_legacy_executor_queue_locked)"
  if legacy_executor_queue_is_busy "${legacy_queue_json}" >/dev/null; then
    flock -u 9
    exec 9>&-
    return 10
  fi

  jq -r '
    [.requests[] | select(.status == "received") | .batch_id]
    + [.requests[]
        | select(.status == "queued" or .status == "waiting_for_legacy_drain")
        | .batch_id]
    | .[]
  ' <<<"${outbox_json}"
  flock -u 9
  exec 9>&-
}

remaining_request_count() {
  local outbox_json

  exec 9>"${LOCK_FILE}"
  flock 9
  outbox_json="$(load_executor_batch_outbox_locked)"
  outbox_json="$(quarantine_invalid_executor_acceptance_locked "${outbox_json}")"
  outbox_json="$(compact_executor_accepted_outbox_locked "${outbox_json}")"
  outbox_json="$(reconcile_executor_accepted_hot_entries_locked "${outbox_json}")"
  jq -r '[.requests[] | select(
    .status == "received"
    or .status == "queued"
    or .status == "waiting_for_legacy_drain"
  )] | length' <<<"${outbox_json}"
  flock -u 9
  exec 9>&-
}

batch_ids=()
set +e
snapshot_output="$(snapshot_batch_ids)"
snapshot_rc=$?
set -e
if [ "${snapshot_rc}" -eq 0 ]; then
  while IFS= read -r batch_id; do
    [ -n "${batch_id}" ] && batch_ids+=("${batch_id}")
  done <<<"${snapshot_output}"
fi

# A busy legacy FIFO remains the migration gate. Let the single-item drain
# publish waiting_for_legacy_drain on every eligible row and preserve its
# established compact response.
if [ "${snapshot_rc}" -eq 10 ]; then
  "${BASH}" "${DRAIN_ONE_SCRIPT}"
  exit 0
elif [ "${snapshot_rc}" -ne 0 ]; then
  exit "${snapshot_rc}"
fi

# Preserve the established response schema for idle and one-item ticks.
if [ "${#batch_ids[@]}" -eq 0 ]; then
  "${BASH}" "${DRAIN_ONE_SCRIPT}"
  exit 0
elif [ "${#batch_ids[@]}" -eq 1 ]; then
  BATCH_ID="${batch_ids[0]}" "${BASH}" "${DRAIN_ONE_SCRIPT}"
  exit 0
fi

results='[]'
for batch_id in "${batch_ids[@]}"; do
  result="$(BATCH_ID="${batch_id}" "${BASH}" "${DRAIN_ONE_SCRIPT}")"
  if ! result="$(jq -ce 'select(type == "object")' <<<"${result}" 2>/dev/null)"; then
    executor_batch_outbox_die \
      "batch drain returned an invalid result for ${batch_id}" 3
  fi
  results="$(jq -c --argjson result "${result}" '. + [$result]' <<<"${results}")"
done

remaining_count="$(remaining_request_count)"
jq -cn \
  --argjson results "${results}" \
  --argjson remaining_count "${remaining_count}" '
  ($results | map(select(.status == "accepted")) | length) as $accepted_count
  | ($results | map(select(.status == "retryable_failure")) | length)
      as $retryable_failure_count
  | ($results | map(select(.status == "permanent_failure")) | length)
      as $permanent_failure_count
  | ($results | map(select(.status == "waiting_for_legacy_drain")) | length)
      as $waiting_count
  | {
      status:(if $retryable_failure_count == 0
          and $permanent_failure_count == 0
          and $waiting_count == 0
          and $remaining_count == 0
        then "drained" else "partial" end),
      snapshot_count:($results | length),
      attempted_count:($results | length),
      accepted_count:$accepted_count,
      retryable_failure_count:$retryable_failure_count,
      permanent_failure_count:$permanent_failure_count,
      waiting_count:$waiting_count,
      remaining_count:$remaining_count,
      results:$results
    }
  '
