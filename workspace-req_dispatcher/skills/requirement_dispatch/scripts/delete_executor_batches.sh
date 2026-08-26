#!/usr/bin/env bash
# Permanently remove exact terminal-invalid batch intents from the dispatcher
# hot outbox. This does not stop executor work; active/accepted batches require
# the repository-wide /mission-stop path.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

batch_delete_failure() {
  jq -cn --arg reason "$1" '{status:"failed",reason:$reason}'
  exit 0
}

if [ "$#" -ne 0 ]; then
  batch_delete_failure \
    "usage: /batch-delete <batch-id> [<batch-id> ...]"
fi

COMMAND_TEXT="${MESSAGE:-}"
[ -n "${COMMAND_TEXT}" ] || COMMAND_TEXT="$(cat)"
if [[ "${COMMAND_TEXT}" == *$'\n'* ]] \
    || [[ "${COMMAND_TEXT}" == *$'\r'* ]] \
    || ! [[ "${COMMAND_TEXT}" =~ ^/batch-delete[[:blank:]]+([^[:blank:]]+([[:blank:]]+[^[:blank:]]+)*)[[:blank:]]*$ ]]; then
  batch_delete_failure \
    "usage: /batch-delete <batch-id> [<batch-id> ...]"
fi

read -r -a raw_batch_ids <<<"${BASH_REMATCH[1]}"
requested_batch_ids='[]'
for batch_id in "${raw_batch_ids[@]}"; do
  if ! [[ "${batch_id}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
    batch_delete_failure "invalid batch id: ${batch_id}"
  fi
  requested_batch_ids="$(jq -c --arg batch_id "${batch_id}" '
    if index($batch_id) == null then . + [$batch_id] else . end
  ' <<<"${requested_batch_ids}")"
done

# shellcheck source=source_dispatcher_env.sh
source "${SCRIPT_DIR}/source_dispatcher_env.sh" \
  || batch_delete_failure "dispatcher configuration is invalid"
# shellcheck source=env_paths.sh
source "${SCRIPT_DIR}/env_paths.sh"
# shellcheck source=_executor_batch_outbox_lib.sh
source "${SCRIPT_DIR}/_executor_batch_outbox_lib.sh"
ensure_state_dirs

deleted_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
exec {delete_lock_fd}>"${LOCK_FILE}"
flock -x "${delete_lock_fd}"

outbox_json="$(load_executor_batch_outbox_locked)" \
  || batch_delete_failure "dispatcher batch outbox is invalid"
outbox_json="$(quarantine_invalid_executor_acceptance_locked "${outbox_json}")"
mirror_json="$(jq -ce '
  if type == "object" and (.batches | type == "object")
  then . else error("invalid mirror") end
' "${EXECUTOR_BATCH_MIRROR_FILE}" 2>/dev/null)" \
  || batch_delete_failure "dispatcher batch mirror is invalid"

cold_accepted_batch_ids='[]'
for batch_id in "${raw_batch_ids[@]}"; do
  cold_entry="$(load_executor_accepted_intent_by_batch_id_locked "${batch_id}")"
  if [ "${cold_entry}" != null ]; then
    cold_accepted_batch_ids="$(jq -c --arg batch_id "${batch_id}" '
      if index($batch_id) == null then . + [$batch_id] else . end
    ' <<<"${cold_accepted_batch_ids}")"
  fi
done

protected_batch_ids="$(jq -cn \
  --argjson requested "${requested_batch_ids}" \
  --argjson outbox "${outbox_json}" \
  --argjson mirror "${mirror_json}" \
  --argjson cold "${cold_accepted_batch_ids}" '
  [$requested[] as $batch_id
    | select(
        ([$outbox.requests[]
          | select(.batch_id == $batch_id and .status != "permanent_failure")]
          | length) > 0
        or ($mirror.batches | has($batch_id))
        or (($cold | index($batch_id)) != null)
      )
    | $batch_id]
  | unique
')"
if [ "$(jq -r 'length' <<<"${protected_batch_ids}")" -gt 0 ]; then
  flock -u "${delete_lock_fd}"
  exec {delete_lock_fd}>&-
  jq -cnS --arg reason \
    "only permanent_failure outbox batches can be deleted; use /mission-stop for active or accepted work" \
    --argjson protected_batch_ids "${protected_batch_ids}" '{
      status:"failed",
      reason:$reason,
      protected_batch_ids:$protected_batch_ids
    }'
  exit 0
fi

deleted_batch_ids="$(jq -cn \
  --argjson requested "${requested_batch_ids}" \
  --argjson outbox "${outbox_json}" '
  [$requested[] as $batch_id
    | $outbox.requests[]
    | select(.batch_id == $batch_id and .status == "permanent_failure")
    | .batch_id]
')"
not_found_batch_ids="$(jq -cn \
  --argjson requested "${requested_batch_ids}" \
  --argjson deleted "${deleted_batch_ids}" '
  [$requested[] as $batch_id
    | select(($deleted | index($batch_id)) == null)
    | $batch_id]
')"

if [ "$(jq -r 'length' <<<"${deleted_batch_ids}")" -gt 0 ]; then
  next_outbox="$(jq -c --argjson deleted "${deleted_batch_ids}" '
    .requests |= map(. as $request
      | select(($deleted | index($request.batch_id)) == null))
  ' <<<"${outbox_json}")"
  publish_executor_batch_outbox_locked "${next_outbox}"
  jq -cnS \
    --arg kind "executor_batch_delete" \
    --arg deleted_at "${deleted_at}" \
    --argjson batch_ids "${deleted_batch_ids}" '{
      kind:$kind,
      batch_ids:$batch_ids,
      deleted_at:$deleted_at
    }' >>"${LEDGER_FILE}"
fi

flock -u "${delete_lock_fd}"
exec {delete_lock_fd}>&-

jq -cnS \
  --argjson requested_batch_ids "${requested_batch_ids}" \
  --argjson deleted_batch_ids "${deleted_batch_ids}" \
  --argjson not_found_batch_ids "${not_found_batch_ids}" \
  --argjson deleted_count "$(jq -r 'length' <<<"${deleted_batch_ids}")" '{
    status:"success",
    requested_batch_ids:$requested_batch_ids,
    deleted_batch_ids:$deleted_batch_ids,
    not_found_batch_ids:$not_found_batch_ids,
    deleted_count:$deleted_count
  }'
