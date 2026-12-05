# ccc-watchdog

[English](README.md) | [简体中文](README.zh-CN.md)

> cc-connect 的看门狗：**配额接力 + 会话自愈**。
> 解决那个搜不到答案的报错 —— `Prompt is too long · automatic compaction failed: API Error: The model has reached its context window limit.`

```
现象：飞书/企微里跟 cc-connect 聊天，无论发什么，都只回这一句
Prompt is too long · automatic compaction failed: API Error: The model has reached its context window limit.
```

一旦出现，**这个会话就彻底死了** —— 任何重试都没用，因为连"压缩历史"这一步本身都会失败。

---

## 一、根因：不是模型太小，是「换模型时没换会话」

三个要素叠加：

**① cc-connect 每个聊天会话复用同一个 Claude Code session（`--resume`）**
历史只增不减。Claude Code 的 transcript 文件（`~/.claude/projects/<项目>/<session>.jsonl`）会一直涨。

**② 配额看门狗会中途换 provider**
常见用法是挂一个定时任务：provider 的周配额或 5h 窗口用满 → 自动切到下一个 provider → 重启 cc-connect。

**③ 重启后老会话继续跑**
cc-connect 重启会带着原来的 `agent_session_id` 继续（日志里 `is_resume=true`），**老上下文原封不动塞给新模型**。

于是：

```
老会话在 [1M] 窗口的模型下攒了 1M token 上下文
        ↓  看门狗切到 200K 窗口的模型
新模型收到 1M token 的 prompt  → 直接超限
        ↓  Claude Code 触发自动压缩
压缩请求本身也要把整份 1M 历史发回去 → 同样超限
        ↓
压缩失败 → 会话永久死
```

实测数据：一次事故里会话 transcript 涨到 **131MB / 268 轮**，此后每条消息都只返回上面那句报错。

### 关键推论

> **跨窗口族切 provider，必须同时轮换会话。**
> 同窗口族内切换（比如 `[1M]` 账号之间）可以保留会话，上下文连续；
> 跨族切换（`[1M]` → 200K）必须新建会话，否则必炸。

而且这个坑**只在换 provider 时触发** —— 平时用得好好的，突然某天配额一满就全线死掉，非常难查。

---

## 二、三个组件

| 文件 | 作用 |
|---|---|
| `bin/session-rotate.py` | **会话体检 + 轮换**。检测 transcript 尾部最后一条 assistant 消息是否为永久性 API 错误（压缩失败/超窗）→ 判定会话已死；或体积超阈值 → 归档。轮换 = 清 `agent_session_id` + 清 history，旧 id 挪进 `past_agent_session_ids`（cc-connect 的 `/switch` 仍可找回） |
| `bin/quota-watchdog.sh` | **配额接力 + 回合门控**。配额用满 → 切下一个 provider；**跨窗口族切换时自动轮换会话**；配额随时可查（只读，不烧额度）；回合正在跑时不动手，动作寄存到下一轮 |
| `hooks/session-context-carry.sh` | 可选的 Claude Code `SessionStart` hook：新会话启动时把上一会话结尾（≤6000 字 + 话题摘要）注入上下文，实现切模型后"接上文" |

另有 `bin/` 之外的关键设计（见下文「设计取舍」）：

- **跨窗口族才轮换**：同族切换保留上下文，避免每换一次 provider 就丢上下文。
- **回合门控 + 动作寄存**：任何要重启 cc-connect 的动作（切 provider / 轮换会话），先确认没有回合正在跑；在跑就把动作寄存进 `state.pending`，下一轮立刻补上 —— 既不打断正在跑的回合，也不会把动作丢掉。
- **配额随时可查**：配额查询是只读的（读各家 dashboard 的用量），不消耗任何额度，所以哪怕你一直在聊也照查 —— 否则「一直聊 → 永远查不到 → 配额打满时模型直接死给你看」。
- **重启前二次确认**：判定完到真重启之间还有几百毫秒，这中间可能又来了新消息 → 重启前再查一次，仍在跑就改成寄存、下一轮再执行。

---

## 三、安装

### 依赖

- [cc-connect](https://github.com/chenhg5/cc-connect)（MIT）—— 必须，因为它读 cc-connect 的会话状态文件
- Claude Code
- zsh + python3
- 可选：配额查询脚本（默认指向 [llm-quota](https://github.com/innotools/llm-quota) 的 `balance.py`；没有它的话，看门狗只做会话健康检查，不做配额接力）

### 一键安装

```bash
git clone https://github.com/innotools/ccc-watchdog.git
cd ccc-watchdog
./install.sh
```

`install.sh` 做三件事：

1. 复制 `bin/*` 到 `~/.cc-connect/`（可覆盖）
2. 生成 `~/.cc-connect/watchdog.conf`（从 `config/watchdog.conf.example` 复制）
3. 注册 cc-connect 的 cron 任务（默认每 10 分钟一次）

### 手动安装

```bash
cp bin/quota-watchdog.sh bin/session-rotate.py ~/.cc-connect/
cp config/watchdog.conf.example ~/.cc-connect/watchdog.conf
$EDITOR ~/.cc-connect/watchdog.conf          # 填 provider 名单与配额映射

cc-connect cron add \
  --cron "*/10 * * * *" \
  --exec "$HOME/.cc-connect/quota-watchdog.sh" \
  --desc "cc-connect 配额看门狗"
```

### 顺手装上上下文衔接 hook（可选）

```bash
mkdir -p ~/.claude/hooks
cp hooks/session-context-carry.sh ~/.claude/hooks/
chmod +x ~/.claude/hooks/session-context-carry.sh
```

在 `~/.claude/settings.json` 里注册：

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [{ "type": "command", "command": "$HOME/.claude/hooks/session-context-carry.sh" }] }
    ]
  }
}
```

---

## 四、配置

`~/.cc-connect/watchdog.conf`（见 `config/watchdog.conf.example`）：

```sh
# 配额接力链：cc-connect config.toml 里的 provider 别名
# 把 [1M] 窗口族放前面（同族切换保留上下文）
CHAIN=(minimax-a minimax-b minimax-c provider-d)

# provider 别名 → 配额查询脚本返回的 provider 名
QUOTA_MAP="minimax-a=MiniMax - A;minimax-b=MiniMax - B"

WEEKLY_MAX=95          # 周配额用满即切换
H5_MAX=95              # 5h 窗口用满即切换
CTX_MAX_MB=40          # transcript 超过多少 MB 归档
```

环境变量也可以覆盖（方便临时调整）：

| 变量 | 作用 |
|---|---|
| `CC_HOME` | cc-connect 数据目录（默认 `~/.cc-connect`） |
| `CC_CHAIN_OVERRIDE` | 临时换一条接力链 |
| `CC_CTX_MAX_MB` | transcript 体积上限 |
| `CC_BALANCE_CMD` | 配额查询脚本路径 |
| `CC_WORK_DIR` | Claude Code 工作目录（决定 transcript 在哪） |
| `CC_FORCE_NOTIFY=1` | 只发一条通知自检，不切换不轮换 |
| `CC_DRY_RUN=1` | 只决策不重启（调试用：打印决策，不动 daemon） |
| `CC_LOG_PATH` | cc-connect 日志路径（用来判断回合是否在跑） |
| `CC_LOG_TAIL_BYTES` | 判断回合时读取的日志尾部大小（默认 4MB） |
| `CC_TURN_MAX_MIN` | 单个回合超过多少分钟算陈旧（默认 20，失败的回合不写 turn complete） |
| `CC_TRANSCRIPT_FRESH_SEC` | transcript 最近被写过 = 回合进行中（默认 90 秒） |
| `CC_WATCHDOG_LOG` / `CC_STATE_FILE` | 看门狗日志 / 状态文件路径 |

---

## 五、验证

```bash
# 会话体检（只读，打印 JSON）
python3 ~/.cc-connect/session-rotate.py

# 看门狗干跑一次（健康时应当完全静默）
zsh ~/.cc-connect/quota-watchdog.sh

# 通知链路自检
CC_FORCE_NOTIFY=1 zsh ~/.cc-connect/quota-watchdog.sh
```

看门狗的日志在 `~/.cc-connect/quota-watchdog.log`。

---

## 六、常见问题

**Q：还是报 `Prompt is too long` 怎么办？**
A：先发一条 `/new`（cc-connect 内建命令）新建会话。watchdog 会在下个周期自动轮换，但 `/new` 立刻生效。

**Q：为什么 Claude Code 的自动压缩没救回来？**
A：压缩请求本身需要把整份历史发回去。历史已经超窗了，压缩请求只会更大 —— 这是一个"死锁"，Claude Code 自己也救不回来，只能新建会话。

**Q：会不会动不动就丢上下文？**
A：只在两种情况下轮换：① 跨窗口族切 provider ② 会话真的已经报错死掉。同族切换和日常使用都不动。

**Q：watchdog 重启 cc-connect 会打断我正在跑的任务吗？**
A：不会了。三道闸：① 判定「回合在跑」按 session 分别追踪（飞书/企微各算各的），判定错就把正在跑的回合杀了 —— 所以宁可判成「在跑」；② 重启前再查一次，确认这几百毫秒里没来新消息；③ 确认在跑就把动作寄存到 `state.pending`，下一轮回合结束立刻补上。

（2026-12-05 之前没有这些：看门狗每 10 分钟杀一次 daemon，正在跑的回合被带走，表现为「发过去了，等半天没动静」。复盘见下。）

**Q：不用 cc-connect 的话这套有用吗？**
A：`session-rotate.py` 依赖 cc-connect 的会话状态文件，其他场景不适用。但根因分析（换 provider 时必须换会话）对任何"复用 session + 多 provider"的场景都成立。

---

## 七、设计取舍

**为什么不做"每次切换都轮换"？**
最简单也最安全，但配额接力每几小时就会切一次（各家周配额轮流烧），每切一次丢一次上下文，太浪费。改成"只跨族才轮换"，同族切换保留连续性。

**为什么改成随时查配额？**
以前只在空闲时查，理由是"查了也没用还烧额度"。错在两处：一是配额查询其实是**只读**的（读各家 dashboard 的用量），不消耗任何额度；二是空闲时反而不该查 —— 因为**切换**才有副作用（白白烧下一个 provider 的周额度 + 重启打断会话），而切换的前置条件恰恰是"没有回合在跑"。现在查询随时做，切换只在必要时做，两件事解耦。

**为什么 transcript 要归档而不是删？**
两件事：一是 Claude Code 的 `SessionStart` hook 会全量 `jq` 解析最近一个 transcript，131MB 的文件会让每次启动都变慢；二是 hook 注入的"上一会话结尾"如果全是报错噪音，新会话一开始就是脏上下文。归档到 `~/.cc-connect/archive/transcripts/` 两个问题一起解决，且历史不丢。

---

## 八、真实事故复盘（2026-12-05）

看门狗自己把用户「聊着聊着就不回复」的回合杀了。三个连环坑，一个套一个：

1. **判定「回合在跑」只看日志最后一个事件** —— 飞书和企微两个聊天同时在用时，A 的开跑会被 B 的结束盖掉 → 误判空闲 → 杀 A 正在跑的回合。
2. **看门狗被自己触发的重启杀掉** —— 它是 cc-connect 的 cron 子进程，`launchctl kickstart -k` 重启 daemon 时会连带把它杀掉 → 重启之后才写的 state 全丢 → 下一轮又判定成"手动跨窗口族切换" → 又轮换 + 又重启 → 死循环。
3. **空闲门控把配额查询也饿死了** —— 回合在跑 → 不查配额；空闲超过 15 分钟 → 也不查。你只要连续聊天，minimax 到了 95% 也切不出去，等停下来那一次请求直接撞死模型。

修法（三层）：

- 回合判定**按 session 分别追踪**，daemon 重启事件清空全部，另加 transcript 写入时间兜底；失败的回合不写 turn complete 会把会话永久卡在"在跑"，所以加了 20 分钟陈旧上限。
- 三个会重启 daemon 的动作（轮换会话 / 手动切 provider / 配额接力）**全部先判回合在跑**；在跑就把动作寄存进 `state.pending`，下一轮补上 —— 动作不能因为"本轮不做"就丢。
- **重启前二次确认**，判定完到真重启之间的几百毫秒可能又来了新消息。
- 配额查询改成**只读随时可查**（不烧额度），查询和切换解耦。

验证方式：8 个状态机用例（空闲切 / 在跑不切 / 手动跨族切 / 会话不健康 / 二次确认拦下 / 延后后补重启）+ 实盘跑 12 小时，daemon PID 全程没变。

---

## 九、相关项目

- **[llm-quota](https://github.com/innotools/llm-quota)** — 看门狗消费的配额查询脚本：
  你配置的每家大模型 provider 还剩多少（5h / 周 / MCP 月度窗口 + 充值余额）。

---

## 十、与上游 cc-connect 的关系

本项目是 cc-connect 的**周边工具**，不改上游一行代码，只读它的会话状态文件、调用它的 CLI。上游是 MIT，本项目同样 MIT。

上游仓库里目前没有类似功能（配额接力 / 会话自愈）。如果你觉得有用，欢迎给 [chenhg5/cc-connect](https://github.com/chenhg5/cc-connect) 提 issue 推荐本项目。

---

## License

MIT
