#!/usr/bin/env bash
set -euo pipefail
export OPENCLAW_AGENT_HELP_OVERRIDE=$'Options:\n  --session-key <key>\n  --session-id <id>\n  --message-file <path>'
export RUN_AGENT_TURN_STRICT_JSON_RECEIPT=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/req-dispatcher-nonce-digest.XXXXXX")"
STATE_ROOT_PATH="${TEST_ROOT}/state"
FAKE_OPENCLAW="${TEST_ROOT}/openclaw"
CALL_LOG="${TEST_ROOT}/openclaw.calls"
CALLBACK_NONCE='0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'

cat >"${FAKE_OPENCLAW}" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail

[ "${1:-}" = agent ] || exit 90
shift
message_file=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --agent|--session-key|--timeout) shift 2 ;;
    --message-file) message_file="${2:-}"; shift 2 ;;
    *) exit 91 ;;
  esac
done
[ "${message_file}" = /dev/stdin ] || exit 92
message="$(cat)"
printf '%s\n' call >>"${CALL_LOG}"
batch_id="$(awk -F= '$1 == "batch_id" {print $2; exit}' <<<"${message}")"
jq -nc --arg batch_id "${batch_id}" '{
  status:"success",
  batch_id:$batch_id,
  matched_count:1,
  snapshot_digest:"not-a-sha256-digest",
  scheduler_status:"completed"
}'
FAKE
chmod +x "${FAKE_OPENCLAW}"

STATE_ROOT="${STATE_ROOT_PATH}" "${BASH}" -c '
  source "$1"
  ensure_state_dirs
' _ "${SKILL_DIR}/scripts/env_paths.sh"

payload="$(printf '%s\n' \
  'RUN_DRIVEN_ISSUE_BATCH' \
  'batch_id=digest-contract' \
  'project=group/project' \
  'selector_type=single' \
  'iid=1' \
  'force_rerun_pr=false' \
  'executor_agent=req_executor' \
  "callback_nonce=${CALLBACK_NONCE}")"
jq -cn \
  --arg payload "${payload}" \
  --arg callback_nonce "${CALLBACK_NONCE}" '{
  version:1,
  requests:[{
    batch_id:"digest-contract",
    correlation_id:"reqd-digest-contract",
    project:"group/project",
    selector:{type:"single",iid:1},
    force_rerun_pr:false,
    target_branch:null,
    executor_agent:"req_executor",
    callback_nonce:$callback_nonce,
    origin:null,
    payload:$payload,
    request_digest:("a" * 64),
    status:"queued",
    attempts:0,
    last_attempt_at:null,
    last_error:null,
    matched_count:null,
    snapshot_digest:null,
    scheduler_status:null,
    created_at:"2026-07-12T00:00:00Z",
    updated_at:"2026-07-12T00:00:00Z",
    received_at:null,
    accepted_at:null
  }]
}' >"${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json"

result="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  OPENCLAW_BIN="${FAKE_OPENCLAW}" \
  CALL_LOG="${CALL_LOG}" \
  EXECUTOR_AGENT_TIMEOUT_SECONDS=60 \
    "${BASH}" "${SKILL_DIR}/scripts/drain_executor_batch_outbox.sh"
)"

if ! jq -e '
  .status == "permanent_failure"
  and .batch_id == "digest-contract"
  and .reason == "invalid_executor_acceptance"
' <<<"${result}" >/dev/null; then
  echo "nonce_v1 accepted a snapshot digest that was not 64 lowercase hexadecimal characters" >&2
  printf '%s\n' "${result}" >&2
  exit 1
fi

if ! jq -e '
  .requests == [(.requests[0])]
  and .requests[0].batch_id == "digest-contract"
  and .requests[0].status == "permanent_failure"
  and .requests[0].last_error == "invalid_executor_acceptance"
' "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json" >/dev/null; then
  echo "rejected nonce_v1 acceptance did not become a terminal hot-state failure" >&2
  exit 1
fi

targeted_repeat="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  BATCH_ID="digest-contract" \
  OPENCLAW_BIN="${FAKE_OPENCLAW}" \
  CALL_LOG="${CALL_LOG}" \
  EXECUTOR_AGENT_TIMEOUT_SECONDS=60 \
    "${BASH}" "${SKILL_DIR}/scripts/drain_executor_batch_outbox.sh"
)"
if ! jq -e '
  .status == "permanent_failure"
  and .batch_id == "digest-contract"
  and .reason == "invalid_executor_acceptance"
' <<<"${targeted_repeat}" >/dev/null; then
  echo "targeted drain did not preserve the terminal invalid acceptance" >&2
  printf '%s\n' "${targeted_repeat}" >&2
  exit 1
fi

tick_repeat="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  OPENCLAW_BIN="${FAKE_OPENCLAW}" \
  CALL_LOG="${CALL_LOG}" \
  EXECUTOR_AGENT_TIMEOUT_SECONDS=60 \
    "${BASH}" "${SKILL_DIR}/scripts/drain_all_executor_batch_outbox.sh"
)"
if ! jq -e '.status == "idle" and .queued_count == 0' \
    <<<"${tick_repeat}" >/dev/null \
    || [ "$(wc -l <"${CALL_LOG}" | tr -d '[:space:]')" -ne 1 ]; then
  echo "periodic drain retried a permanent invalid executor acceptance" >&2
  printf '%s\n' "${tick_repeat}" >&2
  exit 1
fi

receipt_before="$(jq -cS . "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json")"
set +e
STATE_ROOT="${STATE_ROOT_PATH}" \
BATCH_ID="digest-contract" \
EXECUTOR_AGENT="req_executor" \
MATCHED_COUNT=1 \
SNAPSHOT_DIGEST="not-a-sha256-digest" \
SCHEDULER_STATUS="completed" \
  "${BASH}" "${SKILL_DIR}/scripts/record_executor_batch_receipt.sh" \
  >"${TEST_ROOT}/direct-receipt.out" 2>"${TEST_ROOT}/direct-receipt.err"
direct_receipt_rc=$?
set -e
if [ "${direct_receipt_rc}" -eq 0 ] \
  || [ "$(jq -cS . "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json")" != "${receipt_before}" ]; then
  echo "direct nonce_v1 receipt wrote an invalid snapshot digest into hot state" >&2
  exit 1
fi

if ! STATE_ROOT="${STATE_ROOT_PATH}" "${BASH}" -c '
  source "$1"
  source "$2"
  ensure_state_dirs
  exec 9>"${LOCK_FILE}"
  flock 9
  load_executor_batch_outbox_locked >/dev/null
' _ "${SKILL_DIR}/scripts/env_paths.sh" \
  "${SKILL_DIR}/scripts/_executor_batch_outbox_lib.sh"; then
  echo "rejected direct nonce_v1 receipt left hot state unloadable" >&2
  exit 1
fi

valid_snapshot_digest='eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
callback_envelope="$(jq -cn \
  --arg callback_nonce "${CALLBACK_NONCE}" \
  --arg snapshot_digest "${valid_snapshot_digest}" '{
  batch_acceptance:{
    status:"success",
    batch_id:"digest-contract",
    matched_count:1,
    snapshot_digest:$snapshot_digest,
    scheduler_status:"completed"
  },
  callback_nonce:$callback_nonce,
  executor_agent:"req_executor",
  worker_result_json:{
    event_id:"digest-contract:snapshot-0:terminal-1",
    batch_id:"digest-contract",
    snapshot_index:0,
    project:"group/project",
    iid:1,
    status:"done",
    mr_url:null,
    reason:null
  }
}')"
callback_recovery="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  CALLBACK_ENVELOPE_JSON="${callback_envelope}" \
  OPENCLAW_BIN="${FAKE_OPENCLAW}" \
  CALL_LOG="${CALL_LOG}" \
  EXECUTOR_AGENT_TIMEOUT_SECONDS=60 \
    "${BASH}" "${SKILL_DIR}/scripts/recover_executor_batch_callback_acceptance.sh"
)"
if ! jq -e '
  .status == "recovered" and .batch_id == "digest-contract"
' <<<"${callback_recovery}" >/dev/null \
    || [ "$(wc -l <"${CALL_LOG}" | tr -d '[:space:]')" -ne 1 ]; then
  echo "a late authenticated callback did not repair the terminal row without resubmission" >&2
  printf '%s\n' "${callback_recovery}" >&2
  exit 1
fi
recovered="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  BATCH_ID="digest-contract" \
  OPENCLAW_BIN="${TEST_ROOT}/must-not-run-openclaw" \
    "${BASH}" "${SKILL_DIR}/scripts/drain_executor_batch_outbox.sh"
)"
if ! jq -e --arg digest "${valid_snapshot_digest}" '
  .status == "accepted"
  and .batch_id == "digest-contract"
  and .snapshot_digest == $digest
  and .record_status == "duplicate"
' <<<"${recovered}" >/dev/null; then
  echo "recovered terminal acceptance was not durable" >&2
  printf '%s\n' "${recovered}" >&2
  exit 1
fi

echo "ok nonce_v1 executor acceptance requires a lowercase SHA-256 snapshot digest"
