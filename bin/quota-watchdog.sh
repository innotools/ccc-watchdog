#!/bin/zsh
# quota-watchdog.sh — cc-connect 配额看门狗 + 会话健康看门狗
#
# 三件事：
#  1) 配额接力：当前 provider 的周/5h 配额 ≥阈值 → 自动切到接力链下一个，重启 cc-connect。
#  2) 会话健康：检测「上下文爆掉」的会话（自动压缩失败/超窗）与超大 transcript，
#     自动轮换会话绑定 + 归档，避免整条聊天链路彻底死掉。
#  3) 回合门控：回合正在跑 → 本轮不轮换会话、不切 provider、不重启（这三件事都要
#     重启 cc-connect，会打断正在跑的任务），动作寄存到 state.pending，
#     等回合结束后的下一轮立刻执行。
#
# 关键教训（2026-12-05 事故复盘 · 三 · 「聊着聊着就不回复」）：
#  本脚本是唯一会杀 daemon 的东西（launchctl kickstart -k），也是「聊着聊着就没
#   回应」的唯一直接死因。所以两处判定必须做到「宁可判成在跑」：
#   a) 「回合在跑」的判定按 session 分别追踪（session-rotate.py 里做），不能只看
#      日志最后一个事件——多聊天（飞书 + 企微）时 A 的开跑会被 B 的结束盖掉，
#      误判空闲 = 把用户正在等的回合杀掉。
#   b) 判定完到真正 restart 之间还有几百毫秒，这中间可能又来了新消息 → 重启前
#      再查一次，仍在跑就改成寄存、下一轮再执行。
#  另外：需要动作但回合在跑时，动作要能活过这一轮（state.pending），不能因为
#  「本轮不做」就把切 provider / 轮换会话的动作丢掉——那会让接力链饿死，
#  等配额真的打满时模型直接死给你看。
#
# 关键教训（2026-12-05 事故复盘 · 二）：
#  本脚本作为 cc-connect 的 cron 子进程运行，launchctl kickstart -k 让 cc-connect
#  关停时会连带杀掉本脚本——重启之后才做的写入全部丢失。当天手动跨窗口族切了
#  provider，state 没来得及更新，于是每 10 分钟都重新判定一次「手动切换」→
#  轮换会话 + 重启，死循环，正在跑的回合一次次被杀。所以 state / 决策日志 /
#  待发通知一律在重启之前落盘。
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
#
# 环境变量：
#  CC_DRY_RUN=1   只决策不重启（调试用：把日志和决策打出来，不动 daemon）
set -u

CC_HOME="${CC_HOME:-$HOME/.cc-connect}"
CONFIG="$CC_HOME/config.toml"
LOG="${CCC_WATCHDOG_LOG:-$CC_HOME/quota-watchdog.log}"
STATE="${CC_STATE_FILE:-$CC_HOME/watchdog-state.json}"
ROTATE="${CC_ROTATE_PY:-$CC_HOME/session-rotate.py}"
BALANCE_CMD="${CC_BALANCE_CMD:-$HOME/.claude/skills/llm-quota/balance.py}"
DRY_RUN="${CC_DRY_RUN:-0}"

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

# 活动门控：最近 N 分钟没有 cc-connect 活动 → 跳过配额查询与切换。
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
# 本轮要写回 state 的 provider：默认就是当前 provider。手动跨窗口族切 provider
# 因回合在跑被推迟处理时保持为上一轮的值，下一轮才会重新识别到这次切换。
STATE_PROVIDER="$CURRENT"
# 上一轮重启前寄存在 state 里、还没发出去的通知（见文末「先落盘，再重启」）
PENDING_NOTIFY=""
# 上一轮寄存的动作（回合在跑时没执行），格式 {"action":..., "provider":..., "rotate":...}
PENDING_JSON="{}"
# 本轮要寄存的动作（回合在跑时把动作存下来，下一轮再执行）
PENDING_NEW="{}"
STATE_OUT=$(python3 - "$STATE" <<'PYEOF' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1])) or {}
except Exception:
    d = {}
print(d.get("provider") or "")
print("N:" + str(d.get("notify") or "").replace("\n", " "))
print("P:" + json.dumps(d.get("pending") or {}, ensure_ascii=False))
PYEOF
)
PREV="${STATE_OUT%%$'\n'*}"
_rest1="${STATE_OUT#*$'\n'}"
PENDING_NOTIFY="${_rest1%%$'\n'*}"
PENDING_NOTIFY="${PENDING_NOTIFY#N:}"
PENDING_JSON="${_rest1#*$'\n'}"
PENDING_JSON="${PENDING_JSON#P:}"

# 写 state：当前 provider（供下一轮识别手动切换）+ 寄存的待发通知 + 寄存的动作。
# 先写临时文件再原子替换：本脚本随时可能被重启杀掉，不能留下写了一半的 state。
save_state() {
  python3 - "$STATE" "$1" "$2" "$3" <<'PYEOF' 2>/dev/null
import datetime, json, os, sys
try:
    tmp = sys.argv[1] + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"provider": sys.argv[2], "at": datetime.datetime.now().isoformat(),
                   "notify": sys.argv[3],
                   "pending": json.loads(sys.argv[4] or "{}")}, f, ensure_ascii=False)
    os.replace(tmp, sys.argv[1])
except Exception:
    pass
PYEOF
}

# 取寄存动作里的字段
pending_field() {
  echo "$PENDING_JSON" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
print(d.get(sys.argv[1]) or "")
' "$1" 2>/dev/null
}

# 合并通知：重启会把脚本杀掉，通知发不出去 → 存进 state 交给下一轮代发。
# 上一轮寄存的通知必须一起带上，否则会被这一轮的空消息覆盖掉，永远发不出去。
merge_notify() {
  if [ -n "$PENDING_NOTIFY" ] && [ -n "$1" ]; then
    echo "$PENDING_NOTIFY; $1"
  elif [ -n "$1" ]; then
    echo "$1"
  else
    echo "$PENDING_NOTIFY"
  fi
}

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

  # 手动切 provider 检测（零成本，始终执行）
  # 用户在飞书里 /model 手动换了 provider，跨窗口族（1m ↔ small）同样会撑爆旧会话。
  MANUAL_SWITCH=0
  if [ -n "$PREV" ] && [ "$PREV" != "$CURRENT" ] && [ "$(family "$PREV")" != "$(family "$CURRENT")" ]; then
    MANUAL_SWITCH=1
  fi

  # ============ 2. 算出本轮需要的动作（只算不执行） ============
  # 三个来源：会话不健康 / 手动跨窗口族切 provider / 配额打满要接力。
  # 动作先算出来，等确认没有回合在跑（或确实等不到）了再执行。
  #
  # 上一轮寄存了「只差重启」（配置已改、重启被二次确认拦下）→ 这一轮优先重启。
  NEED_ACTION=""
  NEED_PROVIDER=""
  PENDING_ACTION=$(pending_field action)
  if [ "$PENDING_ACTION" = "restart" ]; then
    NEED_ACTION="restart"
  elif [ "$MANUAL_SWITCH" = "1" ]; then
    NEED_ACTION="manual"
    NEED_PROVIDER="$CURRENT"
  elif [ -n "$UNHEALTHY" ]; then
    NEED_ACTION="rotate"
  fi

  # ============ 3. 配额判定 ============
  # 查询是只读的（读各家 dashboard 的用量），不烧任何 provider 的额度，所以
  # 回合在跑的时候也照查——查了才能提前把「要切到哪」准备好；以前只在空闲时查，
  # 反而出现「你一直在聊 → 永远查不到 → 配额打满时模型直接死给你看」。
  QUOTA_JSON=""
  QUOTA_OK=0
  if [ -f "$BALANCE_CMD" ]; then
    QUOTA_JSON=$(python3 "$BALANCE_CMD" --json 2>/dev/null) || QUOTA_JSON=""
    [ -n "$QUOTA_JSON" ] && QUOTA_OK=1
  else
    echo "$(date '+%F %T') current=$CURRENT 配额查询脚本不存在: $BALANCE_CMD (仅会话健康检查生效)" >> "$LOG"
  fi

  if [ "$QUOTA_OK" = "1" ]; then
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

    case "$DECISION" in
      SWITCH\ *)
        # 「只差重启」的待办优先：上一轮配置已经改好了，这一轮就差把 daemon 重启
        if [ "$NEED_ACTION" != "restart" ]; then
          NEED_ACTION="switch"
          NEED_PROVIDER=$(echo "$DECISION" | awk '{print $2}')
        fi
        ;;
      EXHAUSTED\ *)
        WP=$(echo "$DECISION" | awk '{print $3}')
        HP=$(echo "$DECISION" | awk '{print $4}')
        MSGS+=("🔴 配额看门狗:$CURRENT 周额度 ${WP}% / 5h ${HP}%,接力链没有周和 5h 均低于 ${WEEKLY_MAX}% 的可用 provider,请人工决定")
        ;;
    esac
  elif [ -n "$(pending_field action)" ]; then
    # 配额这次查不到，但上一轮寄存了动作 → 沿用寄存的动作，别因为一次网络抖动
    # 把「要切 provider」这件事悄悄丢掉。
    NEED_ACTION=$(pending_field action)
    NEED_PROVIDER=$(pending_field provider)
  fi

  # ============ 4. 回合在跑 → 寄存动作，不重启 ============
  # 轮换会话、切 provider 都以重启 cc-connect 收尾，而重启会直接杀掉正在跑的回合
  # （用户那条消息就永远等不到回复）。触发条件都落在磁盘上——死会话下一轮还是
  # 死的，手动切 provider 下一轮还能从 state 里识别到——所以推迟到回合结束后的
  # 下一轮处理，不会漏。
  PENDING_NEW="{}"
  if [ -n "$NEED_ACTION" ]; then
    PENDING_NEW=$(python3 -c '
import json, sys
print(json.dumps({"action": sys.argv[1], "provider": sys.argv[2]}, ensure_ascii=False))
' "$NEED_ACTION" "$NEED_PROVIDER" 2>/dev/null)
  fi

  if [ "$IN_FLIGHT" = "1" ] && [ -n "$NEED_ACTION" ]; then
    echo "$(date '+%F %T') current=$CURRENT turn-in-flight -> 本轮不轮换会话、不切 provider、不重启(动作已寄存,下轮执行)" >> "$LOG"
    # 被推迟的若是手动跨窗口族切 provider：state 继续记上一轮的 provider，
    # 否则下一轮会以为已经处理过，旧会话的上下文塞给小窗口模型会撑爆
    [ "$MANUAL_SWITCH" = "1" ] && STATE_PROVIDER="$PREV"
    save_state "$STATE_PROVIDER" "$PENDING_NOTIFY" "$PENDING_NEW"
    exit 0
  fi

  # ============ 5. 执行动作 ============
  case "$NEED_ACTION" in
    restart)
      # 上一轮动作已执行（配置已改 / 会话已轮换），只差把 daemon 重启起来
      RESTART=1
      ;;
    manual)
      # 手动跨窗口族切 provider → 老上下文塞给小窗口模型会撑爆，轮换会话
      python3 "$ROTATE" --apply --force >/dev/null 2>&1
      ROTATED=1
      RESTART=1
      MSGS+=("🔀 会话看门狗:检测到 provider 被手动切换 $PREV → $CURRENT(跨窗口族),已轮换会话防止上下文超窗")
      ;;
    rotate)
      python3 "$ROTATE" --apply >/dev/null 2>&1
      ROTATED=1
      RESTART=1
      MSGS+=("🩹 会话看门狗:检测到异常会话($UNHEALTHY),已自动轮换会话上下文(老会话可在 /list 里 /switch 找回)")
      ;;
    switch)
      NEXT="$NEED_PROVIDER"
      [ -n "$NEXT" ] || NEXT=""
      if [ -n "$NEXT" ]; then
        WP=$(echo "$DECISION" | awk '{print $3}')
        HP=$(echo "$DECISION" | awk '{print $4}')
        [ -n "$WP" ] || WP="?"
        [ -n "$HP" ] || HP="?"
        # 跨窗口族切换 → 必须轮换会话，否则老上下文撑爆新模型，压缩也救不回来
        if [ "$(family "$CURRENT")" != "$(family "$NEXT")" ]; then
          python3 "$ROTATE" --apply --force >/dev/null 2>&1
          ROTATED=1
          MSG="🔄 配额看门狗:$CURRENT 周额度 ${WP}% / 5h ${HP}%,已切到 $NEXT(跨窗口族,已轮换会话防止上下文超窗)"
        else
          MSG="🔄 配额看门狗:$CURRENT 周额度 ${WP}% / 5h ${HP}%,已自动切换到 $NEXT(同窗口族,上下文连续)"
        fi
        # 顺带把不健康会话也轮换了（切 provider 和修会话可以一起做）
        if [ -n "$UNHEALTHY" ]; then
          python3 "$ROTATE" --apply >/dev/null 2>&1
          ROTATED=1
          MSG="$MSG;🩹 同时轮换了异常会话($UNHEALTHY)"
        fi
        MSGS+=("$MSG")
        # 只替换第一处 provider = "..."（[projects.agent] 的当前 provider）
        perl -pi -e 'if (!$done && s/^(\s*)provider = "[^"]+"/$1provider = "'"$NEXT"'"/) { $done = 1 }' "$CONFIG"
        grep -m1 '^[[:space:]]*provider = "' "$CONFIG" | grep -q "\"$NEXT\"" || exit 1
        # state 记新 provider：否则下一轮会把这次接力误认成「手动跨窗口族切换」，
        # 再轮换 + 重启一次
        STATE_PROVIDER="$NEXT"
        RESTART=1
      fi
      ;;
  esac
fi

# ============ 6. 先落盘，再重启，最后通知 ============
MSG=""
[ ${#MSGS[@]} -gt 0 ] && { MSG=$(printf '%s; ' "${MSGS[@]}"); MSG=${MSG%; }; }
[ -z "${CC_FORCE_NOTIFY:-}" ] && [ -n "$MSG" ] && echo "$(date '+%F %T') current=$CURRENT ${DECISION:-HEALTH} rotated=$ROTATED" >> "$LOG"

if [ "$RESTART" = "1" ]; then
  # 重启前再确认一次：判定完之后到真正 restart 之间可能又来了新消息。
  # 这一步是「聊着聊着就不回复」的最后一道闸，判错就是直接杀掉用户正在等的回合。
  IN_FLIGHT2=$(python3 "$ROTATE" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("0"); raise SystemExit
print("1" if (d.get("activity") or {}).get("turn_in_flight") else "0")
' 2>/dev/null)
  if [ "$IN_FLIGHT2" = "1" ]; then
    echo "$(date '+%F %T') current=$CURRENT restart 前又来了新回合 -> 不重启,动作寄存到下一轮" >> "$LOG"
    # 动作已经执行掉了（配置已改 / 会话已轮换），这一轮只差重启 → 寄存 restart，
    # 下一轮回合一结束就补上重启，别让配置和实际跑的 provider 一直不一致。
    save_state "$STATE_PROVIDER" "$(merge_notify "$MSG")" '{"action":"restart","provider":""}'
    exit 0
  fi

  # 重启会连带杀掉本脚本，重启之后的事它一件也做不成：state（含寄存的通知
  # 和寄存的动作）和上面的决策日志必须在 kickstart 之前写完，通知由下一轮代发。
  # 动作已经执行掉了 → 寄存清空（否则下一轮会拿旧动作再切一次）。
  save_state "$STATE_PROVIDER" "$(merge_notify "$MSG")" "{}"
  if [ "$DRY_RUN" = "1" ]; then
    echo "$(date '+%F %T') current=$CURRENT DRY-RUN: 本应重启 cc-connect（provider=$STATE_PROVIDER, msg=$MSG）" >> "$LOG"
    exit 0
  fi
  launchctl kickstart -k "gui/$(id -u)/cc-connect" 2>/dev/null
  exit 0
fi

# 寄存的通知（上一轮重启前存下的）+ 本轮通知，依次发出
NOTIFY_LIST=()
[ -n "$PENDING_NOTIFY" ] && NOTIFY_LIST+=("$PENDING_NOTIFY")
[ -n "$MSG" ] && NOTIFY_LIST+=("$MSG")
[ ${#NOTIFY_LIST[@]} -gt 0 ] || { save_state "$STATE_PROVIDER" "" "$PENDING_NEW"; exit 0; }

# cc-connect 刚重启过时 api socket 会重建，等它起来再发通知。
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
  SEND_CMD=(cc-connect send --project "${CC_PROJECT:-edward-mac}" -s "$SESSION_KEY" -m)
else
  SEND_CMD=(cc-connect send --project "${CC_PROJECT:-edward-mac}" -m)
fi

for ONE in "${NOTIFY_LIST[@]}"; do
  echo "$ONE"
  if ! "${SEND_CMD[@]}" "$ONE" >>"$LOG" 2>&1; then
    echo "notification failed" >>"$LOG"
  fi
done

# 记录本轮 provider，供下一轮识别「手动切换」；通知已尝试发送，清掉寄存
save_state "$STATE_PROVIDER" "" "$PENDING_NEW"
