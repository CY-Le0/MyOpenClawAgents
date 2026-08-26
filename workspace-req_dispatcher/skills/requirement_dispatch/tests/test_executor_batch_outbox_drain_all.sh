#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/req-dispatcher-drain-all.XXXXXX")"
STATE_ROOT_PATH="${TEST_ROOT}/state"
CALL_LOG="${TEST_ROOT}/drain.calls"
FAKE_DRAIN="${SCRIPT_DIR}/fixtures/executor_batch_outbox_drain_once.sh"

sha256_text() {
  local output
  if command -v sha256sum >/dev/null 2>&1 \
      && output="$(sha256sum 2>/dev/null)" \
      && [[ "${output}" =~ ^([0-9a-f]{64})[[:space:]]+\*?-$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif command -v shasum >/dev/null 2>&1 \
      && output="$(shasum -a 256 2>/dev/null)" \
      && [[ "${output}" =~ ^([0-9a-f]{64})[[:space:]]+\*?-$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    echo "no valid SHA-256 implementation is available" >&2
    exit 1
  fi
}

enqueue_batch() {
  local batch_id="$1"
  local correlation_id="$2"
  local nonce="$3"
  local payload request_digest

  payload="$(
    BATCH_ID="${batch_id}" \
    CORRELATION_ID="${correlation_id}" \
    PROJECT="group/project" \
    SELECTOR_JSON='{"type":"single","iid":42}' \
    FORCE_RERUN_PR=false \
    EXECUTOR_AGENT=req_executor \
    CALLBACK_NONCE="${nonce}" \
    DISPATCHER_CALLBACK_TARGET="agent:req_dispatcher:main" \
      "${BASH}" "${SKILL_DIR}/scripts/build_executor_batch_payload.sh"
  )"
  request_digest="$(printf '%s' "${payload}" | sha256_text)"

  STATE_ROOT="${STATE_ROOT_PATH}" \
  BATCH_ID="${batch_id}" \
  CORRELATION_ID="${correlation_id}" \
  PROJECT="group/project" \
  SELECTOR_JSON='{"type":"single","iid":42}' \
  FORCE_RERUN_PR=false \
  EXECUTOR_AGENT=req_executor \
  CALLBACK_NONCE="${nonce}" \
  ORIGIN_JSON=null \
  PAYLOAD="${payload}" \
  REQUEST_DIGEST="${request_digest}" \
    "${BASH}" "${SKILL_DIR}/scripts/enqueue_executor_batch_request.sh" >/dev/null
}

enqueue_batch batch-bad reqd-bad \
  aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
enqueue_batch batch-good-1 reqd-good-1 \
  bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
enqueue_batch batch-good-2 reqd-good-2 \
  cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc

result="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  CALL_LOG="${CALL_LOG}" \
  DRAIN_EXECUTOR_BATCH_OUTBOX_ONCE_SCRIPT="${FAKE_DRAIN}" \
    "${BASH}" "${SKILL_DIR}/scripts/drain_all_executor_batch_outbox.sh"
)"

if [ "$(paste -sd, "${CALL_LOG}")" != "batch-bad,batch-good-1,batch-good-2" ]; then
  echo "a failed first batch starved a later queued batch" >&2
  sed -n '1,20p' "${CALL_LOG}" >&2
  exit 1
fi
if ! jq -e '
  .status == "partial"
  and .snapshot_count == 3
  and .attempted_count == 3
  and .accepted_count == 2
  and .retryable_failure_count == 0
  and .permanent_failure_count == 1
  and .waiting_count == 0
  and .remaining_count == 0
  and [.results[].batch_id] == ["batch-bad","batch-good-1","batch-good-2"]
' <<<"${result}" >/dev/null; then
  echo "bulk drain did not report every tick-start request" >&2
  printf '%s\n' "${result}" >&2
  exit 1
fi
if ! jq -e '
  (.requests | length) == 1
  and .requests[0].batch_id == "batch-bad"
  and .requests[0].status == "permanent_failure"
' "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json" >/dev/null; then
  echo "bulk drain did not leave only the terminal invalid request quarantined" >&2
  exit 1
fi

# A later tick has no deliverable request and must not invoke batch-bad again.
single_result="$(
  STATE_ROOT="${STATE_ROOT_PATH}" \
  CALL_LOG="${CALL_LOG}" \
  DRAIN_EXECUTOR_BATCH_OUTBOX_ONCE_SCRIPT="${FAKE_DRAIN}" \
    "${BASH}" "${SKILL_DIR}/scripts/drain_all_executor_batch_outbox.sh"
)"
if ! jq -e '
  .status == "idle"
  and .batch_id == null
  and .queued_count == 0
' <<<"${single_result}" >/dev/null; then
  echo "later bulk drain did not ignore the permanent failure" >&2
  printf '%s\n' "${single_result}" >&2
  exit 1
fi
if [ "$(paste -sd, "${CALL_LOG}")" != "batch-bad,batch-good-1,batch-good-2" ]; then
  echo "later bulk drain retried the permanent invalid acceptance" >&2
  exit 1
fi

ALL_GOOD_STATE_ROOT="${TEST_ROOT}/all-good-state"
ALL_GOOD_CALL_LOG="${TEST_ROOT}/all-good.calls"
STATE_ROOT_PATH="${ALL_GOOD_STATE_ROOT}"
enqueue_batch batch-good-3 reqd-good-3 \
  dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
enqueue_batch batch-good-4 reqd-good-4 \
  eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
all_good_result="$(
  STATE_ROOT="${ALL_GOOD_STATE_ROOT}" \
  CALL_LOG="${ALL_GOOD_CALL_LOG}" \
  DRAIN_EXECUTOR_BATCH_OUTBOX_ONCE_SCRIPT="${FAKE_DRAIN}" \
    "${BASH}" "${SKILL_DIR}/scripts/drain_all_executor_batch_outbox.sh"
)"
if ! jq -e '
  .status == "drained"
  and .snapshot_count == 2
  and .attempted_count == 2
  and .accepted_count == 2
  and .retryable_failure_count == 0
  and .permanent_failure_count == 0
  and .remaining_count == 0
' <<<"${all_good_result}" >/dev/null; then
  echo "successful bulk drain did not report an empty outbox" >&2
  printf '%s\n' "${all_good_result}" >&2
  exit 1
fi

echo "ok executor batch tick attempts every queued batch once without head-of-line starvation"
