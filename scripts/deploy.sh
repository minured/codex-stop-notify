#!/usr/bin/env bash
# Codex Stop Hook 通知脚本部署工具。
# 公开仓库不内置任何真实远端；远端 SSH 入口从环境变量或 config/deploy.env 读取。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_PATH="${REPO_ROOT}/bin/codex-notify-simple-get.sh"
DEPLOY_CONFIG="${CODEX_NOTIFY_DEPLOY_CONFIG:-$REPO_ROOT/config/deploy.env}"

# 本地私密部署配置；该文件已被 .gitignore 忽略，允许保存真实 SSH 入口。
if [[ -f "$DEPLOY_CONFIG" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$DEPLOY_CONFIG"
  set +a
fi

REMOTE_DEST="${CODEX_NOTIFY_REMOTE_DEST:-/root/.codex/bin/codex-notify-simple-get.sh}"
LOCAL_DEST="${CODEX_NOTIFY_LOCAL_DEST:-$HOME/.codex/bin/codex-notify-simple-get.sh}"
TARGETS="${CODEX_NOTIFY_DEPLOY_TARGETS:-local}"
DRY_RUN="${CODEX_NOTIFY_DRY_RUN:-0}"

remote_for_target() {
  local target upper var_name
  target="$1"
  upper="$(printf "%s" "$target" | tr "[:lower:]-" "[:upper:]_")"
  var_name="CODEX_NOTIFY_REMOTE_${upper}"
  printf "%s" "${!var_name:-}"
}

compile_embedded_python() {
  python3 - "$1" <<'PYCOMPILE'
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
PYCOMPILE
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

install_local() {
  local target_dir backup
  target_dir="$(dirname "$LOCAL_DEST")"
  backup="${LOCAL_DEST}.bak-$(date +%Y%m%d%H%M%S)-deploy"
  echo "[local] install -> $LOCAL_DEST"
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  mkdir -p "$target_dir"
  if [[ -f "$LOCAL_DEST" ]]; then cp -p "$LOCAL_DEST" "$backup"; fi
  install -m 0755 "$SCRIPT_PATH" "$LOCAL_DEST"
  bash -n "$LOCAL_DEST"
  compile_embedded_python "$LOCAL_DEST"
  echo "[local] sha256=$(sha256_file "$LOCAL_DEST") backup=${backup}"
}

install_remote() {
  local target remote tmp
  target="$1"
  remote="$(remote_for_target "$target")"
  tmp="/tmp/codex-notify-simple-get.$$.$target.sh"
  if [[ -z "$remote" ]]; then
    echo "[$target] missing CODEX_NOTIFY_REMOTE_$(printf "%s" "$target" | tr "[:lower:]-" "[:upper:]_")" >&2
    return 1
  fi
  echo "[$target] install remote:$REMOTE_DEST"
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  scp -q "$SCRIPT_PATH" "$remote:$tmp"
  ssh "$remote" "set -euo pipefail; mkdir -p \"\$(dirname '$REMOTE_DEST')\"; backup='$REMOTE_DEST.bak-'\"\$(date +%Y%m%d%H%M%S)\"'-deploy'; if [ -f '$REMOTE_DEST' ]; then cp -p '$REMOTE_DEST' \"\$backup\"; fi; install -m 0755 '$tmp' '$REMOTE_DEST'; rm -f '$tmp'; bash -n '$REMOTE_DEST'; python3 - '$REMOTE_DEST' <<'PYCOMPILE'
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text(encoding='utf-8').splitlines()
start = end = None
for index, line in enumerate(lines):
    if \"<<'PY'\" in line:
        start = index + 1
        break
for index in range(len(lines) - 1, -1, -1):
    if lines[index] == 'PY':
        end = index
        break
assert start is not None and end is not None and start < end
compile(chr(10).join(lines[start:end]), '<embedded-python>', 'exec')
PYCOMPILE
hash=\$(sha256sum '$REMOTE_DEST' 2>/dev/null | awk '{print \$1}' || shasum -a 256 '$REMOTE_DEST' | awk '{print \$1}'); echo '[$target] sha256='\"\$hash\"' backup='\"\$backup\""
}

main() {
  "${REPO_ROOT}/scripts/test.sh"
  bash -n "$SCRIPT_PATH"
  compile_embedded_python "$SCRIPT_PATH"
  for target in $TARGETS; do
    if [[ "$target" == "local" ]]; then
      install_local
    else
      install_remote "$target"
    fi
  done
}

main "$@"
