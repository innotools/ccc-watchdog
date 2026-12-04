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
| `bin/quota-watchdog.sh` | **配额接力 + 活动门控**。配额用满 → 切下一个 provider；**跨窗口族切换时自动轮换会话**；空闲时不查配额不切换；回合正在跑时不切换 |
| `hooks/session-context-carry.sh` | 可选的 Claude Code `SessionStart` hook：新会话启动时把上一会话结尾（≤6000 字 + 话题摘要）注入上下文，实现切模型后"接上文" |

另有 `bin/` 之外的两个关键设计（见下文「设计取舍」）：

- **跨窗口族才轮换**：同族切换保留上下文，避免每换一次 provider 就丢上下文。
- **活动门控**：你主要在电脑前用，cc-connect 空闲时查配额只有副作用（照烧下一个 provider 的周额度 + 重启打断会话）。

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
ACTIVE_WINDOW_MIN=15   # 空闲多久后不再查配额/切换
CTX_MAX_MB=40          # transcript 超过多少 MB 归档
```

环境变量也可以覆盖（方便临时调整）：

| 变量 | 作用 |
|---|---|
| `CC_HOME` | cc-connect 数据目录（默认 `~/.cc-connect`） |
| `CC_CHAIN_OVERRIDE` | 临时换一条接力链 |
| `CC_ACTIVE_WINDOW_MIN` | 活动门控窗口（分钟） |
| `CC_CTX_MAX_MB` | transcript 体积上限 |
| `CC_BALANCE_CMD` | 配额查询脚本路径 |
| `CC_WORK_DIR` | Claude Code 工作目录（决定 transcript 在哪） |
| `CC_FORCE_NOTIFY=1` | 只发一条通知自检，不切换不轮换 |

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
A：会。所以加了"回合正在跑 → 本轮不切换"的守卫。

**Q：不用 cc-connect 的话这套有用吗？**
A：`session-rotate.py` 依赖 cc-connect 的会话状态文件，其他场景不适用。但根因分析（换 provider 时必须换会话）对任何"复用 session + 多 provider"的场景都成立。

---

## 七、设计取舍

**为什么不做"每次切换都轮换"？**
最简单也最安全，但配额接力每几小时就会切一次（各家周配额轮流烧），每切一次丢一次上下文，太浪费。改成"只跨族才轮换"，同族切换保留连续性。

**为什么空闲时不查配额？**
查配额本身很便宜（几秒网络请求），但**切换**有副作用：不在线的时候切 provider，等于白白消耗下一个 provider 的周额度（周配额不用就作废），还要重启 cc-connect。收益 ≈ 0，副作用实在。

**为什么 transcript 要归档而不是删？**
两件事：一是 Claude Code 的 `SessionStart` hook 会全量 `jq` 解析最近一个 transcript，131MB 的文件会让每次启动都变慢；二是 hook 注入的"上一会话结尾"如果全是报错噪音，新会话一开始就是脏上下文。归档到 `~/.cc-connect/archive/transcripts/` 两个问题一起解决，且历史不丢。

---

## 八、相关项目

- **[llm-quota](https://github.com/innotools/llm-quota)** — 看门狗消费的配额查询脚本：
  你配置的每家大模型 provider 还剩多少（5h / 周 / MCP 月度窗口 + 充值余额）。

---

## 九、与上游 cc-connect 的关系

本项目是 cc-connect 的**周边工具**，不改上游一行代码，只读它的会话状态文件、调用它的 CLI。上游是 MIT，本项目同样 MIT。

上游仓库里目前没有类似功能（配额接力 / 会话自愈）。如果你觉得有用，欢迎给 [chenhg5/cc-connect](https://github.com/chenhg5/cc-connect) 提 issue 推荐本项目。

---

## License

MIT
