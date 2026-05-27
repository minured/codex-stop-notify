#!/usr/bin/env bash
# Codex Stop Hook 通知适配器。
# 只处理官方 Stop 事件：过滤标题/子 agent/内部 memory 任务后，截取 last_assistant_message 前 N 个字并经 Simple GET 发送。
# 不输出 stdout，避免破坏 Stop Hook 的 JSON 输出协议；失败不影响 Codex。

set -euo pipefail

ENV_FILE="${CODEX_NOTIFY_ENV:-$HOME/.codex/codex-notify.env}"
if [[ -f "$ENV_FILE" ]]; then
  # 配置文件只放本机私密通知 URL、host 标签、限频等，不写入 git。
  # 使用 set -a 自动导出变量，确保内嵌 Python 能通过 os.environ 读取。
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

PAYLOAD_FILE="$(mktemp "${TMPDIR:-/tmp}/codex-stop-hook.XXXXXX")"
trap 'rm -f "$PAYLOAD_FILE"' EXIT
cat > "$PAYLOAD_FILE"

python3 - "$PAYLOAD_FILE" <<'PY' >/dev/null 2>&1 || true
"""
Codex Stop Hook -> Simple GET 通知。

过滤策略：
- 只接受 hook_event_name == Stop。
- last_assistant_message 必须非空。
- 对标题生成使用 JSON 结构判断，而不是字符串/正则：仅当消息是合法 JSON 对象且 key 只有 title 时跳过。
- stop_hook_active=true 时跳过，避免 Stop Hook 续跑场景里的草稿/中间态通知。
- 通过 transcript 的 session_meta / task_complete 结构化识别子 agent Stop，跳过子 agent 完成通知。
- cwd 位于 $CODEX_HOME/memories 时跳过，避免 Codex Desktop 内部 memory/summary 任务误报完成。
- session_id + turn_id 本地去重，避免同一轮重复通知。
- 默认截取前 40 个字符作为消息内容，可用 CODEX_NOTIFY_CONTENT_MAX_CHARS 覆盖。
"""
from __future__ import annotations

import json
import os
import pathlib
import socket
import sys
import time
import urllib.parse
import urllib.request
from typing import Any

payload_path = pathlib.Path(sys.argv[1])
CODEX_HOME = pathlib.Path(os.environ.get("CODEX_HOME") or pathlib.Path.home() / ".codex")
LOG_FILE = pathlib.Path(os.environ.get("CODEX_NOTIFY_LOG_FILE") or CODEX_HOME / "codex-stop-notify-events.jsonl")
DEDUPE_FILE = pathlib.Path(os.environ.get("CODEX_NOTIFY_DEDUPE_FILE") or CODEX_HOME / "codex-stop-notify-dedupe.json")
RATE_FILE = pathlib.Path(os.environ.get("CODEX_NOTIFY_RATE_STATE_FILE") or CODEX_HOME / "codex-stop-notify-last-sent.json")
SESSIONS_DIR = CODEX_HOME / "sessions"

# 子 agent transcript 扫描上限：默认只看最近 800 个 session 文件，避免 Stop Hook 被历史超大日志拖慢。
SUBAGENT_SCAN_MAX_FILES = int(os.environ.get("CODEX_NOTIFY_SUBAGENT_SCAN_MAX_FILES", "800") or "800")


def clean(value: Any) -> str:
    return " ".join(str(value or "").split())


def log_event(action: str, reason: str, payload: dict[str, Any] | None = None, **extra: Any) -> None:
    try:
        LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
        item = {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "action": action,
            "reason": reason,
            "host": os.environ.get("CODEX_NOTIFY_HOST_LABEL") or socket.gethostname(),
            "event_type": (payload or {}).get("hook_event_name") or (payload or {}).get("type") or "",
            "session_id": clean((payload or {}).get("session_id")),
            "turn_id": clean((payload or {}).get("turn_id")),
            "stop_hook_active": (payload or {}).get("stop_hook_active"),
            "cwd": clean((payload or {}).get("cwd")),
            "transcript_path": clean((payload or {}).get("transcript_path")),
            "model": clean((payload or {}).get("model")),
            "permission_mode": clean((payload or {}).get("permission_mode")),
        }
        item.update(extra)
        with LOG_FILE.open("a", encoding="utf-8") as f:
            f.write(json.dumps(item, ensure_ascii=False, sort_keys=True) + "\n")
    except Exception:
        pass


def load_payload() -> dict[str, Any] | None:
    try:
        raw = payload_path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        log_event("skip", "payload_read_failed")
        return None
    if not raw.strip():
        log_event("skip", "empty_payload")
        return None
    try:
        data = json.loads(raw)
    except Exception:
        log_event("skip", "invalid_json_payload")
        return None
    if not isinstance(data, dict):
        log_event("skip", "payload_not_object")
        return None
    return data


def is_title_only_message(message: str) -> bool:
    """结构化识别标题生成消息：只跳过合法 JSON 且对象仅包含 title。"""
    try:
        parsed = json.loads(message)
    except Exception:
        return False
    return isinstance(parsed, dict) and set(parsed.keys()) <= {"title"} and isinstance(parsed.get("title"), str)


def is_internal_memory_turn(payload: dict[str, Any]) -> bool:
    """过滤 Codex Desktop 内部 memory/summary 任务，避免它们触发用户完成通知。"""
    cwd = clean(payload.get("cwd"))
    if not cwd:
        return False
    try:
        cwd_path = pathlib.Path(cwd).expanduser().resolve()
        memories_path = (CODEX_HOME / "memories").expanduser().resolve()
        return cwd_path == memories_path or memories_path in cwd_path.parents
    except Exception:
        # 路径解析失败时保守使用字符串前缀；只匹配 CODEX_HOME/memories 目录边界。
        memories_prefix = str(CODEX_HOME / "memories").rstrip("/")
        return cwd == memories_prefix or cwd.startswith(memories_prefix + "/")


def normalize_transcript_path(value: Any) -> pathlib.Path | None:
    """把 Stop payload 里的 transcript_path 规范成路径；缺失或空值返回 None。"""
    raw = clean(value)
    if not raw:
        return None
    path = pathlib.Path(raw).expanduser()
    if not path.is_absolute():
        path = CODEX_HOME / path
    return path


def session_meta_is_subagent(meta: dict[str, Any] | None) -> bool:
    """结构化识别子 agent session，不按回答内容做正则猜测。"""
    if not isinstance(meta, dict):
        return False
    if meta.get("thread_source") == "subagent":
        return True
    if meta.get("agent_nickname") or meta.get("agent_role"):
        return True
    source = meta.get("source")
    return isinstance(source, dict) and "subagent" in source


def read_session_meta(transcript_path: pathlib.Path, max_lines: int = 120) -> dict[str, Any] | None:
    """读取 transcript 开头的 session_meta；失败时返回 None，不影响 Codex 主流程。"""
    try:
        with transcript_path.open("r", encoding="utf-8", errors="replace") as f:
            for index, line in enumerate(f):
                if index >= max_lines:
                    break
                try:
                    item = json.loads(line)
                except Exception:
                    continue
                if item.get("type") == "session_meta" and isinstance(item.get("payload"), dict):
                    return item["payload"]
    except Exception:
        return None
    return None


def transcript_has_task_complete(transcript_path: pathlib.Path, turn_id: str) -> bool:
    """确认某个 transcript 是否真的包含当前 turn 的 task_complete。"""
    if not turn_id:
        return False
    try:
        with transcript_path.open("r", encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    item = json.loads(line)
                except Exception:
                    continue
                payload = item.get("payload") if isinstance(item.get("payload"), dict) else {}
                if payload.get("type") == "task_complete" and clean(payload.get("turn_id")) == turn_id:
                    return True
    except Exception:
        return False
    return False


def recent_session_files() -> list[pathlib.Path]:
    """按 mtime 返回最近的 session transcript，用于 transcript_path 缺失时按 turn_id 反查。"""
    try:
        files = [p for p in SESSIONS_DIR.rglob("*.jsonl") if p.is_file()]
        files.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        return files[: max(1, SUBAGENT_SCAN_MAX_FILES)]
    except Exception:
        return []


def transcript_path_for_session_id(session_id: str) -> pathlib.Path | None:
    """用 session_id 定位当前会话 transcript，作为 transcript_path 缺失时的优先候选。"""
    if not session_id:
        return None
    try:
        matches = [p for p in SESSIONS_DIR.rglob(f"*{session_id}.jsonl") if p.is_file()]
        if not matches:
            return None
        matches.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        return matches[0]
    except Exception:
        return None


def transcript_subagent_status(transcript_path: pathlib.Path, turn_id: str) -> bool | None:
    """返回 transcript 对当前 turn 的子 agent 判定：True/False/None(未命中当前 turn)。"""
    meta = read_session_meta(transcript_path)
    is_subagent = session_meta_is_subagent(meta)
    if is_subagent:
        # Stop payload 直接指向子 agent transcript 时，即使 task_complete 尚未落盘，也应跳过。
        return True
    if transcript_has_task_complete(transcript_path, turn_id):
        return False
    return None


def is_subagent_stop(payload: dict[str, Any], turn_id: str) -> bool:
    """识别子 agent Stop：优先用 transcript_path，其次用 turn_id 反查最近 transcript。"""
    preferred: list[pathlib.Path] = []
    transcript_path = normalize_transcript_path(payload.get("transcript_path"))
    if transcript_path is not None:
        preferred.append(transcript_path)
    session_path = transcript_path_for_session_id(clean(payload.get("session_id")))
    if session_path is not None and session_path not in preferred:
        preferred.append(session_path)

    checked: set[str] = set()
    for path in preferred:
        checked.add(str(path))
        status = transcript_subagent_status(path, turn_id)
        if status is not None:
            return status

    for path in recent_session_files():
        if str(path) in checked:
            continue
        if not transcript_has_task_complete(path, turn_id):
            continue
        return session_meta_is_subagent(read_session_meta(path))

    return False


def dedupe_key(payload: dict[str, Any]) -> str:
    session_id = clean(payload.get("session_id"))
    turn_id = clean(payload.get("turn_id"))
    if session_id and turn_id:
        return f"{session_id}:{turn_id}"
    return clean(payload.get("turn_id")) or ""


def load_dedupe_state() -> dict[str, float]:
    try:
        raw = json.loads(DEDUPE_FILE.read_text(encoding="utf-8")) if DEDUPE_FILE.exists() else {}
    except Exception:
        raw = {}
    now = time.time()
    ttl = int(os.environ.get("CODEX_NOTIFY_DEDUPE_TTL_SECONDS", "604800") or "604800")
    return {
        str(k): float(v)
        for k, v in raw.items()
        if isinstance(v, (int, float)) and now - float(v) <= ttl
    }


def is_duplicate(key: str) -> bool:
    return bool(key and key in load_dedupe_state())


def mark_sent(key: str) -> None:
    if not key:
        return
    data = load_dedupe_state()
    data[key] = time.time()
    try:
        DEDUPE_FILE.parent.mkdir(parents=True, exist_ok=True)
        tmp = DEDUPE_FILE.with_suffix(DEDUPE_FILE.suffix + ".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, sort_keys=True), encoding="utf-8")
        tmp.replace(DEDUPE_FILE)
    except Exception:
        # 去重文件写失败不影响已发送通知。
        pass


def rate_limited(host_label: str) -> bool:
    seconds = int(os.environ.get("CODEX_NOTIFY_MIN_INTERVAL_SECONDS", "0") or "0")
    if seconds <= 0:
        return False
    now = time.time()
    try:
        data = json.loads(RATE_FILE.read_text(encoding="utf-8")) if RATE_FILE.exists() else {}
    except Exception:
        data = {}
    last = float(data.get(host_label, 0) or 0)
    if now - last < seconds:
        return True
    data[host_label] = now
    try:
        RATE_FILE.parent.mkdir(parents=True, exist_ok=True)
        RATE_FILE.write_text(json.dumps(data, ensure_ascii=False, sort_keys=True), encoding="utf-8")
    except Exception:
        pass
    return False


def send_simple_get(content: str, payload: dict[str, Any]) -> bool:
    url = os.environ.get("CODEX_NOTIFY_SIMPLE_GET_URL", "").strip()
    if not url:
        log_event("skip", "missing_simple_get_url", payload, content_preview=content[:40])
        return False

    host_label = os.environ.get("CODEX_NOTIFY_HOST_LABEL") or socket.gethostname()
    if rate_limited(host_label):
        log_event("skip", "rate_limited", payload, content_preview=content[:40])
        return False

    turn_id = clean(payload.get("turn_id"))
    session_id = clean(payload.get("session_id"))
    source = os.environ.get("CODEX_NOTIFY_SOURCE") or f"codex-stop-{host_label}"
    channel = os.environ.get("CODEX_NOTIFY_CHANNEL", "ops-default").strip() or "ops-default"
    severity = os.environ.get("CODEX_NOTIFY_SEVERITY", "info").strip() or "info"
    params = {
        "title": f"Codex 完成 - {host_label}",
        "content": content,
        "source": source,
        "severity": severity,
        "channel": channel,
        "dedupe_key": f"codex-stop-{host_label}-{session_id}-{turn_id}",
    }
    request_url = url + ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
    req = urllib.request.Request(request_url, headers={"User-Agent": "codex-stop-hook-simple-get/2.0"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        resp.read(512)
    log_event("sent", "ok", payload, content_preview=content[:40])
    return True


def main() -> int:
    payload = load_payload()
    if payload is None:
        return 0

    if payload.get("hook_event_name") != "Stop":
        log_event("skip", "not_stop_event", payload)
        return 0

    turn_id = clean(payload.get("turn_id"))
    if not turn_id:
        log_event("skip", "missing_turn_id", payload)
        return 0

    if payload.get("stop_hook_active") is True:
        log_event("skip", "stop_hook_active_continuation", payload)
        return 0

    if is_internal_memory_turn(payload):
        log_event("skip", "internal_memory_turn", payload)
        return 0

    if is_subagent_stop(payload, turn_id):
        log_event("skip", "subagent_turn", payload)
        return 0

    message_raw = payload.get("last_assistant_message")
    if message_raw is None:
        log_event("skip", "missing_last_assistant_message", payload)
        return 0
    message = str(message_raw).strip()
    if not message:
        log_event("skip", "empty_last_assistant_message", payload)
        return 0

    if is_title_only_message(message):
        log_event("skip", "title_generation_message", payload)
        return 0

    key = dedupe_key(payload)
    if is_duplicate(key):
        log_event("skip", "duplicate_turn", payload)
        return 0

    max_chars = int(os.environ.get("CODEX_NOTIFY_CONTENT_MAX_CHARS", "40") or "40")
    content = clean(message)[: max(1, max_chars)] or "Codex 完成"
    if send_simple_get(content, payload):
        mark_sent(key)
    return 0


raise SystemExit(main())
PY
