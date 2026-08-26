#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${TEST_DIR}/.." && pwd)"
WRAPPER="${SKILL_DIR}/scripts/delete_executor_batches.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/req-dispatcher-batch-delete.XXXXXX")"
CONFIG_DIR="${TEST_ROOT}/config"
STATE_ROOT_PATH="${TEST_ROOT}/state"
mkdir -p "${CONFIG_DIR}"

cat >"${CONFIG_DIR}/dispatcher.env" <<EOF
STATE_ROOT=${STATE_ROOT_PATH}
DEFAULT_EXECUTOR_AGENT=req_executor
ROUTING_FILE=
EXECUTOR_SCHEDULER_STATE_FILE=${TEST_ROOT}/executor/scheduler_state.json
WIKI_GITLAB_HOST=gitlab.example.test
WIKI_GITLAB_API_PROTOCOL=https
WIKI_GITLAB_TOKEN=wiki-token
EOF

STATE_ROOT="${STATE_ROOT_PATH}" "${BASH}" -c '
  source "$1"
  ensure_state_dirs
' _ "${SKILL_DIR}/scripts/env_paths.sh"

jq -cn '
  def request($batch_id; $correlation_id; $nonce; $status; $last_error): {
    accepted_at:null,
    attempts:1,
    auto_merge:false,
    batch_id:$batch_id,
    callback_nonce:$nonce,
    correlation_id:$correlation_id,
    created_at:"2026-08-26T12:00:00Z",
    executor_agent:"req_executor",
    force_rerun_pr:false,
    last_attempt_at:"2026-08-26T12:00:00Z",
    last_error:$last_error,
    matched_count:null,
    merge_target_branch:null,
    origin:null,
    payload:("RUN_DRIVEN_ISSUE_BATCH\nbatch_id=" + $batch_id
      + "\nproject=group/project\nexecutor_agent=req_executor\ncallback_nonce=" + $nonce),
    project:"group/project",
    received_at:null,
    request_digest:("d" * 64),
    scheduler_status:null,
    selector:{type:"single",iid:42},
    snapshot_digest:null,
    status:$status,
    target_branch:null,
    updated_at:"2026-08-26T12:00:00Z"
  };
  {
    version:1,
    requests:[
      request("batch-terminal";"reqd-terminal";("a" * 64);
        "permanent_failure";"invalid_executor_acceptance"),
      request("batch-legacy";"reqd-legacy";("b" * 64);
        "queued";"invalid_executor_acceptance"),
      request("batch-active";"reqd-active";("c" * 64);"queued";null)
    ]
  }
' >"${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json"

result="$(
  DISPATCHER_CONFIG_DIR="${CONFIG_DIR}" \
  MESSAGE='/batch-delete batch-terminal batch-legacy batch-missing' \
    "${BASH}" "${WRAPPER}"
)"
if ! jq -e '
  .status == "success"
  and .requested_batch_ids == ["batch-terminal","batch-legacy","batch-missing"]
  and .deleted_batch_ids == ["batch-terminal","batch-legacy"]
  and .not_found_batch_ids == ["batch-missing"]
  and .deleted_count == 2
' <<<"${result}" >/dev/null; then
  echo "batch delete did not report exact durable removals" >&2
  printf '%s\n' "${result}" >&2
  exit 1
fi
if ! jq -e '
  (.requests | length) == 1
  and .requests[0].batch_id == "batch-active"
  and .requests[0].status == "queued"
' "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json" >/dev/null; then
  echo "batch delete did not remove only the requested permanent failures" >&2
  exit 1
fi
if ! jq -e '
  .kind == "executor_batch_delete"
  and .batch_ids == ["batch-terminal","batch-legacy"]
  and (.deleted_at | type == "string" and length > 0)
' "${STATE_ROOT_PATH}/_dispatcher/ledger.jsonl" >/dev/null; then
  echo "batch delete did not append its identifier-only audit event" >&2
  exit 1
fi
if [ -e "${STATE_ROOT_PATH}/_dispatcher/mission_stop_archive" ]; then
  echo "batch delete incorrectly archived the removed private intents" >&2
  exit 1
fi

repeat="$(
  DISPATCHER_CONFIG_DIR="${CONFIG_DIR}" \
  MESSAGE='/batch-delete batch-terminal batch-legacy' \
    "${BASH}" "${WRAPPER}"
)"
if ! jq -e '
  .status == "success"
  and .deleted_batch_ids == []
  and .not_found_batch_ids == ["batch-terminal","batch-legacy"]
  and .deleted_count == 0
' <<<"${repeat}" >/dev/null; then
  echo "batch delete was not idempotent after durable removal" >&2
  printf '%s\n' "${repeat}" >&2
  exit 1
fi
if [ "$(wc -l <"${STATE_ROOT_PATH}/_dispatcher/ledger.jsonl" | tr -d '[:space:]')" -ne 1 ]; then
  echo "idempotent batch delete appended a duplicate audit event" >&2
  exit 1
fi

before_protected="$(jq -cS . "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json")"
protected="$(
  DISPATCHER_CONFIG_DIR="${CONFIG_DIR}" \
  MESSAGE='/batch-delete batch-active' \
    "${BASH}" "${WRAPPER}"
)"
if ! jq -e '
  .status == "failed"
  and .protected_batch_ids == ["batch-active"]
' <<<"${protected}" >/dev/null \
    || [ "$(jq -cS . "${STATE_ROOT_PATH}/_dispatcher/executor_batch_outbox.json")" != "${before_protected}" ]; then
  echo "batch delete did not protect active dispatcher work" >&2
  printf '%s\n' "${protected}" >&2
  exit 1
fi

invalid="$(
  DISPATCHER_CONFIG_DIR="${CONFIG_DIR}" \
  MESSAGE='/batch-delete ../unsafe' \
    "${BASH}" "${WRAPPER}"
)"
if ! jq -e '
  .status == "failed" and (.reason | startswith("invalid batch id:"))
' <<<"${invalid}" >/dev/null; then
  echo "batch delete accepted an unsafe batch identifier" >&2
  exit 1
fi

echo "ok batch delete permanently removes only terminal invalid outbox intents"
