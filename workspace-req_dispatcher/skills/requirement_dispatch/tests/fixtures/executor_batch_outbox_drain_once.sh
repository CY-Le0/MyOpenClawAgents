#!/usr/bin/env bash
set -euo pipefail

: "${BATCH_ID:?BATCH_ID required}"
: "${CALL_LOG:?CALL_LOG required}"
: "${STATE_ROOT:?STATE_ROOT required}"

printf '%s\n' "${BATCH_ID}" >>"${CALL_LOG}"

if [ "${BATCH_ID}" = batch-bad ]; then
  jq -cn --arg batch_id "${BATCH_ID}" '{
    status:"retryable_failure",
    batch_id:$batch_id,
    correlation_id:"reqd-bad",
    reason:"invalid_executor_acceptance",
    attempts:342
  }'
  exit 0
fi

candidate="$(mktemp "${STATE_ROOT}/_dispatcher/.test-outbox.XXXXXX")"
jq -c --arg batch_id "${BATCH_ID}" \
  '.requests |= map(select(.batch_id != $batch_id))' \
  "${STATE_ROOT}/_dispatcher/executor_batch_outbox.json" >"${candidate}"
mv "${candidate}" "${STATE_ROOT}/_dispatcher/executor_batch_outbox.json"
jq -cn --arg batch_id "${BATCH_ID}" '{
  status:"accepted",
  batch_id:$batch_id,
  correlation_id:("reqd-" + $batch_id),
  matched_count:1,
  snapshot_digest:"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
  scheduler_status:"queued",
  record_status:"accepted"
}'
