#!/usr/bin/env python3
"""session-rotate.py — cc-connect 会话健康检查 + 轮换

为什么需要它：
  cc-connect 每个聊天会话复用同一个 Claude Code session（--resume），历史只增不减。
  当 provider 被配额看门狗切到「窗口更小」的模型时，攒下来的上下文直接超新模型窗口；
  而 Claude Code 的自动压缩请求本身也要把整份历史发回去 → 压缩请求同样超限 →
  压缩失败 → 会话永久死，之后每条消息都只返回：

      Prompt is too long · automatic compaction failed:
      API Error: The model has reached its context window limit.

本脚本做两件事：
  1) 健康检查：扫活跃 session 绑定的 transcript，发现
     a) 最后一条 assistant 消息是永久性 API 错误（压缩失败 / 超窗）  → dead-session
     b) transcript 体积超阈值（会拖慢 SessionStart hook 的全量解析）   → oversize
     → 判定为「不健康」
  2) 轮换：把不健康 session 的 agent_session_id 清空、history 清零，
     旧 id 挪进 past_agent_session_ids（cc-connect 的 /switch 仍可找回），
     超大 transcript 归档到 archive 目录。

用法：
  session-rotate.py                # 只体检，打印 JSON，不改动
  session-rotate.py --apply        # 体检 + 轮换不健康 session
  session-rotate.py --apply --force # 无视体检结果，强制轮换全部活跃 session

环境变量：
  CC_HOME          cc-connect 数据目录（默认 ~/.cc-connect）
  CC_SESSION_DIR   会话状态文件目录（默认 $CC_HOME/sessions）
  CC_ARCHIVE_DIR   transcript 归档目录（默认 $CC_HOME/archive/transcripts）
  CC_CONFIG        cc-connect 配置文件（默认 $CC_HOME/config.toml）
  CC_WORK_DIR      Claude Code 的工作目录（默认读配置文件里的 work_dir，再默认当前用户 home）
  CC_PROJECT_DIR   Claude Code transcript 目录（默认 ~/.claude/projects/<编码后的 work_dir>）
  CC_CTX_MAX_MB    transcript 体积上限 MB（默认 40）
  CC_ROTATE_GRACE_MIN  新建会话宽限期分钟（默认 15，避免刚 spawn 的会话被误杀）
"""
import argparse
import json
import os
import re
import shutil
import sys
from datetime import datetime, timezone
from pathlib import Path

HOME = Path.home()
CC_HOME = Path(os.environ.get("CC_HOME") or (HOME / ".cc-connect"))
CONFIG = Path(os.environ.get("CC_CONFIG") or (CC_HOME / "config.toml"))
SESSION_DIR = Path(os.environ.get("CC_SESSION_DIR") or (CC_HOME / "sessions"))
ARCHIVE_DIR = Path(os.environ.get("CC_ARCHIVE_DIR") or (CC_HOME / "archive" / "transcripts"))

CTX_MAX_MB = int(os.environ.get("CC_CTX_MAX_MB", "40"))
# 永久性错误签名：命中即判定会话已死（可恢复的 429/403 不算）
DEAD_SIGNATURES = ("automatic compaction failed", "context window limit")
# 只扫 transcript 尾部这么多字节找最后一条 assistant 消息
TAIL_BYTES = 2 * 1024 * 1024
# 新建会话宽限期：刚 spawn 的 session transcript 可能还没落盘，别误判
GRACE_MIN = int(os.environ.get("CC_ROTATE_GRACE_MIN", "15"))
LOG_PATH = Path(os.environ.get("CC_LOG_PATH") or (HOME / "Library" / "Logs" / "cc-connect.log"))
# 判定「回合在跑」用的日志尾部字节数。必须够大，否则回合开跑的那行会被挤出窗口
# → 误判成空闲 → 看门狗把正在跑的回合杀掉。
LOG_TAIL_BYTES = int(os.environ.get("CC_LOG_TAIL_BYTES", str(4 * 1024 * 1024)))
# 单个回合超过这个分钟数还没结束 → 视为陈旧（失败的回合不会写 turn complete，
# 不设上限的话一次失败就会把 session 永久卡在「在跑」，看门狗从此再不切 provider，
# 配额打满时模型直接死给你看）。实测正常回合 7s~3min，20min 已经很宽松。
TURN_MAX_MIN = int(os.environ.get("CC_TURN_MAX_MIN", "20"))
# transcript 最近被写过 → agent 正在输出（回合进行中的独立信号，不依赖日志）。
TRANSCRIPT_FRESH_SEC = int(os.environ.get("CC_TRANSCRIPT_FRESH_SEC", "90"))


def _read_work_dir():
    """Claude Code 的工作目录：环境变量 > cc-connect 配置里的 work_dir > 当前用户 home。"""
    wd = os.environ.get("CC_WORK_DIR")
    if wd:
        return wd
    if CONFIG.exists():
        try:
            for line in CONFIG.read_text().splitlines():
                s = line.strip()
                if s.startswith("work_dir"):
                    val = s.split("=", 1)[1].strip().strip('"')
                    if val:
                        return val
        except OSError:
            pass
    return str(HOME)


def project_dir():
    """Claude Code transcript 目录：~/.claude/projects/<work_dir 里 / 换成 ->"""
    override = os.environ.get("CC_PROJECT_DIR")
    if override:
        return Path(override)
    return HOME / ".claude" / "projects" / _read_work_dir().replace("/", "-")


def last_assistant_message(path: Path):
    """取 transcript 最后一条有文本的 assistant 消息（倒序扫尾部）。"""
    try:
        size = path.stat().st_size
        with path.open("rb") as f:
            f.seek(max(0, size - TAIL_BYTES))
            if size > TAIL_BYTES:
                f.readline()  # 丢弃可能被截断的首行
            lines = f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None
    for line in reversed(lines):
        line = line.strip()
        if not line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            continue
        if d.get("type") != "assistant":
            continue
        msg = d.get("message") or {}
        content = msg.get("content")
        if isinstance(content, str):
            text = content
        elif isinstance(content, list):
            text = "".join(c.get("text", "") for c in content if isinstance(c, dict))
        else:
            text = ""
        if text.strip():
            return {"text": text,
                    "api_error": bool(d.get("isApiErrorMessage")),
                    "error": d.get("error")}
    return None


def load_session_files():
    if not SESSION_DIR.exists():
        return []
    return [p for p in sorted(SESSION_DIR.glob("*.json")) if p.is_file()]


def _log_ts(line):
    """从日志行取时间戳（结构化 time= 与 Go 标准输出 2026/12/05 11:20:01 两种）。"""
    m = re.search(r"time=(\d{4}-\d\d-\d\dT[\d:.+]+)", line)
    if m:
        try:
            return datetime.fromisoformat(m.group(1))
        except Exception:
            return None
    m = re.search(r"^(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d)", line)
    if m:
        try:
            return datetime.strptime(m.group(1), "%Y/%m/%d %H:%M:%S").astimezone()
        except Exception:
            return None
    return None


def _sessions_in_flight():
    """回放日志里的回合生命周期事件，返回「正在跑回合」的 session id 集合。

    事件（都带 session= 字段，按 session 分别追踪）：
      processing message / processing queued message → 该 session 有回合开跑
      turn complete                                  → 该 session 回合结束
    daemon 级事件（shutting down / claudeSession 进程退出）→ 所有在跑的回合都没了。

    为什么按 session 分别追踪：多聊天（飞书 + 企微）时，「取最后一个事件」会把
    A 聊天的开跑事件和 B 聊天的结束事件混在一起，误判成空闲 → 看门狗把 A 正在跑
    的回合杀掉——这正是「聊着聊着就不回复」的直接死因。
    """
    events = {}   # session id -> "start" / "done"
    try:
        size = LOG_PATH.stat().st_size
        with LOG_PATH.open("rb") as fh:
            fh.seek(max(0, size - LOG_TAIL_BYTES))
            tail = fh.read().decode("utf-8", "replace")
    except OSError:
        return set()

    now = datetime.now(timezone.utc)
    for line in tail.splitlines():
        ts = _log_ts(line)
        if ts is not None:
            if ts.tzinfo is None:
                ts = ts.replace(tzinfo=timezone.utc)
            if (now - ts).total_seconds() > TURN_MAX_MIN * 60:
                continue     # 太老的事件不参与判定（陈旧回合不算在跑）
        kind = None
        if 'msg="processing message"' in line or 'msg="processing queued message"' in line:
            kind = "start"
        elif 'msg="turn complete"' in line:
            kind = "done"
        elif ("shutting down..." in line
                or "claudeSession: process failed" in line
                or "claudeSession: exited cleanly after stdin close" in line):
            events.clear()      # daemon 重启 / agent 进程退出 → 所有回合都没了
            continue
        if kind is None:
            continue
        m = re.search(r"session=(\S+)", line)
        if not m:
            events.clear()      # 认不出 session 的回合事件 → 保守当作全都不在跑
            continue
        events[m.group(1)] = kind
    return {sid for sid, kind in events.items() if kind == "start"}


def _transcript_fresh(now):
    """活跃 session 的 transcript 最近被写过 → agent 正在输出（回合进行中）。

    这是不依赖日志的独立信号：日志被截断/轮转/格式变化时仍能兜住「回合在跑」。
    """
    pdir = project_dir()
    for f in load_session_files():
        try:
            d = json.loads(f.read_text())
        except Exception:
            continue
        for s in (d.get("sessions") or {}).values():
            aid = s.get("agent_session_id") or ""
            if not aid:
                continue
            try:
                mt = (pdir / f"{aid}.jsonl").stat().st_mtime
            except OSError:
                continue
            if now.timestamp() - mt <= TRANSCRIPT_FRESH_SEC:
                return True
    return False


def activity():
    """cc-connect 活动状态：最近一次活动时间 + 是否有回合正在跑。

    活动时间取 sessions 的 updated_at（最后一次回合完成）与 cc-connect 日志 mtime
    的较晚者；回合在跑 = 日志按 session 回放后仍有「开跑但没结束」的 session，
    或活跃 transcript 最近刚被写过。两个信号都偏保守（宁可判成在跑，也不误判空闲），
    因为误判空闲的代价是直接杀掉用户正在等的回合。
    """
    last = None
    for f in load_session_files():
        try:
            d = json.loads(f.read_text())
        except Exception:
            continue
        for s in (d.get("sessions") or {}).values():
            upd = s.get("updated_at") or ""
            try:
                ts = datetime.fromisoformat(upd)
            except Exception:
                continue
            if ts.tzinfo is None:
                ts = ts.replace(tzinfo=timezone.utc)
            if last is None or ts > last:
                last = ts

    try:
        lm = datetime.fromtimestamp(LOG_PATH.stat().st_mtime, timezone.utc)
        if last is None or lm > last:
            last = lm
    except OSError:
        pass

    now = datetime.now(timezone.utc)
    inflight = _sessions_in_flight()
    in_flight = bool(inflight) or _transcript_fresh(now)

    return {"last_activity": last.isoformat() if last else None,
            "minutes_since_activity": round((now - last).total_seconds() / 60, 1)
            if last else None,
            "turn_in_flight": in_flight,
            "inflight_sessions": sorted(inflight)}


def check():
    """体检所有 session，返回报告。"""
    pdir = project_dir()
    now = datetime.now(timezone.utc)
    report = []
    for f in load_session_files():
        try:
            d = json.loads(f.read_text())
        except Exception:
            continue
        # 宽限期：sessions json 刚被写过（例如刚 spawn 新会话，transcript 还没落盘）时，
        # 跳过「transcript-missing」判定，避免误杀刚起的会话。
        try:
            file_age_min = (now - datetime.fromtimestamp(f.stat().st_mtime, timezone.utc)).total_seconds() / 60
        except OSError:
            file_age_min = 999
        for sid, s in (d.get("sessions") or {}).items():
            aid = s.get("agent_session_id") or ""
            if not aid:
                continue
            tpath = pdir / f"{aid}.jsonl"
            item = {"file": f.name, "session": sid, "agent_session": aid,
                    "transcript": str(tpath), "size_mb": 0, "reason": ""}
            upd = s.get("updated_at") or ""
            try:
                age_min = (now - datetime.fromisoformat(upd)).total_seconds() / 60
            except Exception:
                age_min = 999
            if age_min < GRACE_MIN:
                report.append(item)
                continue
            if not tpath.exists():
                if file_age_min >= GRACE_MIN:
                    item["reason"] = "transcript-missing"
                report.append(item)
                continue
            item["size_mb"] = round(tpath.stat().st_size / 1048576, 1)
            last = last_assistant_message(tpath)
            if last and last.get("api_error") and any(sig in last["text"] for sig in DEAD_SIGNATURES):
                item["reason"] = "dead-session"
            elif item["size_mb"] > CTX_MAX_MB:
                item["reason"] = "oversize"
            report.append(item)
    return report


def rotate(session_file: Path, agent_ids):
    """清空指定 agent_session_id 的绑定。返回是否改动。"""
    try:
        d = json.loads(session_file.read_text())
    except Exception:
        return False
    changed = False
    for s in (d.get("sessions") or {}).values():
        aid = s.get("agent_session_id") or ""
        if aid and (not agent_ids or aid in agent_ids):
            s["past_agent_session_ids"] = (s.get("past_agent_session_ids") or []) + [aid]
            s["agent_session_id"] = ""
            s["history"] = []
            changed = True
    if changed:
        session_file.write_text(json.dumps(d, ensure_ascii=False, indent=2))
    return changed


def archive(tpath: Path):
    try:
        ARCHIVE_DIR.mkdir(parents=True, exist_ok=True)
        dest = ARCHIVE_DIR / tpath.name
        if dest.exists():
            dest.unlink()
        shutil.move(str(tpath), str(dest))
        return str(dest)
    except OSError as e:
        return f"archive-failed: {e}"


def main():
    ap = argparse.ArgumentParser(description="cc-connect 会话健康检查与轮换")
    ap.add_argument("--apply", action="store_true", help="轮换不健康 session")
    ap.add_argument("--force", action="store_true", help="强制轮换全部活跃 session")
    args = ap.parse_args()

    report = check()
    unhealthy = [r for r in report if r["reason"]]
    result = {"checked": report, "unhealthy": unhealthy, "rotated": [], "archived": [],
              "errors": [], "activity": activity()}

    if args.apply and (unhealthy or args.force):
        targets = {r["agent_session"] for r in unhealthy}
        if args.force:
            targets = {r["agent_session"] for r in report}
        for r in report:
            if r["agent_session"] in targets and r["reason"] == "oversize":
                result["archived"].append(archive(Path(r["transcript"])))
        for f in load_session_files():
            if rotate(f, targets):
                result["rotated"].append(f.name)

    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
