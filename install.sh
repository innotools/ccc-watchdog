#!/bin/zsh
# install.sh — 安装 ccc-watchdog 到 cc-connect 数据目录
#
#   ./install.sh              # 安装脚本 + 生成配置 + 注册 cron
#   ./install.sh --no-cron    # 只装脚本和配置
#   ./install.sh --hook       # 额外安装 SessionStart 上下文衔接 hook
#
set -u

CC_HOME="${CC_HOME:-$HOME/.cc-connect}"
BIN_SRC="$(cd "$(dirname "$0")" && pwd)/bin"
PROJECT="${CC_PROJECT:-edward-mac}"
CRON_EXPR="${CCC_CRON_EXPR:-*/10 * * * *}"

say() { printf '%s\n' "$*"; }

[ -d "$CC_HOME" ] || { say "❌ 找不到 cc-connect 数据目录: $CC_HOME"; exit 1; }
command -v cc-connect >/dev/null 2>&1 || { say "❌ 找不到 cc-connect 命令，请先安装 cc-connect"; exit 1; }
command -v python3 >/dev/null 2>&1 || { say "❌ 需要 python3"; exit 1; }

say "→ 安装脚本到 $CC_HOME/"
for f in quota-watchdog.sh session-rotate.py; do
  cp "$BIN_SRC/$f" "$CC_HOME/$f"
  chmod +x "$CC_HOME/$f"
  say "  ✓ $CC_HOME/$f"
done

if [ -f "$CC_HOME/watchdog.conf" ]; then
  say "→ 已存在 $CC_HOME/watchdog.conf，保持不变（请自行核对 provider 名单）"
else
  cp "$(cd "$(dirname "$0")" && pwd)/config/watchdog.conf.example" "$CC_HOME/watchdog.conf"
  say "→ 已生成 $CC_HOME/watchdog.conf —— ⚠️ 请编辑里面的 CHAIN / QUOTA_MAP"
fi

if [ "${1:-}" = "--hook" ]; then
  HOOK_DIR="$HOME/.claude/hooks"
  mkdir -p "$HOOK_DIR"
  cp "$(cd "$(dirname "$0")" && pwd)/hooks/session-context-carry.sh" "$HOOK_DIR/"
  chmod +x "$HOOK_DIR/session-context-carry.sh"
  say "→ 已安装 $HOOK_DIR/session-context-carry.sh"
  say "  别忘了在 ~/.claude/settings.json 注册 SessionStart hook（见 README）"
fi

if [ "${1:-}" != "--no-cron" ]; then
  say "→ 注册 cron（$CRON_EXPR）"
  cc-connect cron add --project "$PROJECT" --cron "$CRON_EXPR" \
    --exec "$CC_HOME/quota-watchdog.sh" --desc "cc-connect 配额看门狗" \
    || say "  ⚠️ cron 注册失败，可手动执行: cc-connect cron add --cron '$CRON_EXPR' --exec '$CC_HOME/quota-watchdog.sh'"
fi

say ""
say "接下来："
say "  1) 编辑 $CC_HOME/watchdog.conf，填好 CHAIN 和 QUOTA_MAP"
say "  2) 验证: zsh $CC_HOME/quota-watchdog.sh   （健康时应完全静默）"
say "  3) 验证通知: CC_FORCE_NOTIFY=1 zsh $CC_HOME/quota-watchdog.sh"
