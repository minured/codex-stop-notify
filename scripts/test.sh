#!/usr/bin/env bash
# 本地离线测试脚本。
# 只使用临时 CODEX_HOME，不读取真实 Simple GET URL，不发送真实通知。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_PATH="${REPO_ROOT}/bin/codex-notify-simple-get.sh"
TEST_HOME="${TMPDIR:-/tmp}/codex-notify-test-home.$$"
TEST_LOG="${TMPDIR:-/tmp}/codex-notify-test-events.$$.jsonl"
TEST_DEDUPE="${TMPDIR:-/tmp}/codex-notify-test-dedupe.$$.json"
TEST_RATE="${TMPDIR:-/tmp}/codex-notify-test-rate.$$.json"

cleanup() {
  rm -rf "$TEST_HOME" "$TEST_LOG" "$TEST_DEDUPE" "$TEST_RATE"
}
trap cleanup EXIT

"${REPO_ROOT}/scripts/public-safety-scan.sh"

bash -n "$SCRIPT_PATH"
python3 - "$SCRIPT_PATH" <<'PYCOMPILE'
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
start = end = None
for index, line in enumerate(lines):
    if "<<'PY'" in line:
        start = index + 1
        break
for index in range(len(lines) - 1, -1, -1):
    if lines[index] == "PY":
        end = index
        break
assert start is not None and end is not None and start < end
compile(chr(10).join(lines[start:end]), "<embedded-python>", "exec")
print("compile=ok")
PYCOMPILE

mkdir -p "$TEST_HOME/sessions/2026/05/28" "$TEST_HOME/memories"
cat > "$TEST_HOME/sessions/2026/05/28/rollout-child.jsonl" <<'JSONL'
{"timestamp":"2026-05-28T00:00:00Z","type":"session_meta","payload":{"id":"child-session","thread_source":"subagent","agent_nickname":"Newton","agent_role":"worker","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent-session"}}}}}
{"timestamp":"2026-05-28T00:00:01Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-subagent","last_agent_message":"sub done"}}
JSONL
cat > "$TEST_HOME/sessions/2026/05/28/rollout-normal.jsonl" <<'JSONL'
{"timestamp":"2026-05-28T00:00:00Z","type":"session_meta","payload":{"id":"normal-session","thread_source":"user","source":"vscode"}}
{"timestamp":"2026-05-28T00:00:01Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-normal","last_agent_message":"normal done"}}
JSONL

run_hook() {
  printf '%s' "$1" | \
    CODEX_HOME="$TEST_HOME" \
    CODEX_NOTIFY_ENV=/tmp/codex-notify-test-no-env \
    CODEX_NOTIFY_LOG_FILE="$TEST_LOG" \
    CODEX_NOTIFY_DEDUPE_FILE="$TEST_DEDUPE" \
    CODEX_NOTIFY_RATE_STATE_FILE="$TEST_RATE" \
    CODEX_NOTIFY_SIMPLE_GET_URL= \
    "$SCRIPT_PATH"
}

run_hook '{"hook_event_name":"Stop","session_id":"memory-session","turn_id":"turn-memory","cwd":"'"$TEST_HOME"'/memories","model":"gpt-test","permission_mode":"default","transcript_path":"/tmp/none","stop_hook_active":false,"last_assistant_message":"内部 memory 不应发送"}'
run_hook '{"hook_event_name":"Stop","session_id":"parent-session","turn_id":"turn-subagent","cwd":"/tmp/work","stop_hook_active":false,"last_assistant_message":"子 agent 不应发送"}'
run_hook '{"hook_event_name":"Stop","session_id":"title-session","turn_id":"turn-title","cwd":"/tmp/work","stop_hook_active":false,"last_assistant_message":"{\"title\":\"测试标题\"}"}'
run_hook '{"hook_event_name":"Stop","session_id":"normal-session","turn_id":"turn-normal","cwd":"/tmp/work","transcript_path":"'"$TEST_HOME"'/sessions/2026/05/28/rollout-normal.jsonl","stop_hook_active":false,"last_assistant_message":"正常回答应走发送逻辑"}'

python3 - "$TEST_LOG" <<'PYTEST'
import json
import pathlib
import sys
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines()]
reasons = [row.get("reason") for row in rows]
expected = [
    "internal_memory_turn",
    "subagent_turn",
    "title_generation_message",
    "missing_simple_get_url",
]
assert reasons == expected, reasons
first = rows[0]
assert first.get("cwd", "").endswith("/memories"), first
assert first.get("model") == "gpt-test", first
assert first.get("permission_mode") == "default", first
assert first.get("transcript_path") == "/tmp/none", first
print("test_reasons=" + ",".join(reasons))
print("log_fields=ok")
PYTEST
