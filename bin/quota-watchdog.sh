#!/bin/zsh
# quota-watchdog.sh — cc-connect 配额看门狗 + 会话健康看门狗
#
# 三件事：
#  1) 配额接力：当前 provider 的周/5h 配额 ≥阈值 → 自动切到接力链下一个，重启 cc-connect。
#  2) 会话健康：检测「上下文爆掉」的会话（自动压缩失败/超窗）与超大 transcript，
#     自动轮换会话绑定 + 归档，避免整条聊天链路彻底死掉。
#  3) 活动门控：最近 N 分钟没有 cc-connect 活动 → 跳过配额查询与切换；
#     回合正在跑 → 本轮不切换（切换会重启 cc-connect，打断正在跑的任务）。
#
# 关键教训（2026-12-04 事故复盘）：
#  跨窗口族切 provider 时必须同时轮换会话。老会话在 [1M] 模型下攒的上下文，
#  塞给 200K 窗口的模型必然超限；而自动压缩请求本身也要把整份历史发回去，
#  于是压缩请求同样超限 → 压缩失败 → 会话永久死，之后每条消息都只返回
#  "Prompt is too long · automatic compaction failed"。
#  同窗口族内切换（例如 MiniMax 的 [1M] 账号之间）则保留会话，上下文连续。
#
# 配置见 $CC_HOME/watchdog.conf（见 config/watchdog.conf.example）。
# 依赖：cc-connect（MIT）、Claude Code、可选的配额查询脚本（默认 llm-quota skill）。
set -u

CC_HOME="${CC_HOME:-$HOME/.cc-connect}"
CONFIG="$CC_HOME/config.toml"
LOG="${CCC_WATCHDOG_LOG:-$CC_HOME/quota-watchdog.log}"
STATE="${CC_STATE_FILE:-$CC_HOME/watchdog-state.json}"
ROTATE="${CC_ROTATE_PY:-$CC_HOME/session-rotate.py}"
BALANCE_CMD="${CC_BALANCE_CMD:-$HOME/.claude/skills/llm-quota/balance.py}"

# ---------- 载入配置（可选） ----------
CONF="${CCC_WATCHDOG_CONF:-$CC_HOME/watchdog.conf}"
if [ -f "$CONF" ]; then
  # shellcheck source=/dev/null
  source "$CONF"
fi

# 接力链（按「周配额重置时间越近越先烧」排序；周配额不用就作废）
# 来源优先级：CC_CHAIN_OVERRIDE 环境变量 > watchdog.conf 里的 CHAIN 数组 > 空
if [ -n "${CC_CHAIN_OVERRIDE:-}" ]; then
  CHAIN=(${=CC_CHAIN_OVERRIDE})
elif [ "${#CHAIN[@]}" -eq 0 ]; then
  CHAIN=()
fi

# 阈值：任一窗口触发后，只接力到两个窗口都低于阈值的 provider，避免切到同样打满的账号
WEEKLY_MAX="${WEEKLY_MAX:-95}"
H5_MAX="${H5_MAX:-95}"

# 活动门控：最近 N 分钟没有 cc-connect 活动 → 不查配额、不切 provider。
# 理由：空闲时查配额只有副作用（照烧下一个 provider 的周额度 + 重启打断会话）。
ACTIVE_WINDOW_MIN="${ACTIVE_WINDOW_MIN:-15}"

# cc-connect provider 别名 → 配额查询工具返回的 provider 名（分号分隔）
QUOTA_MAP="${QUOTA_MAP:-}"

# 配额查询工具返回的窗口名
WEEK_WINDOW="${WEEK_WINDOW:-周}"
H5_WINDOW="${H5_WINDOW:-5h}"

# transcript 体积上限（MB），传给 session-rotate.py
export CC_CTX_MAX_MB="${CTX_MAX_MB:-40}"

# provider → 窗口族(1m / small)，用于判断切换后要不要轮换会话。
# 注意：部分 provider 没有显式的 model = "..." 行，模型名只写在 env 里
# (ANTHROPIC_DEFAULT_SONNET_MODEL 等)，必须一起解析，否则会误判窗口族。
PMAP=$(python3 - "$CONFIG" <<'PYEOF' 2>/dev/null
import re, sys
try:
    t = open(sys.argv[1]).read()
except Exception:
    t = ""
out = []
for blk in t.split("[[projects.agent.providers]]")[1:]:
    n = re.search(r'name = "([^"]+)"', blk)
    if not n:
        continue
    model = ""
    m = re.search(r'\n\s*model = "([^"]*)"', blk)
    if m and m.group(1):
        model = m.group(1)
    if not model:
        for key in ("ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL",
                    "ANTHROPIC_DEFAULT_FABLE_MODEL"):
            e = re.search(key + r' = "([^"]+)"', blk)
            if e:
                model = e.group(1)
                break
    out.append(f"{n.group(1)}={model}")
print(";".join(out))
PYEOF
)

family() {
  local m
  m=$(echo "$PMAP" | tr ';' '\n' | grep -E "^$1=" | head -1 | cut -d= -f2-)
  case "$m" in
    *"[1M]"*) echo "1m" ;;
    *) echo "small" ;;
  esac
}

CURRENT=$(grep -m1 '^[[:space:]]*provider = "' "$CONFIG" 2>/dev/null | sed -E 's/.*"([^"]+)".*/\1/')
[ -n "$CURRENT" ] || exit 0

MSGS=()
RESTART=0
ROTATED=0
DECISION=""

if [ -n "${CC_FORCE_NOTIFY:-}" ]; then
  # 通知链路自检：只发消息，不切换不轮换
  MSGS+=("🔔 看门狗通知链路自检 $(date '+%F %T') — provider=$CURRENT")
  echo "${MSGS[1]}"
else
  # ============ 1. 会话健康检查（本地零成本，永远先跑） ============
  HEALTH=$(python3 "$ROTATE" 2>/dev/null)
  UNHEALTHY=$(echo "$HEALTH" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); raise SystemExit
u = d.get("unhealthy") or []
if not u:
    raise SystemExit
print(";".join([str(x.get("session")) + ":" + str(x.get("reason")) for x in u]))
' 2>/dev/null)

  if [ -n "$UNHEALTHY" ]; then
    # 不健康会话：轮换绑定 + 归档超大 transcript
    python3 "$ROTATE" --apply >/dev/null 2>&1
    ROTATED=1
    RESTART=1
    MSGS+=("🩹 会话看门狗:检测到异常会话($UNHEALTHY),已自动轮换会话上下文(老会话可在 /list 里 /switch 找回)")
  fi

  # 活动状态：最近一次 cc-connect 活动距今多少分钟 / 有没有回合正在跑
  ACT_MIN=$(echo "$HEALTH" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("999"); raise SystemExit
a = d.get("activity") or {}
v = a.get("minutes_since_activity")
print(int(v) if v is not None else 999)
' 2>/dev/null)
  IN_FLIGHT=$(echo "$HEALTH" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("0"); raise SystemExit
print("1" if (d.get("activity") or {}).get("turn_in_flight") else "0")
' 2>/dev/null)

  # ============ 2. 手动切 provider 检测（零成本，始终执行） ============
  # 用户在飞书里 /model 手动换了 provider，跨窗口族（1m ↔ small）同样会撑爆旧会话。
  PREV=$(python3 - "$STATE" <<'PYEOF' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("provider", ""))
except Exception:
    print("")
PYEOF
)
  if [ -n "$PREV" ] && [ "$PREV" != "$CURRENT" ] && [ "$(family "$PREV")" != "$(family "$CURRENT")" ]; then
    python3 "$ROTATE" --apply --force >/dev/null 2>&1
    ROTATED=1
    RESTART=1
    MSGS+=("🔀 会话看门狗:检测到 provider 被手动切换 $PREV → $CURRENT(跨窗口族),已轮换会话防止上下文超窗")
  fi

  # ============ 3. 活动门控 ============
  # 空闲（超过 ACTIVE_WINDOW_MIN 没有活动）→ 不查配额、不切 provider：
  #   查配额只是照烧下一个 provider 的周额度，切换还会重启 cc-connect 打断会话。
  # 真在用的时候（有活动）才需要接力。
  if [ "$ACT_MIN" != "999" ] && [ "$ACT_MIN" -gt "$ACTIVE_WINDOW_MIN" ]; then
    echo "$(date '+%F %T') current=$CURRENT idle=${ACT_MIN}min -> 跳过配额检查" >> "$LOG"
    exit 0
  fi

  # 回合正在跑 → 本轮不切 provider（切换会重启 cc-connect，打断正在跑的任务）
  if [ "$IN_FLIGHT" = "1" ]; then
    echo "$(date '+%F %T') current=$CURRENT turn-in-flight -> 本轮不切换 provider" >> "$LOG"
    DECISION=""
  fi

  # ============ 4. 配额接力判定 ============
  QUOTA_JSON=""
  if [ "$IN_FLIGHT" != "1" ] && [ -f "$BALANCE_CMD" ]; then
    QUOTA_JSON=$(python3 "$BALANCE_CMD" --json 2>/dev/null) || QUOTA_JSON=""
  elif [ ! -f "$BALANCE_CMD" ]; then
    echo "$(date '+%F %T') current=$CURRENT 配额查询脚本不存在: $BALANCE_CMD (仅会话健康检查生效)" >> "$LOG"
  fi

  if [ -n "$QUOTA_JSON" ]; then
    DECISION=$(CURRENT="$CURRENT" WEEKLY_MAX="$WEEKLY_MAX" H5_MAX="$H5_MAX" \
      CHAIN="${(j: :)CHAIN}" QUOTA_MAP="$QUOTA_MAP" \
      WEEK_WINDOW="$WEEK_WINDOW" H5_WINDOW="$H5_WINDOW" \
      QUOTA_JSON="$QUOTA_JSON" python3 - <<'PYEOF'
import json, os, sys

data = json.loads(os.environ["QUOTA_JSON"])

# cc-connect provider 别名 → 配额工具返回的 provider 名
quota_name = {}
for item in (os.environ.get("QUOTA_MAP") or "").split(";"):
    if "=" in item:
        k, v = item.split("=", 1)
        quota_name[k.strip()] = v.strip()

current   = os.environ["CURRENT"]
weekly_max = float(os.environ["WEEKLY_MAX"])
h5_max     = float(os.environ["H5_MAX"])
chain      = os.environ["CHAIN"].split()
week_win   = os.environ.get("WEEK_WINDOW") or "周"
h5_win     = os.environ.get("H5_WINDOW") or "5h"

if current not in quota_name:
    sys.exit(0)   # 手动选的链外 provider（如付费的），不干预

usage = {}   # cc-connect name -> {窗口: pct}
for p in data:
    cc = next((k for k, v in quota_name.items() if v == p.get("name")), None)
    if cc is None:
        continue
    for r in p.get("results", []):
        parsed = r.get("parsed")
        if not isinstance(parsed, list):
            continue
        for w in parsed:
            if not isinstance(w, dict) or w.get("percent") is None:
                continue
            usage.setdefault(cc, {})[str(w.get("window"))] = float(w["percent"])

cur = usage.get(current)
if cur is None:
    sys.exit(0)   # 配额查询失败，不动

cur_w, cur_5 = cur.get(week_win, 0.0), cur.get(h5_win, 0.0)
if cur_w < weekly_max and cur_5 < h5_max:
    sys.exit(0)   # 余量充足，静默

for nxt in chain:
    if nxt == current:
        continue
    u = usage.get(nxt)
    if u is None:
        continue
    if u.get(week_win, 0.0) < weekly_max and u.get(h5_win, 0.0) < h5_max:
        print(f"SWITCH {nxt} {cur_w:.0f} {cur_5:.0f}")
        sys.exit(0)

print(f"EXHAUSTED {cur_w:.0f} {cur_5:.0f}")
PYEOF
    ) || DECISION=""
  fi

  # ============ 5. 执行动作 ============
  case "$DECISION" in
    SWITCH\ *)
      NEXT=$(echo "$DECISION" | awk '{print $2}')
      WP=$(echo "$DECISION" | awk '{print $3}')
      HP=$(echo "$DECISION" | awk '{print $4}')
      # 跨窗口族切换 → 必须轮换会话，否则老上下文撑爆新模型，压缩也救不回来
      if [ "$(family "$CURRENT")" != "$(family "$NEXT")" ]; then
        python3 "$ROTATE" --apply --force >/dev/null 2>&1
        ROTATED=1
        MSG="🔄 配额看门狗:$CURRENT 周额度 ${WP}% / 5h ${HP}%,已切到 $NEXT(跨窗口族,已轮换会话防止上下文超窗)"
        MSGS+=("$MSG")
      else
        MSGS+=("🔄 配额看门狗:$CURRENT 周额度 ${WP}% / 5h ${HP}%,已自动切换到 $NEXT(同窗口族,上下文连续)")
      fi
      # 只替换第一处 provider = "..."（[projects.agent] 的当前 provider）
      perl -pi -e 'if (!$done && s/^(\s*)provider = "[^"]+"/$1provider = "'"$NEXT"'"/) { $done = 1 }' "$CONFIG"
      grep -m1 '^[[:space:]]*provider = "' "$CONFIG" | grep -q "\"$NEXT\"" || exit 1
      RESTART=1
      ;;
    EXHAUSTED\ *)
      WP=$(echo "$DECISION" | awk '{print $3}')
      HP=$(echo "$DECISION" | awk '{print $4}')
      MSGS+=("🔴 配额看门狗:$CURRENT 周额度 ${WP}% / 5h ${HP}%,接力链没有周和 5h 均低于 ${WEEKLY_MAX}% 的可用 provider,请人工决定")
      ;;
  esac
fi

[ "$RESTART" = "1" ] && launchctl kickstart -k "gui/$(id -u)/cc-connect" 2>/dev/null

# 记录本轮 provider，供下一轮识别「手动切换」
python3 - "$STATE" "$CURRENT" <<'PYEOF' 2>/dev/null
import datetime, json, sys
try:
    json.dump({"provider": sys.argv[2], "at": datetime.datetime.now().isoformat()},
              open(sys.argv[1], "w"), ensure_ascii=False)
except Exception:
    pass
PYEOF

[ ${#MSGS[@]} -gt 0 ] || exit 0
MSG=$(printf '%s; ' "${MSGS[@]}")
MSG=${MSG%; }

echo "$(date '+%F %T') current=$CURRENT ${DECISION:-HEALTH} rotated=$ROTATED" >> "$LOG"
echo "$MSG"

# 重启后 cc-connect 的 api socket 会重建，等它起来再发通知，否则通知必丢。
for i in {1..30}; do
  [ -S "$CC_HOME/run/api.sock" ] && break
  sleep 0.5
done

# The cron environment has no CC_SESSION_KEY, so the send falls back to the first
# active session — and if that fails the notification is lost silently. Resolve the
# platform session key from disk and target it explicitly.
SESSION_KEY=$(python3 - "$CC_HOME/sessions" <<'PYEOF' 2>/dev/null
import glob, json, os, sys
keys = []
for f in sorted(glob.glob(os.path.join(sys.argv[1], "*.json"))):
    try:
        j = json.load(open(f))
    except Exception:
        continue
    act = j.get("active_session") or {}
    keys.extend([k for k in act if k.startswith("feishu:")])
    keys.extend([k for k in act if k.startswith("wecom:")])
print(keys[0] if keys else "")
PYEOF
)

if [ -n "$SESSION_KEY" ]; then
  SEND_CMD=(cc-connect send --project "${CC_PROJECT:-edward-mac}" -s "$SESSION_KEY" -m "$MSG")
else
  SEND_CMD=(cc-connect send --project "${CC_PROJECT:-edward-mac}" -m "$MSG")
fi

if ! "${SEND_CMD[@]}" >>"$LOG" 2>&1; then
  echo "notification failed" >>"$LOG"
fi
