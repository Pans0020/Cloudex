#!/usr/bin/env bash

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'EOF'
用法：
  npm run server
  ./start-cloudex.sh

可选环境变量：
  AUTH_TOKEN  API 访问 Bearer Token；省略时复用或生成项目内持久化 Token。
  CLOUDEX_AUTH_TOKEN_FILE  Token 文件路径；默认是项目目录下的 .cloudex-state/auth-token。
  HOST        Cloudex 监听地址，默认 0.0.0.0。
  PORT        Cloudex 监听端口，默认 8890。
  CODEX_BIN   Codex CLI 路径；默认使用 PATH 中的 codex。
  CLOUDEX_AGENT_PROVIDER  codex、qwen、claude、both、codex-claude、qwen-claude 或 all；未设置时自动检测。
  QWEN_BIN   Qwen Code CLI 路径；Qwen 模式默认使用 PATH 中的 qwen。
  CLAUDE_BIN Claude Code CLI 路径；Claude 模式默认使用 PATH 中的 claude。
EOF
  exit 0
fi

cd "$(dirname "$0")"
exec node apps/server/bin/cloudex.js serve --foreground
