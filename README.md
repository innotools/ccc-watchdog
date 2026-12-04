# ccc-watchdog

[English](README.md) | [简体中文](README.zh-CN.md)

> A watchdog for [cc-connect](https://github.com/chenhg5/cc-connect): **quota relay + session self-healing**.
> It fixes the error nobody can find an answer for — `Prompt is too long · automatic compaction failed: API Error: The model has reached its context window limit.`

```
Symptom: every message you send in the Feishu / WeCom chat gets the same reply:
Prompt is too long · automatic compaction failed: API Error: The model has reached its context window limit.
```

Once it appears, **that session is dead for good** — no retry helps, because the "compact the history"
step itself fails.

---

## 1. Root cause: not a small model — a provider switch without a session switch

Three things have to line up:

**① cc-connect reuses one Claude Code session per chat (`--resume`)**
The history only grows. Claude Code's transcript file
(`~/.claude/projects/<project>/<session>.jsonl`) keeps getting bigger.

**② A quota watchdog swaps the provider in the middle of a session**
The common setup is a scheduled job: when the provider's weekly quota or 5-hour window runs out →
switch to the next provider → restart cc-connect.

**③ After the restart the old session keeps running**
cc-connect comes back with the same `agent_session_id` (`is_resume=true` in the log) and feeds the
**entire old context to a different model**.

So:

```
old session accumulated ~1M tokens of context under a [1M]-window model
        ↓  watchdog switches to a 200K-window model
new model receives a 1M-token prompt  →  over the limit
        ↓  Claude Code triggers auto-compaction
the compaction request must send the whole 1M-token history back  →  also over the limit
        ↓
compaction fails → the session dies permanently
```

Measured in the wild: a transcript grew to **131 MB / 268 turns**, after which every single message
returned nothing but that error.

### The key takeaway

> **When you switch provider across context-window families, you must rotate the session too.**
> Switching *within* a family (e.g. between `[1M]` accounts) can keep the session and stay continuous;
> switching *across* families (`[1M]` → 200K) needs a fresh session, or it will blow up.

And this only fires **when the provider changes** — everything works fine until quota runs out and
the watchdog swaps models, then every chat dies at once. Extremely hard to debug.

---

## 2. What's in the box

| File | Purpose |
|---|---|
| `bin/session-rotate.py` | **Session health check + rotation.** Detects whether the last assistant message in a transcript is a permanent API error (compaction failure / context overflow) → session is dead; or the transcript exceeds a size threshold → archive. Rotation = clear `agent_session_id` + clear history, moving the old id into `past_agent_session_ids` (cc-connect's `/switch` can still find it) |
| `bin/quota-watchdog.sh` | **Quota relay + activity gating.** When quota runs out → switch to the next provider; **cross-family switches rotate the session automatically**; while idle it doesn't query quota and doesn't switch; while a turn is in flight it doesn't switch |
| `hooks/session-context-carry.sh` | Optional Claude Code `SessionStart` hook: injects the tail of the previous session (≤6000 chars + topic summary) into a fresh session so context carries over after a model switch |

Plus two design decisions that matter more than the code (see [Design trade-offs](#7-design-trade-offs)):

- **Only cross-family switches rotate** — same-family switches keep the context continuous.
- **Idle means no quota work** — if you mostly work at the computer, polling quota while cc-connect is
  idle only burns the next provider's weekly quota and restarts cc-connect for nothing.

---

## 3. Install

### Requirements

- [cc-connect](https://github.com/chenhg5/cc-connect) (MIT) — required, because the watchdog reads its session state
- Claude Code
- zsh + python3
- Optional: a quota-query script (defaults to `balance.py` from
  [llm-quota](https://github.com/innotools/llm-quota); without it the watchdog still does
  session health checking, just no quota relay)

### One-shot install

```bash
git clone https://github.com/innotools/ccc-watchdog.git
cd ccc-watchdog
./install.sh
```

`install.sh` does three things:

1. copies `bin/*` into `~/.cc-connect/` (overwriting is fine)
2. generates `~/.cc-connect/watchdog.conf` from `config/watchdog.conf.example`
3. registers a cc-connect cron job (every 10 minutes by default)

### Manual install

```bash
cp bin/quota-watchdog.sh bin/session-rotate.py ~/.cc-connect/
cp config/watchdog.conf.example ~/.cc-connect/watchdog.conf
$EDITOR ~/.cc-connect/watchdog.conf          # fill in CHAIN / QUOTA_MAP

cc-connect cron add \
  --cron "*/10 * * * *" \
  --exec "$HOME/.cc-connect/quota-watchdog.sh" \
  --desc "cc-connect quota watchdog"
```

### Optional: the context-carry hook

```bash
mkdir -p ~/.claude/hooks
cp hooks/session-context-carry.sh ~/.claude/hooks/
chmod +x ~/.claude/hooks/session-context-carry.sh
```

Register it in `~/.claude/settings.json`:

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

## 4. Configuration

`~/.cc-connect/watchdog.conf` (see `config/watchdog.conf.example`):

```sh
# Quota relay chain: provider aliases as they appear in cc-connect's config.toml
# Put the [1M] family first — same-family switches keep the session continuous.
CHAIN=(minimax-a minimax-b minimax-c provider-d)

# provider alias → provider name returned by the quota query script
QUOTA_MAP="minimax-a=MiniMax - A;minimax-b=MiniMax - B"

WEEKLY_MAX=95          # switch when the weekly window is this used
H5_MAX=95              # switch when the 5h window is this used
ACTIVE_WINDOW_MIN=15   # idle for this long → stop querying quota / switching
CTX_MAX_MB=40          # archive transcripts larger than this
```

Environment variables override the config (handy for one-off tweaks):

| Variable | Effect |
|---|---|
| `CC_HOME` | cc-connect data dir (default `~/.cc-connect`) |
| `CC_CHAIN_OVERRIDE` | temporarily use a different relay chain |
| `CC_ACTIVE_WINDOW_MIN` | activity-gating window (minutes) |
| `CC_CTX_MAX_MB` | transcript size limit |
| `CC_BALANCE_CMD` | path to the quota query script |
| `CC_WORK_DIR` | Claude Code working dir (determines where transcripts live) |
| `CC_FORCE_NOTIFY=1` | send one test notification, without switching or rotating |

---

## 5. Verify

```bash
# session health check (read-only, prints JSON)
python3 ~/.cc-connect/session-rotate.py

# dry run the watchdog (should be completely silent when healthy)
zsh ~/.cc-connect/quota-watchdog.sh

# test the notification path
CC_FORCE_NOTIFY=1 zsh ~/.cc-connect/quota-watchdog.sh
```

The watchdog log lives at `~/.cc-connect/quota-watchdog.log`.

---

## 6. FAQ

**Q: still seeing `Prompt is too long`?**
A: send `/new` (a built-in cc-connect command) to start a fresh session — it takes effect immediately.
The watchdog will also rotate it on its next cycle.

**Q: why doesn't Claude Code's auto-compaction save it?**
A: the compaction request itself has to send the whole history back. If the history is already over
the limit, the compaction request is even bigger — a deadlock Claude Code cannot escape. The only way
out is a new session.

**Q: will I lose context all the time?**
A: only in two cases: ① a cross-window-family provider switch ② the session already errored out.
Same-family switches and normal usage never rotate anything.

**Q: won't the watchdog restart interrupt a running task?**
A: it would, which is why there's a guard: while a turn is in flight, the watchdog skips the switch.

**Q: is this useful without cc-connect?**
A: `session-rotate.py` depends on cc-connect's session state files, so no. But the root-cause analysis
(switch provider ⇒ switch session) holds for any setup that combines session reuse with multiple
providers.

---

## 7. Design trade-offs

**Why not "rotate on every switch"?**
Simplest and safest, but the quota relay switches every few hours (each vendor's weekly quota burns
in turn), and rotating every time would throw away the context each time. Rotating only across
families keeps continuity where it's safe.

**Why skip quota checks while idle?**
Querying quota is cheap (a few seconds of network), but the **switch** is not: switching while you're
away burns the next provider's weekly quota for nothing (a weekly quota that goes unused is wasted),
and it restarts cc-connect. Benefit ≈ 0, cost is real.

**Why archive transcripts instead of deleting them?**
Two reasons: ① Claude Code's `SessionStart` hook parses the most recent transcript with `jq`, so a
131 MB file makes every startup slow; ② the "tail of the previous session" it injects is all error
noise if the session died. Archiving into `~/.cc-connect/archive/transcripts/` fixes both, and no
history is lost.

---

## 8. See also

- **[llm-quota](https://github.com/innotools/llm-quota)** — the quota-query script this watchdog
  consumes: how much is left on every Claude provider you have configured (5h / weekly / MCP
  monthly windows, plus top-up balance).

---

## 9. Relationship to upstream cc-connect

This project is a **companion tool** for cc-connect. It doesn't change a single line upstream — it
only reads cc-connect's session state files and calls its CLI. Upstream is MIT; this project is MIT too.

Upstream currently has no equivalent feature (quota relay / session self-healing). If you find it
useful, feel free to open an issue on
[chenhg5/cc-connect](https://github.com/chenhg5/cc-connect) recommending this project.

---

## License

MIT
