# codex-stop-notify

Codex Stop Hook 通知脚本。用于在 Codex 回答真正完成后，通过本地配置的 Simple GET 接口发送精简通知。

## 公开仓库原则

- 仓库只保存**源码和公开示例配置**。
- 禁止提交真实域名、IP、SSH 入口、Simple GET URL、token、host label、日志、去重状态。
- 私密部署目标写入未跟踪文件 `config/deploy.env`，不要写进 README 或脚本默认值。
- 部署脚本只同步 `bin/codex-notify-simple-get.sh`，不会覆盖 `.env`、`hooks.json`、日志或去重状态。
- 当前通知内容默认截取最终回答前 40 个字符。

## 当前过滤

脚本会跳过：

1. 非 `Stop` 事件。
2. `stop_hook_active=true` 的续跑场景。
3. 标题生成消息：合法 JSON 且只包含 `title`。
4. 子 agent 完成通知：基于 transcript 的 `session_meta` / `task_complete` 结构化识别。
5. Codex Desktop 内部 memory/summary 任务：`cwd` 位于 `$CODEX_HOME/memories`。
6. 同一 `session_id + turn_id` 的重复通知。

## 目录

```text
bin/codex-notify-simple-get.sh      # 主通知脚本
scripts/test.sh                     # 离线测试，不发送真实通知
scripts/deploy.sh                   # 部署到本机和远端
scripts/public-safety-scan.sh       # 公开仓库隐私扫描
config/codex-notify.env.example     # 通知配置示例，不要填真值提交
config/deploy.env.example           # 部署配置示例，不要填真值提交
config/hooks.json.example           # Stop Hook 示例
```

## 本地测试

```bash
./scripts/test.sh
```

## 部署

默认只部署到当前用户的本机 Codex 目录：

```bash
./scripts/deploy.sh
```

远端部署需要先创建本地私密配置；该文件已被 `.gitignore` 忽略：

```bash
cp config/deploy.env.example config/deploy.env
$EDITOR config/deploy.env
./scripts/deploy.sh
```

也可以临时用环境变量覆盖：

```bash
CODEX_NOTIFY_DEPLOY_TARGETS="local edge" \
CODEX_NOTIFY_REMOTE_EDGE="user@host.example" \
./scripts/deploy.sh
```

## 目标路径

- 本机：`$HOME/.codex/bin/codex-notify-simple-get.sh`
- 远端：`/root/.codex/bin/codex-notify-simple-get.sh`

## 私密配置

每台机器自行维护：

```text
~/.codex/codex-notify.env
/root/.codex/codex-notify.env
```

不要把真实 URL、token、域名、IP 或 SSH 入口写进仓库。
