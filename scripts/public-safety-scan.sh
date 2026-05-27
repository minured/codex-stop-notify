#!/usr/bin/env bash
# 公开仓库隐私扫描。
# 只扫描 git 已跟踪文件；私有关键词从未跟踪的 config/private-patterns.txt 读取。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRIVATE_PATTERN_FILE="${CODEX_NOTIFY_PRIVATE_PATTERNS_FILE:-$REPO_ROOT/config/private-patterns.txt}"
FAIL=0

tracked_files() {
  git -C "$REPO_ROOT" ls-files -z
}

report_regex_matches() {
  local label regex file line
  label="$1"
  regex="$2"
  while IFS= read -r -d "" file; do
    if grep -Iq . "$REPO_ROOT/$file" 2>/dev/null && grep -IEn "$regex" "$REPO_ROOT/$file" >/tmp/codex-public-scan.$$ 2>/dev/null; then
      while IFS=: read -r _ line _; do
        echo "$file:$line:$label"
      done < /tmp/codex-public-scan.$$
      FAIL=1
    fi
  done < <(tracked_files)
  rm -f /tmp/codex-public-scan.$$
}

report_private_pattern_matches() {
  local pattern file line
  [[ -f "$PRIVATE_PATTERN_FILE" ]] || return 0
  while IFS= read -r pattern || [[ -n "$pattern" ]]; do
    [[ -n "$pattern" ]] || continue
    [[ "${pattern#\#}" != "$pattern" ]] && continue
    while IFS= read -r -d "" file; do
      if grep -Iq . "$REPO_ROOT/$file" 2>/dev/null && grep -IFn -- "$pattern" "$REPO_ROOT/$file" >/tmp/codex-private-scan.$$ 2>/dev/null; then
        while IFS=: read -r _ line _; do
          echo "$file:$line:private_pattern_match"
        done < /tmp/codex-private-scan.$$
        FAIL=1
      fi
    done < <(tracked_files)
  done < "$PRIVATE_PATTERN_FILE"
  rm -f /tmp/codex-private-scan.$$
}

main() {
  # 高置信度密钥形态；不打印匹配内容，避免二次泄露。
  # 模式字符串拆开拼接，避免扫描脚本自身时命中规则文本。
  local github_token_regex private_key_regex
  github_token_regex="(gh""p_|github_""pat_)"
  private_key_regex="BEGIN ""(RSA|OPENSSH|EC|DSA)? ?PRIVATE ""KEY"
  report_regex_matches "github_token_like" "$github_token_regex"
  report_regex_matches "private_key_block" "$private_key_regex"
  report_private_pattern_matches
  if [[ "$FAIL" == "1" ]]; then
    echo "public_safety_scan=failed" >&2
    return 1
  fi
  echo "public_safety_scan=ok"
}

main "$@"
