#!/bin/bash
# SessionStart hook：新会话启动时，若同项目下刚结束一个近期会话
# （例如 cc-connect 切 provider 后重启 Claude 子进程），自动把上一会话结尾的
# 对话内容注入上下文，实现切换大模型后「接上文」。
#
# 输入 (stdin): {"session_id","transcript_path","cwd","hook_event_name","source"}
# 输出: {"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"..."}}
# 静默退出 = 不注入任何内容。
#
# 注册方式（~/.claude/settings.json）：
#   {"hooks":{"SessionStart":[{"hooks":[{"type":"command",
#     "command":"$HOME/.claude/hooks/session-context-carry.sh"}]}]}}

# ===== 可调参数 =====
WINDOW_MIN="${CC_CARRY_WINDOW_MIN:-240}"   # 上一会话在 N 分钟内活跃过才注入（默认 4 小时）
MAX_CHARS="${CC_CARRY_MAX_CHARS:-6000}"    # 注入正文最大字符数
MSG_CHARS="${CC_CARRY_MSG_CHARS:-600}"      # 单条消息截断长度
# ====================

command -v jq >/dev/null 2>&1 || exit 0

input=$(cat)

# 只在全新启动（startup）时注入；resume/clear/compact 本身已带上下文
source=$(printf '%s' "$input" | jq -r '.source // empty' 2>/dev/null)
[ "$source" = "startup" ] || exit 0

# 项目目录：优先用当前 transcript 所在目录（存在时）；SessionStart 时当前 transcript
# 可能还没落盘（daemon/stream-json spawn 模式必然如此），此时从 cwd 推导
transcript=$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)
cwd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
  dir=$(dirname "$transcript")
elif [ -n "$cwd" ]; then
  dir="$HOME/.claude/projects/$(printf '%s' "$cwd" | sed 's|/|-|g')"
else
  exit 0
fi
[ -d "$dir" ] || exit 0

# 找同目录下最近修改的另一个 transcript（按 session_id 排除自身，比文件名可靠）
sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
prev=""
for f in "$dir"/*.jsonl; do
  [ -f "$f" ] || continue
  [ -n "$sid" ] && [ "${f##*/}" = "${sid}.jsonl" ] && continue
  if [ -z "$prev" ] || [ "$f" -nt "$prev" ]; then
    prev="$f"
  fi
done
[ -n "$prev" ] || exit 0

# 时间窗校验：上一会话太久远就不是「切换衔接」场景
now=$(date +%s)
mtime=$(stat -f %m "$prev" 2>/dev/null || stat -c %m "$prev" 2>/dev/null) || exit 0
[ $((now - mtime)) -le $((WINDOW_MIN * 60)) ] || exit 0

# 若上一会话有 compact 摘要，优先取用（fromjson? 容忍半截行/并发写入）
topic=$(jq -R -r 'fromjson? | select(.type=="summary") | .summary' "$prev" 2>/dev/null | tail -1)

# 提取上一会话结尾的 user/assistant 文本消息（fromjson? 容忍半截行/并发写入）
body=$(jq -R -r --argjson limit "$MSG_CHARS" '
  fromjson?
  | select((.isMeta // false) == false)
  | select(.type == "user" or .type == "assistant")
  | . as $e
  | (if ((.message.content // "") | type) == "string" then .message.content
     elif ((.message.content // "") | type) == "array" then
       ([.message.content[]? | select(.type == "text") | .text] | join("\n"))
     else "" end)
  | select(length > 0)
  | select(startswith("<system-reminder>") | not)
  | select(startswith("<command-name>") | not)
  | select(startswith("<local-command") | not)
  | "[\($e.type)] " + (.[0:$limit])
' "$prev" 2>/dev/null)

[ -n "$body" ] || exit 0
body=$(printf '%s' "$body" | tail -c "$MAX_CHARS")

ctx="【自动衔接 · 模型切换/重启】检测到本会话是新起的，上一个会话刚结束不久。以下是从其 transcript 摘录的结尾对话，用于衔接上文。若与当前话题无关请忽略："
[ -n "$topic" ] && ctx="$ctx
话题摘要: $topic"
ctx="$ctx
<previous-conversation>
$body
</previous-conversation>"

jq -n --arg ctx "$ctx" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
