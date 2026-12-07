#!/usr/bin/env python3
"""Claude Code 历史对话（本机与远程共用，远程放在 <base>/agents/）。

  agent_hist.py list [limit]   最近的对话：[{id, cwd, title, mtime, size}]（一行 JSON）
  agent_hist.py read <id>      该对话的消息，每行一条（user / assistant，跳过子代理与内部消息）
  agent_hist.py delete <id>    删除该对话的记录文件
  agent_hist.py compact-summary <id>      该对话里最后一次压缩（/compact）的摘要：{"summary": 文本}
  agent_hist.py move <id> <新目录> [备份目录]   把对话移到另一个文件夹（见 move_chat）
  agent_hist.py codex-meta <rollout> <新目录>  Codex：改 rollout 第一行 session_meta 里的 cwd（没有进程占着时）
  agent_hist.py folder-move <源目录> <目标父目录>  未分类对话的目录搬进项目（重名加后缀；空目录直接删掉）
  agent_hist.py dir-move <源> <目标>        撤销用：把目录原样搬回去（目标已存在则失败）
  agent_hist.py chats-md <项目目录>        stdin 是 CHATS.md 的受管理段落：写进 <!-- spark-chats --> 标记之间
  agent_hist.py report-write <项目目录>    stdin 是合并整理生成的报告：写 PROJECT_REPORT.md（见 report_write）
  agent_hist.py report-where <项目目录>    报告会写到哪个文件：{"path"}
  agent_hist.py report-read <项目目录>     读 Spark 生成的报告：{"path", "text", "mtime"}，没有时 path 为 null
  agent_hist.py context-write <项目目录> <名字>   stdin -> <项目>/.spark/context/<名字>.md（拆分合并时给助手的上下文；不覆盖已有文件）
  agent_hist.py track-read                 stdin {"probe": {...}} 或 {"items": [...]}：后台任务追踪读日志 / 进程（见 track_read）
  agent_hist.py b64 <文件>                 图片等小文件的内容：{"mime", "data"(base64)}（最大 15 MB）
  agent_hist.py files <目录>               目录下的文件（@ 引用的补全用）：{"root", "files", "truncated"}
  agent_hist.py forkpoint <id> <序号>      stdin 是那条用户消息的原文：从它之前分叉要用的 {"parent", "uuid", "index"}
  agent_hist.py read <id> [--upto <uuid>]  同 read，只读到这条用户消息之前（分叉出来的对话显示的历史）
  agent_hist.py git                        stdin {"op", "cwd", ...}：改动面板的 git 操作（见 git_op）
  agent_hist.py search <claude|codex|all> <词>   在 Claude / Codex 的对话记录里搜消息内容：[{engine, id, cwd, title, snippet, mtime}]
  agent_hist.py cfg | cfgfile              stdin {"cwd", "claude", "codex"[, "op", "path", "content"]}：说明文件 / 技能 / MCP / 钩子；读写说明文件和 SKILL.md
"""
import glob, hashlib, json, os, re, shutil, subprocess, sys, time

_set = os.environ.get("SPARK_SET", "")  # 选用的账户（见 agent-launch.sh）
if _set.startswith(("CLAUDE_CONFIG_DIR=", "CODEX_HOME=")):
    os.environ[_set.split("=", 1)[0]] = os.path.expanduser(_set.split("=", 1)[1])
ROOT = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "projects")


def user_text(msg):
    c = (msg or {}).get("content")
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return " ".join(b.get("text", "") for b in c if isinstance(b, dict) and b.get("type") == "text")
    return ""


def real_prompt(text):
    t = text.strip()
    return t and not t.startswith(("<command", "<local-command", "<system-reminder", "Caveat:", "[Request interrupted"))


def summarize(path):
    cwd = title = summary = None
    with open(path, errors="replace") as f:
        for i, line in enumerate(f):
            if i > 400 and cwd and title:
                break
            try:
                d = json.loads(line)
            except ValueError:
                continue
            cwd = cwd or d.get("cwd")
            if d.get("type") == "summary" and d.get("summary"):
                summary = d["summary"]
            if not title and d.get("type") == "user" and not d.get("isMeta") and not d.get("isSidechain"):
                t = user_text(d.get("message"))
                if real_prompt(t):
                    title = " ".join(t.split())[:160]
    return cwd, summary or title


def encode_dir(path):
    """Claude Code 的项目目录名：路径里非字母数字的字符都换成 "-"（超过 200 个字符时 Claude 会再加哈希，这里不支持）。"""
    e = re.sub(r"[^A-Za-z0-9]", "-", path)
    if len(e) > 200:
        raise ValueError("folder path is too long to move this chat")
    return e


def _str_end(line, i):
    """line[i] 是字符串开头的引号：返回结束引号之后的位置。"""
    j, n = i + 1, len(line)
    while j < n:
        if line[j] == "\\":
            j += 2
            continue
        if line[j] == '"':
            return j + 1
        j += 1
    raise ValueError("unterminated string")


def top_value_span(line, key):
    """一行 JSON 对象里顶层 key 的字符串值所在的 [起, 止)（含引号），没有就返回 None。只扫描，不重新序列化。"""
    i, n, depth, want_key = 0, len(line), 0, False
    while i < n:
        ch = line[i]
        if ch == '"':
            end = _str_end(line, i)
            if depth == 1 and want_key:
                k = json.loads(line[i:end])
                m = end
                while m < n and line[m] in " \t\r\n":
                    m += 1
                if m < n and line[m] == ":":
                    m += 1
                    while m < n and line[m] in " \t\r\n":
                        m += 1
                    want_key = False
                    if k == key and m < n and line[m] == '"':
                        return m, _str_end(line, m)
                    i = m
                    continue
            i = end
            continue
        if ch in "{[":
            depth += 1
            want_key = ch == "{" and depth == 1
        elif ch in "}]":
            depth -= 1
        elif ch == "," and depth == 1:
            want_key = True
        i += 1
    return None


def rewrite_cwd(line, new_cwd, key="cwd"):
    """只改这一行顶层的 "cwd" 值，其余字节原样保留。返回 (新行, 是否改了)。"""
    body = line.rstrip("\r\n")
    tail = line[len(body):]
    if not body.lstrip().startswith("{"):
        return line, False
    try:
        d = json.loads(body)
    except ValueError:
        return line, False
    if not isinstance(d, dict) or not isinstance(d.get(key), str) or d[key] == new_cwd:
        return line, False
    span = top_value_span(body, key)
    if not span:
        return line, False
    out = body[:span[0]] + json.dumps(new_cwd, ensure_ascii=False) + body[span[1]:]
    if json.loads(out) != {**d, key: new_cwd}:  # 自检：除了 cwd 以外内容不变
        raise ValueError("cwd rewrite check failed")
    return out + tail, True


def atomic_write(path, data, mode=0o600):
    tmp = f"{path}.spark-{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def move_chat(sid, new_cwd, backup_dir=None, root=None):
    """把 Claude 对话移到 new_cwd：<id>.jsonl（和同名的 <id>/ 目录：工具结果、子代理）从旧的项目目录搬到新目录对应的
    项目目录，每行只改顶层 "cwd"。先在 backup_dir 留一份备份，全部成功后才删掉旧文件和备份。"""
    root = root or ROOT
    new_cwd = os.path.normpath(os.path.expanduser(new_cwd))
    src = next((p for p in glob.glob(os.path.join(root, "*", sid + ".jsonl"))), None)
    if not src:
        raise FileNotFoundError("conversation not found")
    dst_dir = os.path.join(root, encode_dir(new_cwd))
    dst = os.path.join(dst_dir, sid + ".jsonl")
    with open(src, encoding="utf-8", errors="surrogateescape", newline="") as f:
        lines = f.readlines()
    old = None
    out, changed = [], 0
    for line in lines:
        if old is None:
            try:
                old = (json.loads(line) or {}).get("cwd")
            except (ValueError, AttributeError):
                pass
        nl, ch = rewrite_cwd(line, new_cwd)
        out.append(nl)
        changed += ch
    if os.path.abspath(src) == os.path.abspath(dst):
        if changed:
            atomic_write(src, "".join(out))
        return {"from": old, "to": new_cwd, "lines": changed, "path": dst}
    backup = None
    if backup_dir:
        backup_dir = os.path.expanduser(backup_dir)
        os.makedirs(backup_dir, mode=0o700, exist_ok=True)
        backup = os.path.join(backup_dir, f"{sid}-{int(time.time())}.jsonl")
        shutil.copy2(src, backup)
    os.makedirs(dst_dir, mode=0o700, exist_ok=True)
    if os.path.exists(dst):
        raise FileExistsError("the target folder already has this conversation")
    atomic_write(dst, "".join(out), os.stat(src).st_mode & 0o777)
    side = src[:-6]  # <id>/：工具结果、子代理记录
    if os.path.isdir(side):
        shutil.move(side, os.path.join(dst_dir, sid))
    os.remove(src)
    if backup:
        os.remove(backup)
    return {"from": old, "to": new_cwd, "lines": changed, "path": dst}


def compact_summary(path):
    """记录文件里最后一条压缩摘要（Claude Code 的 /compact 写成 isCompactSummary 的 user 消息）。"""
    last = None
    with open(path, errors="replace") as f:
        for line in f:
            if '"isCompactSummary"' not in line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("isCompactSummary"):
                last = user_text(d.get("message"))
    return last


def lock_holders(lock):
    """哪些自己的进程打开着这个文件（Codex 的会话写锁）。"""
    if not os.path.exists(lock):
        return []
    real = os.path.realpath(lock)
    try:
        pids = subprocess.run(["pgrep", "-u", str(os.getuid()), "-f", "codex"], capture_output=True, text=True).stdout.split()
    except OSError:
        pids = []
    out = []
    for p in pids:
        for fd in glob.glob(f"/proc/{p}/fd/*"):
            try:
                if os.readlink(fd) == real:
                    out.append(int(p))
                    break
            except OSError:
                pass
    return out


def codex_meta(rollout, new_cwd):
    """Codex 的 thread/resume 带新 cwd 后，状态库和 thread/read 已是新目录，但 thread/list 仍读 rollout 第一行的
    session_meta：只改这一行的 cwd（和 runtime_workspace_roots），其余字节不变；有进程占着这个会话时不改。"""
    rollout = os.path.expanduser(rollout)
    m = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$", rollout)
    if not m or not os.path.isfile(rollout):
        raise FileNotFoundError("rollout not found")
    home = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")
    held = lock_holders(os.path.join(home, "thread-writer-locks", m.group(1) + ".lock"))
    if held:
        return {"patched": False, "reason": "in use", "pids": held}
    with open(rollout, encoding="utf-8", errors="surrogateescape", newline="") as f:
        first = f.readline()
        rest = f.read()
    try:
        d = json.loads(first)
    except ValueError:
        return {"patched": False, "reason": "unreadable"}
    p = d.get("payload") or {}
    if d.get("type") != "session_meta" or p.get("cwd") == new_cwd:
        return {"patched": False, "reason": "unchanged"}
    old = p.get("cwd")
    body = first.rstrip("\r\n")
    tail = first[len(body):]
    i = body.find('"payload"')  # payload 是对象：在它内部改
    j = body.index("{", body.index(":", i + 9))
    depth, k = 0, j
    while True:  # payload 对象的结束位置
        ch = body[k]
        if ch == '"':
            k = _str_end(body, k)
            continue
        if ch in "{[":
            depth += 1
        elif ch in "}]":
            depth -= 1
            if depth == 0:
                break
        k += 1
    inner, _ = rewrite_cwd(body[j:k + 1], new_cwd)
    roots = p.get("runtime_workspace_roots")
    if roots == [old]:
        sp = top_value_span_list(inner, "runtime_workspace_roots")
        if sp:
            inner = inner[:sp[0]] + json.dumps([new_cwd], ensure_ascii=False) + inner[sp[1]:]
    new = body[:j] + inner + body[k + 1:]
    want = {**d, "payload": {**p, "cwd": new_cwd, **({"runtime_workspace_roots": [new_cwd]} if roots == [old] else {})}}
    if json.loads(new) != want:
        raise ValueError("session_meta rewrite check failed")
    st = os.stat(rollout)
    atomic_write(rollout, new + tail + rest, st.st_mode & 0o777)
    os.utime(rollout, (st.st_atime, st.st_mtime))  # 不改修改时间：列表里的顺序不变
    return {"patched": True, "from": old}


def top_value_span_list(line, key):
    """顶层 key 的数组值（只用于简单的字符串数组）所在的 [起, 止)。"""
    i = line.find(json.dumps(key) + ":")
    if i < 0:
        return None
    a = line.find("[", i)
    if a < 0:
        return None
    k = a
    while True:
        if line[k] == '"':
            k = _str_end(line, k)
            continue
        if line[k] == "]":
            return a, k + 1
        k += 1


def unique_dest(parent, name):
    """parent/name 已存在时加 -2、-3……"""
    d, n = os.path.join(parent, name), 2
    while os.path.lexists(d):
        d = os.path.join(parent, f"{name}-{n}")
        n += 1
    return d


def folder_move(src, parent):
    """未分类对话自己的目录（~/.spark/chats/<x>）搬进项目：有文件就移成 <项目>/<x>（重名加后缀，不覆盖）；空目录直接删掉。"""
    src, parent = os.path.expanduser(src), os.path.expanduser(parent)
    if not os.path.realpath(src).startswith(os.path.realpath(os.path.expanduser("~/.spark/chats")) + "/"):
        raise ValueError("not an unfiled chat folder")
    if not os.path.isdir(src):
        return {"dest": None, "missing": True}
    if not os.listdir(src):
        os.rmdir(src)
        return {"dest": None, "removed": True}
    if not os.path.isdir(parent):
        raise FileNotFoundError("target folder not found")
    dest = unique_dest(parent, os.path.basename(src.rstrip("/")))
    shutil.move(src, dest)
    return {"dest": dest}


MD_START, MD_END = "<!-- spark-chats:start -->", "<!-- spark-chats:end -->"


def chats_md_merge(existing, block, title="Chats"):
    """CHATS.md：只替换标记之间的受管理段落，其余内容原样保留；没有标记就加在末尾；没有文件就新建。"""
    managed = f"{MD_START}\n{block.strip()}\n{MD_END}"
    if existing is None or not existing.strip():
        return f"# {title}\n\n{managed}\n"
    a, b = existing.find(MD_START), existing.find(MD_END)
    if a >= 0 and b > a:
        return existing[:a] + managed + existing[b + len(MD_END):]
    return existing.rstrip("\n") + "\n\n" + managed + "\n"


REPORT_NAME, REPORT_ALT = "PROJECT_REPORT.md", "PROJECT_REPORT.spark.md"
REPORT_TAG = "<!-- spark-report"


def is_spark_report(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return REPORT_TAG in f.read(4096)
    except OSError:
        return False


def report_path(d):
    """报告写到哪里：PROJECT_REPORT.md 不存在或是 Spark 自己生成的就用它，否则（用户自己的文件）用 PROJECT_REPORT.spark.md。"""
    p = os.path.join(d, REPORT_NAME)
    return p if not os.path.exists(p) or is_spark_report(p) else os.path.join(d, REPORT_ALT)


def report_write(d, text):
    """写报告；覆盖 Spark 以前生成的报告时先备份到 <项目>/.spark/reports/。用户自己的同名文件从不覆盖。"""
    d = os.path.expanduser(d)
    if not os.path.isdir(d):
        raise FileNotFoundError("project folder not found")
    path, backup = report_path(d), None
    if os.path.exists(path):
        if not is_spark_report(path):
            raise ValueError("refusing to overwrite a report that Spark did not generate")
        bdir = os.path.join(d, ".spark", "reports")
        os.makedirs(bdir, exist_ok=True)
        stem = os.path.basename(path)[:-3]
        backup = os.path.join(bdir, f"{stem}-{time.strftime('%Y%m%d-%H%M%S', time.localtime(os.path.getmtime(path)))}.md")
        shutil.copy2(path, backup)
    atomic_write(path, text, 0o644)
    return {"path": path, "backup": backup}


def report_read(d):
    d = os.path.expanduser(d)
    for name in (REPORT_NAME, REPORT_ALT):
        p = os.path.join(d, name)
        if os.path.isfile(p) and is_spark_report(p):
            with open(p, encoding="utf-8", errors="replace") as f:
                return {"path": p, "text": f.read(4 << 20), "mtime": os.path.getmtime(p)}
    return {"path": None}


# ---- 后台任务追踪：只读。日志尾部 + 进程是否还在 + 按进度条规则取数（规则由 Spark 按任务设计，见 agents_server.track_design）
ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[()][0-9A-B]")
TAIL = 256 << 10
FULL_MAX = 64 << 20


def _clean(t):
    return ANSI.sub("", t).replace("\r\n", "\n").replace("\r", "\n")


def _expand(p, cwd):
    p = os.path.expanduser(p or "")
    return p if os.path.isabs(p) else os.path.join(os.path.expanduser(cwd or "~"), p)


def _read_tail(path, n=TAIL):
    with open(path, "rb") as f:
        f.seek(0, 2)
        size = f.tell()
        f.seek(max(0, size - n))
        return _clean(f.read().decode("utf-8", "replace")), size


def _tmux(name, lines=3000):
    try:
        r = subprocess.run(["tmux", "capture-pane", "-p", "-J", "-S", f"-{lines}", "-t", name], capture_output=True, text=True, errors="replace", timeout=10)
        return _clean(r.stdout) if r.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        return None


def _alive(pid=None, match=None):
    if pid:
        try:
            os.kill(int(pid), 0)
            return True
        except ProcessLookupError:
            return False
        except (PermissionError, ValueError):
            return True
    if match:
        me = os.getpid()
        if os.path.isdir("/proc"):
            for d in os.listdir("/proc"):
                if d.isdigit() and int(d) != me:
                    try:
                        with open(f"/proc/{d}/cmdline", "rb") as f:
                            cl = f.read().replace(b"\0", b" ").decode("utf-8", "replace")
                    except OSError:
                        continue
                    if match in cl and "agent_hist.py" not in cl:
                        return True
            return False
        try:
            return subprocess.run(["pgrep", "-f", match], capture_output=True, timeout=10).returncode == 0
        except (OSError, subprocess.SubprocessError):
            return None
    return None


def _run(*cmd, timeout=10):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except (OSError, subprocess.SubprocessError):
        return None, "", ""


def _pstart(pid):
    """进程的启动时刻（/proc/<pid>/stat 第 22 项）：同一个 pid 被别的进程复用时能认出来。"""
    try:
        with open(f"/proc/{int(pid)}/stat") as f:
            return f.read().rsplit(")", 1)[1].split()[19]
    except (OSError, ValueError, IndexError):
        return None


def _writers(paths):
    """这些文件里，哪些正被某个进程打开着写（= 任务还在跑）。只读打开的（tail -f）不算。"""
    want = {os.path.realpath(p): p for p in paths if os.path.exists(p)}
    held = set()
    if not want:
        return held
    if os.path.isdir("/proc/self/fd"):
        for d in os.listdir("/proc"):
            if not d.isdigit():
                continue
            try:
                fds = os.listdir(f"/proc/{d}/fd")
            except OSError:
                continue
            for fd in fds:
                try:
                    q = want.get(os.readlink(f"/proc/{d}/fd/{fd}"))
                    if q and q not in held:
                        with open(f"/proc/{d}/fdinfo/{fd}") as f:
                            fl = next((x.split()[1] for x in f if x.startswith("flags:")), "0")
                        if int(fl, 8) & 3:
                            held.add(q)
                except (OSError, ValueError, IndexError):
                    continue
        return held
    for rp, p in want.items():
        _, out, _ = _run("lsof", "-Fa", "--", rp)
        if re.search(r"^a[wu]", out, re.M):
            held.add(p)
    return held


def _unit(name, user):
    base = ["systemctl", *(["--user"] if user else [])]
    rc, out, _ = _run(*base, "show", name, "-p", "LoadState,ActiveState,Result")
    if rc is None or not out:
        return None, None
    v = dict(x.split("=", 1) for x in out.splitlines() if "=" in x)
    if v.get("ActiveState") in ("active", "activating", "reloading", "deactivating"):
        return True, None
    if v.get("LoadState") == "not-found":   # --collect：跑完就没了，结果不知道
        return False, None
    return False, "failed" if v.get("ActiveState") == "failed" or v.get("Result") not in ("success", None, "") else "done"


def _docker(name):
    rc, out, err = _run("docker", "inspect", "-f", "{{.State.Running}} {{.State.ExitCode}}", name)
    if rc == 0 and out.split():
        x = out.split()
        return (True, None) if x[0] == "true" else (False, "done" if x[1] == "0" else "failed")
    return (False, None) if re.search("no such", err, re.I) else (None, None)


def _tmux_busy(name):
    """tmux 会话还在、而且里面真有东西在跑（只剩一个空闲的 shell 就算跑完了）。"""
    rc, out, _ = _run("tmux", "list-panes", "-s", "-t", name, "-F", "#{pane_pid} #{pane_dead} #{pane_current_command}")
    if rc is None:
        return None
    if rc:
        return False
    for l in out.splitlines():
        pid, dead, cmd = (l.split(None, 2) + ["", "", ""])[:3]
        if dead == "1":
            continue
        if cmd.lstrip("-") not in ("bash", "zsh", "fish", "sh", "dash"):
            return True
        if _run("pgrep", "-P", pid)[0] == 0:
            return True
        _, args, _ = _run("ps", "-o", "args=", "-p", pid)
        if [x for x in args.split()[1:] if not x.startswith("-")]:   # bash run.sh：脚本本身
            return True
    return False


# 常见进度写法。只认得出来的才算进度；认不出来就显示"运行中 + 最后一行"，不猜。
_N = r"(\d[\d,]*)"
AUTO_LOOP = re.compile(r"\b(epoch|round|fold)s?\b[\s:=\[(#]*" + _N + r"\s*(?:/|\bof\b)\s*" + _N, re.I)
AUTO_STEP = re.compile(r"\b(step|iter(?:ation)?|batch|chunk|shard|sample|episode|trial|task|test|file|image|item|page|part|case|run|job|unit)s?\b[\s:=\[(#]*"
                       + _N + r"\s*(?:/|\bof\b)\s*" + _N, re.I)
AUTO_TQDM = re.compile(r"(\d{1,3})%\|[^|\n]*\|\s*([\d.]+[kMGT]?)/([\d.]+[kMGT]?)")
AUTO_BRKT = re.compile(r"[\[(]\s*" + _N + r"\s*/\s*" + _N + r"\s*[\])]")
AUTO_UNIT = re.compile(r"(?<![\d/.:-])" + _N + r"\s*(?:/|\bof\b)\s*" + _N + r"\s+(?:\w+\s+)?(files?|tests?|items?|images?|samples?|steps?|pages?|tasks?|examples?|batches|shards?|done|complete[d]?|finished|processed)\b", re.I)
AUTO_HEAD = re.compile(r"^\s*(?:progress\W*)?" + _N + r"\s*/\s*" + _N + r"(?![\d/:.-])", re.I)
AUTO_PCT = re.compile(r"(?<![\d.])(\d{1,3}(?:\.\d+)?)\s?%")
PCT_NOT = re.compile(r"gpu|cpu|mem|util|disk|acc|usage|used|cache|loss|battery|coverage|precision|recall|packet", re.I)
AUTO_METRIC = re.compile(r"\b((?:val(?:id(?:ation)?)?|train(?:ing)?|eval|test)?[_ /]?(?:loss|acc(?:uracy)?|reward|f1|bleu|mae|rmse|auc|perplexity))\b['\"]?\s*[:=]?\s*(-?\d+(?:\.\d+)?(?:e[-+]?\d+)?)(%?)", re.I)
AUTO_FAIL = re.compile(r"^(?:Traceback \(most recent|[\w.]*(?:Error|Exception)\b(?::|$)|(?:\S+:\s+)*(?:fatal|error)(?: error)?:|Killed\b|Segmentation fault|.*\b(?:CUDA out of memory|core dumped|command not found|No such file or directory)\b|.*\bBUILD FAILED\b)", re.I)


def _auto(text):
    """从输出末尾认出一个主进度（和最多一个指标）：{kind, label, cur, total, pct, metric}。"""
    lines = [x for x in text[-64000:].splitlines() if x.strip()][-400:]
    out, loop, inner = {}, None, None

    def frac(m, g=1):
        a, b = _num(m.group(g)), _num(m.group(g + 1))
        return (a, b) if a is not None and b and b > 1 and a <= b else None
    for i in range(len(lines) - 1, -1, -1):
        l = lines[i][-2000:]
        if not loop:
            m = (list(AUTO_LOOP.finditer(l)) or [None])[-1]
            if m and frac(m, 2):
                loop = (i, m.group(1).lower(), *frac(m, 2))
        if not inner:
            m = (list(AUTO_TQDM.finditer(l)) or [None])[-1]
            if m and int(m.group(1)) <= 100:
                a, b = _num(m.group(2)), _num(m.group(3))
                inner = (i, "", a if a is not None and b is not None else None, b if a is not None else None, int(m.group(1)) / 100)
        if not inner:
            for rx, g, lab in ((AUTO_STEP, 2, 1), (AUTO_UNIT, 1, 3), (AUTO_BRKT, 1, 0), (AUTO_HEAD, 1, 0)):
                m = (list(rx.finditer(l)) or [None])[-1]
                f = m and frac(m, g)
                if f:
                    w = m.group(lab).lower() if lab else ""
                    inner = (i, "" if w in ("done", "complete", "completed", "finished", "processed") else w, *f, f[0] / f[1])
                    break
        if not inner and i >= len(lines) - 6 and not PCT_NOT.search(l):
            m = (list(AUTO_PCT.finditer(l)) or [None])[-1]
            if m and float(m.group(1)) <= 100:
                inner = (i, "", None, None, float(m.group(1)) / 100)
        if "metric" not in out:
            m = (list(AUTO_METRIC.finditer(l)) or [None])[-1]
            if m:
                out["metric"] = {"label": m.group(1).strip(" _/").lower(), "value": float(m.group(2)), **({"pct": True} if m.group(3) else {})}
        if loop and inner and "metric" in out:
            break
    if loop:   # 第 k 轮进行中：前 k-1 轮已完成，加上这一轮里面的进度
        _, lab, cur, tot = loop
        part = inner[4] if inner and inner[0] >= loop[0] else 0
        out.update(kind="train", label=lab, cur=cur, total=tot, pct=min(1, (max(0, cur - 1) + part) / tot))
    elif inner:
        _, lab, cur, tot, pct = inner
        out.update(kind="train" if "metric" in out and lab in ("step", "iter", "iteration", "batch", "episode") else "batch" if tot else "percent",
                   label=lab, cur=cur, total=tot, pct=pct)
    elif "metric" in out:
        out["kind"] = "train"
    return out


def _slurm(job):
    try:
        r = subprocess.run(["squeue", "-h", "-j", str(job), "-o", "%T"], capture_output=True, text=True, timeout=15)
        st = r.stdout.strip()
        if st:
            return st
        r = subprocess.run(["sacct", "-n", "-X", "-j", str(job), "-o", "State"], capture_output=True, text=True, timeout=15)
        return (r.stdout.split() or [None])[0]
    except (OSError, subprocess.SubprocessError):
        return None


def _num(x):
    try:
        return float(x.replace(",", ""))
    except (AttributeError, ValueError):
        return None


def _bar(b, text, full):
    k, out = b.get("kind"), {}
    try:
        rx = re.compile(b["regex"]) if b.get("regex") else None
    except re.error as e:
        return {"error": str(e)}
    if k in ("fraction", "percent", "metric"):
        ms = list(rx.finditer(text)) if rx else []
        if not ms:
            return {}
        m = ms[-1]
        g = [x for x in m.groups() if x is not None] if m.groups() else []
        if k == "fraction":
            cur = _num(g[0]) if g else None
            tot = _num(g[1]) if len(g) > 1 else _num(str(b.get("total"))) if b.get("total") else None
            out = {"cur": cur, "total": tot}
        elif k == "percent":
            out = {"pct": _num(g[0]) if g else None}
        else:
            vals = [v for v in (_num(x.group(1)) if x.groups() else None for x in ms[-200:]) if v is not None]
            out = {"value": vals[-1] if vals else None, "series": vals[-60:]}
    elif k == "counter":
        src = full if full is not None else text
        out = {"count": len(rx.findall(src)) if rx else 0, "total": b.get("total")}
    elif k == "stages":
        src = full if full is not None else text
        seen = []
        for st in b.get("stages") or []:
            try:
                seen.append(bool(re.search(st.get("regex") or "(?!)", src)))
            except re.error:
                seen.append(False)
        out = {"seen": seen}
    return out


CHUNK = 8 << 20


def _scan_log(fp, it, cur):
    """计数 / 阶段 / 完成失败标志按偏移增量读：每次只读新增的整行，结果累加到 cursor 里。
    文件换了（inode 变）或变短（被截断重写）就当成新的一轮，从头再数（返回 reset）。"""
    st = os.stat(fp)
    ino = f"{st.st_dev}:{st.st_ino}"
    with open(fp, "rb") as f:
        head = f.read(256)
    hk = lambda n: hashlib.sha1(head[:n]).hexdigest()[:16]
    reset = bool(cur) and (cur.get("ino") != ino or st.st_size < (cur.get("off") or 0)
                           or (cur.get("hn") and hk(cur["hn"]) != cur.get("head")))   # 开头变了：被重写成更长的新内容
    if not cur or reset:
        cur = {"ino": ino, "off": 0, "acc": {}, "term": None}
    cnt = [b for b in it.get("bars") or [] if b.get("kind") in ("counter", "stages") and b.get("id")]
    rx = {}
    for b in cnt:
        try:
            rx[b["id"]] = re.compile(b["regex"]) if b["kind"] == "counter" and b.get("regex") else [re.compile(x.get("regex") or "(?!)") for x in b.get("stages") or []] if b["kind"] == "stages" else None
        except re.error:
            rx[b["id"]] = None
    term_rx = [(k, re.compile(it[k])) for k in ("done", "fail") if it.get(k)]
    off, budget = cur["off"], FULL_MAX
    with open(fp, "rb") as f:
        while off < st.st_size and budget > 0:
            f.seek(off)
            raw = f.read(min(CHUNK, st.st_size - off))
            nl = raw.rfind(b"\n")
            if nl < 0:
                if len(raw) < CHUNK:
                    break   # 最后一行还没写完，下次再读
                nl = len(raw) - 1
            raw = raw[:nl + 1]
            off += len(raw)
            budget -= len(raw)
            text = _clean(raw.decode("utf-8", "replace"))
            for b in cnt:
                r = rx.get(b["id"])
                if b["kind"] == "counter":
                    cur["acc"][b["id"]] = (cur["acc"].get(b["id"]) or 0) + (len(r.findall(text)) if r else 0)
                else:
                    old = cur["acc"].get(b["id"]) or []
                    cur["acc"][b["id"]] = [bool(i < len(old) and old[i]) or bool(x.search(text)) for i, x in enumerate(r or [])]
            last = None   # 这一段里最后出现的完成 / 失败标志（后出现的为准）
            for k, r in term_rx:
                for m in r.finditer(text):
                    if not last or m.start() >= last[1]:
                        last = (k, m.start(), m.group(0)[:200])
            if last:
                cur["term"] = [last[0], last[2]]
    cur["off"] = off
    cur["hn"] = min(len(head), off)
    cur["head"] = hk(cur["hn"])
    return cur, reset, off < st.st_size


def track_read(req):
    if "probe" in req:  # 设计前：看看候选日志和 tmux 里有什么
        pr = req["probe"] or {}
        out = {"files": {}, "tmux": {}}
        for p in (pr.get("paths") or [])[:8]:
            fp = _expand(p, pr.get("cwd"))
            if os.path.isfile(fp):
                t, size = _read_tail(fp, 8 << 10)
                out["files"][fp] = {"size": size, "mtime": os.path.getmtime(fp), "tail": t[-6000:]}
            else:
                out["files"][fp] = None
        for name in (pr.get("tmux") or [])[:4]:
            t = _tmux(name, 400)
            out["tmux"][name] = t[-6000:] if t is not None else None
        if pr.get("match"):
            out["alive"] = _alive(match=pr["match"])
        return out
    res = {}
    items = req.get("items") or []
    files = {_expand(it[k], it.get("cwd")) for it in items for k in ("log", "out") if it.get(k)}
    held = _writers(files) if any(it.get("watch") for it in items) else set()
    for it in items:
        r, text, full = {}, None, None
        try:
            if it.get("log"):
                fp = _expand(it["log"], it.get("cwd"))
                if os.path.isfile(fp):
                    text, size = _read_tail(fp)
                    r.update(size=size, mtime=os.path.getmtime(fp))
                    cur, reset, more = _scan_log(fp, it, it.get("cursor"))
                    r["cursor"] = cur
                    if reset:
                        r["reset"] = True
                    if more:
                        r["scanning"] = True
                else:
                    r["missing"] = True
            elif it.get("tmux"):
                text = _tmux(it["tmux"])
                if text is None:
                    r["missing"] = True
            if it.get("out") and not (text or "").strip():   # 命令自己没写日志：看助手记下来的输出
                fp = _expand(it["out"], it.get("cwd"))
                if os.path.isfile(fp):
                    text, _ = _read_tail(fp)
                    r["mtime"] = max(r.get("mtime") or 0, os.path.getmtime(fp))
                    r.pop("missing", None)
            end = None
            r["alive"] = _alive(it.get("pid"), it.get("match"))
            if it.get("pid"):
                ps = _pstart(it["pid"])
                if it.get("pstart") and ps and ps != it["pstart"]:
                    r["alive"] = False
                r["pstart"] = it.get("pstart") or ps
            if it.get("tmux") and r["alive"] is None:
                r["alive"] = _tmux_busy(it["tmux"])
            if it.get("unit"):
                r["alive"], end = _unit(it["unit"], it.get("user", True))
                if not (text or "").strip():
                    text = _clean(_run("journalctl", *(["--user"] if it.get("user", True) else []), "-u", it["unit"], "-n", "200", "-o", "cat", "--no-pager")[1])
            if it.get("docker"):
                r["alive"], end = _docker(it["docker"])
                if not (text or "").strip():
                    _, o, e = _run("docker", "logs", "--tail", "200", it["docker"])
                    text = _clean(o + e)
            if it.get("watch") and r["alive"] is None and not it.get("slurm"):   # 没有 pid：有没有进程正写着它的日志
                fs = [f for f in (_expand(it[k], it.get("cwd")) for k in ("out", "log") if it.get(k)) if os.path.exists(f)]
                if any(f in held for f in fs):
                    r["alive"] = True
                elif fs and (it["watch"] != "soft" or time.time() - max(os.path.getmtime(f) for f in fs) > 120):   # soft：sudo 起的进程看不到它打开的文件，按多久没输出判断
                    r["alive"] = False
            if end:
                r["exit"] = end
            text = text or ""
            if it.get("slurm"):
                r["slurm"] = _slurm(it["slurm"])
            ls = [x.strip() for x in text.splitlines() if x.strip()]
            r["lines"] = [x[-400:] for x in ls[-3:]]
            if it.get("auto"):
                r["prog"] = _auto(text)
                r["err"] = next((x[:200] for x in reversed(ls[-15:]) if AUTO_FAIL.search(x)), None)
            cur = r.get("cursor")
            r["bars"] = {}
            for b in it.get("bars") or []:
                if not b.get("id"):
                    continue
                if cur and b.get("kind") == "counter":
                    r["bars"][b["id"]] = {"count": cur["acc"].get(b["id"]) or 0, "total": b.get("total")}
                elif cur and b.get("kind") == "stages":
                    r["bars"][b["id"]] = {"seen": cur["acc"].get(b["id"]) or [False] * len(b.get("stages") or [])}
                else:
                    r["bars"][b["id"]] = _bar(b, text, full)
            if cur:
                tm = cur.get("term")
                r["done"], r["fail"] = (tm[1] if tm and tm[0] == k else None for k in ("done", "fail"))
            else:   # tmux：看得到的文字里，完成 / 失败标志以最后出现的为准
                last = None
                for k in ("done", "fail"):
                    if it.get(k):
                        for m in re.finditer(it[k], text):
                            if not last or m.start() >= last[1]:
                                last = (k, m.start(), m.group(0)[:200])
                r["done"], r["fail"] = (last[2] if last and last[0] == k else None for k in ("done", "fail"))
        except (OSError, re.error) as e:
            r["error"] = str(e)[:200]
        res[it["id"]] = r
    return {"items": res}


MIME = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif", ".webp": "image/webp",
        ".bmp": "image/bmp", ".pdf": "application/pdf"}


def b64_file(path):
    import base64
    path = os.path.expanduser(path)
    st = os.stat(path)
    if st.st_size > 15 * 1024 * 1024:
        return {"error": "file is larger than 15 MB"}
    with open(path, "rb") as f:
        data = f.read()
    return {"mime": MIME.get(os.path.splitext(path)[1].lower(), "application/octet-stream"), "data": base64.b64encode(data).decode()}


SKIP_DIRS = {".git", "node_modules", "__pycache__", ".venv", "venv", ".mypy_cache", ".pytest_cache", ".cache", "dist", "build",
             ".next", ".tox", "target", ".idea", ".gradle", ".DS_Store"}


def list_files(root, cap=20000):
    """仓库里用 git ls-files（含未跟踪、不含忽略的）；否则遍历目录（跳过依赖 / 构建目录）。路径相对 root。"""
    root = os.path.abspath(os.path.expanduser(root))
    out, truncated = [], False
    try:
        r = subprocess.run(["git", "-C", root, "ls-files", "-co", "--exclude-standard", "-z"], capture_output=True, timeout=20)
        if r.returncode == 0:
            out = [x for x in r.stdout.decode(errors="replace").split("\0") if x]
            truncated = len(out) > cap
            dirs = sorted({os.path.dirname(x) for x in out[:cap] if os.path.dirname(x)})
            return {"root": root, "files": out[:cap], "dirs": dirs[:5000], "truncated": truncated, "git": True}
    except (OSError, subprocess.SubprocessError):
        pass
    dirs = []
    for d, ds, fs in os.walk(root):
        ds[:] = sorted(x for x in ds if x not in SKIP_DIRS and not x.startswith("."))
        rel = os.path.relpath(d, root)
        if rel != ".":
            dirs.append(rel)
        for f in sorted(fs):
            out.append(f if rel == "." else os.path.join(rel, f))
        if len(out) > cap:
            truncated = True
            break
    return {"root": root, "files": out[:cap], "dirs": dirs[:5000], "truncated": truncated, "git": False}


def _norm_text(t):
    return " ".join(str(t or "").split())[:300]


def user_prompts(path):
    """对话里用户发的消息（和页面里的用户气泡一一对应）：[(uuid, parentUuid, 文本)]。"""
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("type") != "user" or d.get("isSidechain") or d.get("isMeta"):
                continue
            c = (d.get("message") or {}).get("content")
            if isinstance(c, str):
                if not real_prompt(c):
                    continue
                text = c
            elif isinstance(c, list):
                if any(isinstance(x, dict) and x.get("type") == "tool_result" for x in c):
                    continue
                text = "\n".join(x.get("text", "") for x in c if isinstance(x, dict) and x.get("type") == "text")
                if not text.strip():
                    continue
            else:
                continue
            out.append((d.get("uuid"), d.get("parentUuid"), text))
    return out


def fork_point(path, index, text):
    """第 index 条用户消息（原文 text，优先按原文找，找不到按序号）：从它之前分叉。parent 为 None = 从头开始。"""
    ps = user_prompts(path)
    want = _norm_text(text)
    hits = [i for i, p in enumerate(ps) if want and (_norm_text(p[2]) == want or _norm_text(p[2]).startswith(want[:200]))]
    if hits:
        i = min(hits, key=lambda k: abs(k - index))
    elif 0 <= index < len(ps):
        i = index
    else:
        return {"error": "could not find that message in the conversation"}
    return {"uuid": ps[i][0], "parent": ps[i][1] if i > 0 else None, "index": i}



def _git(cwd, *args, timeout=60, check=True, input=None):
    r = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, errors="replace", timeout=timeout, input=input,
                       env={**os.environ, "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"})
    if check and r.returncode:
        raise RuntimeError((r.stderr or r.stdout).strip()[-600:] or f"git {args[0]} failed")
    return r.stdout


def _safe_rel(root, f):
    p = os.path.realpath(os.path.join(root, f))
    if p != root and not p.startswith(root + os.sep):
        raise RuntimeError(f"{f} is outside the repository")
    return os.path.relpath(p, root)


def git_status(cwd):
    try:
        root = _git(cwd, "rev-parse", "--show-toplevel").strip()
    except (RuntimeError, OSError):
        return {"repo": False}
    out = _git(root, "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all")
    br, up, ahead, behind, files = None, None, 0, 0, []
    parts = out.split("\0")
    i = 0
    while i < len(parts):
        x = parts[i]
        i += 1
        if not x:
            continue
        if x.startswith("# branch.head "):
            br = x[14:]
        elif x.startswith("# branch.upstream "):
            up = x[18:]
        elif x.startswith("# branch.ab "):
            a, b = x[12:].split()
            ahead, behind = int(a), -int(b)
        elif x[0] == "1":
            f = x.split(" ", 8)
            files.append({"path": f[8], "x": f[1][0], "y": f[1][1]})
        elif x[0] == "2":
            f = x.split(" ", 9)
            files.append({"path": f[9], "x": f[1][0], "y": f[1][1], "from": parts[i]})
            i += 1
        elif x[0] == "u":
            f = x.split(" ", 10)
            files.append({"path": f[10], "x": "U", "y": "U", "conflict": True})
        elif x[0] == "?":
            files.append({"path": x[2:], "x": "?", "y": "?", "untracked": True})
    nums = {}
    for args in (("diff", "--numstat", "-z"), ("diff", "--cached", "--numstat", "-z")):
        try:
            for line in _git(root, *args).split("\0"):
                f = line.split("\t")
                if len(f) == 3 and f[2]:
                    a, d = nums.get(f[2], (0, 0))
                    nums[f[2]] = (a + (int(f[0]) if f[0].isdigit() else 0), d + (int(f[1]) if f[1].isdigit() else 0))
        except RuntimeError:
            pass
    for f in files:
        f["add"], f["del"] = nums.get(f["path"], (0, 0))
        f["staged"] = f["x"] not in (".", "?", "U")
        f["unstaged"] = f["y"] not in (".",)
        if f.get("untracked"):
            try:
                with open(os.path.join(root, f["path"]), errors="replace") as fh:
                    f["add"] = sum(1 for _ in fh)
            except OSError:
                pass
    gd, cd = _git(root, "rev-parse", "--git-dir").strip(), _git(root, "rev-parse", "--git-common-dir").strip()
    wt = os.path.realpath(os.path.join(root, gd)) != os.path.realpath(os.path.join(root, cd))
    main = os.path.dirname(os.path.realpath(os.path.join(root, cd))) if wt else root
    remotes = [x for x in _git(root, "remote").split() if x]
    last = _git(root, "log", "-1", "--format=%h %s", check=False).strip()
    return {"repo": True, "root": root, "branch": br, "upstream": up, "ahead": ahead, "behind": behind, "files": files[:2000],
            "worktree": wt, "main": main, "remotes": remotes, "last": last,
            "main_branch": _git(main, "rev-parse", "--abbrev-ref", "HEAD", check=False).strip() if wt else None}


def git_diff(root, f):
    rel = _safe_rel(root, f)
    tracked = _git(root, "ls-files", "--error-unmatch", "--", rel, check=False).strip()
    has_head = _git(root, "rev-parse", "--verify", "-q", "HEAD", check=False).strip()
    if tracked:
        d = _git(root, "diff", *(["HEAD"] if has_head else ["--cached"]), "--", rel, check=False)
    else:
        r = subprocess.run(["git", "-C", root, "diff", "--no-index", "--", "/dev/null", rel], capture_output=True, text=True, errors="replace", timeout=60)
        d = r.stdout
    return {"path": rel, "diff": d[:400000], "truncated": len(d) > 400000}


def worktree_include(repo, dest):
    """.worktreeinclude 里列出的（被 git 忽略的）文件复制到新 worktree，如 .env。"""
    inc = os.path.join(repo, ".worktreeinclude")
    if not os.path.isfile(inc):
        return []
    done = []
    with open(inc) as f:
        pats = [x.strip() for x in f if x.strip() and not x.startswith("#")]
    for pat in pats:
        for src in glob.glob(os.path.join(repo, pat), recursive=True):
            if os.path.isfile(src):
                rel = os.path.relpath(src, repo)
                dst = os.path.join(dest, rel)
                if not os.path.exists(dst):
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    shutil.copy2(src, dst)
                    done.append(rel)
    return done


def git_op(req):
    op, cwd = req.get("op"), os.path.expanduser(req.get("cwd") or "~")
    if op == "status":
        return git_status(cwd)
    root = _git(cwd, "rev-parse", "--show-toplevel").strip()
    files = [_safe_rel(root, f) for f in req.get("files") or []]
    if op == "diff":
        return git_diff(root, req["file"])
    if op == "stage":
        _git(root, "add", "-A", "--", *(files or ["."]))
    elif op == "unstage":
        if _git(root, "rev-parse", "--verify", "-q", "HEAD", check=False).strip():
            _git(root, "restore", "--staged", "--", *(files or ["."]))
        else:
            _git(root, "rm", "-r", "--cached", "-q", "--", *(files or ["."]))
    elif op == "revert":  # 丢弃改动：跟踪的文件回到 HEAD，未跟踪的删除
        if not files:
            raise RuntimeError("choose the files to discard")
        untracked = set(_git(root, "ls-files", "--others", "--exclude-standard", "-z", "--", *files).split("\0")) - {""}
        tracked = [f for f in files if f not in untracked]
        if tracked:
            if _git(root, "rev-parse", "--verify", "-q", "HEAD", check=False).strip():
                _git(root, "restore", "--staged", "--worktree", "--source=HEAD", "--", *tracked)
            else:
                _git(root, "rm", "-r", "--cached", "-q", "--", *tracked)
        for f in untracked:
            p = os.path.join(root, f)
            if os.path.isdir(p) and not os.path.islink(p):
                shutil.rmtree(p)
            elif os.path.lexists(p):
                os.remove(p)
    elif op == "commit":
        msg = (req.get("message") or "").strip()
        if not msg:
            raise RuntimeError("write a commit message")
        if req.get("all"):
            _git(root, "add", "-A")
        _git(root, "commit", "-q", "-F", "-", input=msg)
    elif op == "push":
        st = git_status(root)
        if not st["remotes"]:
            raise RuntimeError("this repository has no remote")
        if st["upstream"]:
            _git(root, "push", timeout=180)
        else:
            _git(root, "push", "-u", st["remotes"][0], "HEAD", timeout=180)
    elif op == "worktree_add":  # 新对话的独立 worktree：<仓库>.worktrees/<名字>，分支 spark/<名字>
        name = re.sub(r"[^\w.-]+", "-", req.get("name") or time.strftime("%m%d-%H%M%S")).strip(".-")[:50] or "chat"
        base = os.path.join(os.path.dirname(root), os.path.basename(root) + ".worktrees")
        path, n = os.path.join(base, name), 2
        while os.path.exists(path):
            path = os.path.join(base, f"{name}-{n}")
            n += 1
        branch = "spark/" + os.path.basename(path)
        os.makedirs(base, exist_ok=True)
        _git(root, "worktree", "add", "-q", "-b", branch, path, "HEAD", timeout=120)
        return {"path": path, "branch": branch, "repo": root, "copied": worktree_include(root, path)}
    elif op == "worktree_remove":
        st = git_status(root)
        if not st["worktree"]:
            raise RuntimeError("this folder is not a Spark worktree")
        _git(st["main"], "worktree", "remove", *(["--force"] if req.get("force") else []), root, timeout=120)
        if req.get("delete_branch") and st["branch"] and st["branch"].startswith("spark/"):
            _git(st["main"], "branch", "-D", st["branch"], check=False)
        return {"ok": True, "main": st["main"]}
    elif op == "merge":  # worktree 的分支并回主工作区当前的分支
        st = git_status(root)
        if not st["worktree"]:
            raise RuntimeError("this folder is not a worktree")
        if any(not f.get("untracked") for f in st["files"]):
            raise RuntimeError("commit or discard the changes in this worktree first")
        r = subprocess.run(["git", "-C", st["main"], "merge", "--no-edit", st["branch"]], capture_output=True, text=True, errors="replace", timeout=120)
        if r.returncode:
            subprocess.run(["git", "-C", st["main"], "merge", "--abort"], capture_output=True, timeout=60)
            raise RuntimeError((r.stdout + r.stderr).strip()[-600:])
        return {"ok": True, "out": r.stdout.strip()[-600:], "main": st["main"], "into": st["main_branch"]}
    else:
        raise RuntimeError(f"unknown git op {op}")
    return git_status(root)


def search_chats(q, engines=("claude", "codex"), limit=60):
    """在 Claude（~/.claude/projects）和 Codex（~/.codex/sessions）的记录里找包含 q 的用户 / 助手消息（不分大小写）。"""
    ql, out = q.lower(), []
    cands = [("claude", p) for p in glob.glob(os.path.join(ROOT, "*", "*.jsonl"))] if "claude" in engines else []
    xroot = os.path.join(os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"), "sessions")
    if "codex" in engines:
        cands += [("codex", p) for p in glob.glob(os.path.join(xroot, "**", "rollout-*.jsonl"), recursive=True)]
    cands.sort(key=lambda x: os.path.getmtime(x[1]), reverse=True)
    t0 = time.time()
    for eng, p in cands[:3000]:
        if time.time() - t0 > 20 or len(out) >= limit:
            break
        try:
            with open(p, "rb") as f:
                data = f.read()
        except OSError:
            continue
        if ql.encode() not in data.lower():
            continue
        cwd = title = sid = snip = None
        for line in data.decode(errors="replace").splitlines():
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if eng == "claude":
                cwd = cwd or d.get("cwd")
                if d.get("type") not in ("user", "assistant") or d.get("isSidechain") or d.get("isMeta"):
                    continue
                c = (d.get("message") or {}).get("content")
                text = c if isinstance(c, str) else "\n".join(x.get("text", "") for x in c or [] if isinstance(x, dict) and x.get("type") == "text")
                if d["type"] == "user" and not title and real_prompt(text):
                    title = " ".join(text.split())[:120]
                sid = os.path.basename(p)[:-6]
            else:
                pl = d.get("payload") or {}
                if d.get("type") == "session_meta":
                    sid, cwd = pl.get("id"), pl.get("cwd")
                    continue
                if pl.get("type") != "message" or pl.get("role") not in ("user", "assistant"):
                    continue
                text = "\n".join(x.get("text", "") for x in pl.get("content") or [] if isinstance(x, dict))
                if pl["role"] == "user" and not title and text.strip() and not text.lstrip().startswith("<"):
                    title = " ".join(text.split())[:120]
            if not snip and text and ql in text.lower():
                k = text.lower().index(ql)
                snip = " ".join(text[max(0, k - 80):k + len(q) + 120].split())
        if snip and sid:
            out.append({"engine": eng, "id": sid, "cwd": cwd, "title": title, "snippet": snip, "mtime": os.path.getmtime(p)})
    return out


# ---------------------------------------------------------------- 配置：说明文件、技能、MCP、钩子（只列出，说明文件和 SKILL.md 可编辑）
def _rj(p):
    try:
        with open(p) as f:
            return json.load(f)
    except Exception:
        return None


def _front(p):
    """SKILL.md 开头的 name / description。"""
    try:
        with open(p, errors="replace") as f:
            head = f.read(4000)
    except OSError:
        return {}
    m = re.match(r"---\s*\n(.*?)\n---", head, re.S)
    out, key, block = {}, None, None
    for line in (m.group(1).splitlines() if m else []):
        if block is not None and (line.startswith((" ", "\t")) or not line.strip()):  # description: > / | 的续行
            block.append(line.strip())
            out[key] = " ".join(x for x in block if x)
            continue
        block = None
        if ":" in line and not line.startswith(" "):
            key, v = line.split(":", 1)
            key, v = key.strip(), v.strip()
            if v in (">", "|", ">-", "|-", ">+", "|+"):
                block, v = [], ""
            out[key] = v.strip('"').strip("'")
    return out


def _cmdline(x):
    """MCP 服务器的启动方式：命令或网址（不带环境变量和请求头，里面常有密钥）。"""
    if not isinstance(x, dict):
        return ""
    if x.get("url"):
        return x["url"].split("?")[0]
    return " ".join([str(x.get("command") or "")] + [str(a) for a in (x.get("args") or [])])[:300]


def cfg_paths(req):
    home = os.path.expanduser("~")
    cwd = os.path.expanduser(req.get("cwd") or "~")
    cdir = os.path.expanduser(req.get("claude") or os.environ.get("CLAUDE_CONFIG_DIR") or "~/.claude")
    xdir = os.path.expanduser(req.get("codex") or os.environ.get("CODEX_HOME") or "~/.codex")
    return home, cwd, cdir, xdir


def cfg_list(req):
    home, cwd, cdir, xdir = cfg_paths(req)
    proj = cwd != home
    ins = [("claude", "user", os.path.join(cdir, "CLAUDE.md")), ("codex", "user", os.path.join(xdir, "AGENTS.md")),
           ("antigravity", "user", os.path.join(home, ".gemini", "GEMINI.md"))]
    if proj:
        ins += [("claude", "project", os.path.join(cwd, "CLAUDE.md")), ("claude", "local", os.path.join(cwd, "CLAUDE.local.md")),
                ("codex", "project", os.path.join(cwd, "AGENTS.md")), ("antigravity", "project", os.path.join(cwd, "GEMINI.md"))]
    files = [{"engine": e, "scope": sc, "path": p, "exists": os.path.isfile(p), "size": os.path.getsize(p) if os.path.isfile(p) else 0} for e, sc, p in ins]
    skills = []
    for eng, sc, d in [("claude", "user", os.path.join(cdir, "skills")), ("claude", "project", os.path.join(cwd, ".claude", "skills")),
                       ("codex", "user", os.path.join(xdir, "skills")), ("codex", "project", os.path.join(cwd, ".agents", "skills")),
                       ("codex", "user", os.path.join(home, ".agents", "skills"))]:
        if sc == "project" and not proj:
            continue
        for sp in sorted(glob.glob(os.path.join(d, "*", "SKILL.md")))[:200]:
            fm = _front(sp)
            skills.append({"engine": eng, "scope": sc, "path": sp, "name": fm.get("name") or os.path.basename(os.path.dirname(sp)),
                           "description": (fm.get("description") or "")[:300]})
    mcp = []
    cj = _rj(os.path.join(cdir, ".claude.json")) or _rj(os.path.join(home, ".claude.json")) or {}
    for n, x in (cj.get("mcpServers") or {}).items():
        mcp.append({"engine": "claude", "scope": "user", "name": n, "run": _cmdline(x)})
    for n, x in (((cj.get("projects") or {}).get(cwd) or {}).get("mcpServers") or {}).items():
        mcp.append({"engine": "claude", "scope": "local", "name": n, "run": _cmdline(x)})
    if proj:
        for n, x in ((_rj(os.path.join(cwd, ".mcp.json")) or {}).get("mcpServers") or {}).items():
            mcp.append({"engine": "claude", "scope": "project", "name": n, "run": _cmdline(x)})
    try:
        import tomllib
        with open(os.path.join(xdir, "config.toml"), "rb") as f:
            ct = tomllib.load(f)
        for n, x in (ct.get("mcp_servers") or {}).items():
            mcp.append({"engine": "codex", "scope": "user", "name": n, "run": _cmdline(x), "off": x.get("enabled") is False})
    except Exception:
        pass
    for n, x in ((_rj(os.path.join(home, ".gemini", "settings.json")) or {}).get("mcpServers") or {}).items():
        mcp.append({"engine": "antigravity", "scope": "user", "name": n, "run": _cmdline(x)})
    hooks = []
    for sc, sp in [("user", os.path.join(cdir, "settings.json")), ("project", os.path.join(cwd, ".claude", "settings.json")),
                   ("local", os.path.join(cwd, ".claude", "settings.local.json"))]:
        if sc != "user" and not proj:
            continue
        for ev, groups in ((_rj(sp) or {}).get("hooks") or {}).items():
            for g in groups if isinstance(groups, list) else []:
                for h in g.get("hooks") or []:
                    hooks.append({"engine": "claude", "scope": sc, "event": ev, "matcher": g.get("matcher") or "", "command": str(h.get("command") or h.get("url") or h.get("type"))[:300], "file": sp})
    return {"cwd": cwd, "files": files, "skills": skills, "mcp": mcp, "hooks": hooks}


def cfg_file(req):
    """读 / 写一个说明文件或 SKILL.md（只允许 cfg_list 列出的那些路径）。"""
    lst = cfg_list(req)
    p = os.path.realpath(os.path.expanduser(req.get("path") or ""))
    ok = {os.path.realpath(x["path"]) for x in lst["files"]} | {os.path.realpath(x["path"]) for x in lst["skills"]}
    if p not in ok:
        return {"error": "only instruction files and SKILL.md files can be edited here"}
    if req.get("op") == "write":
        txt = req.get("content")
        if not isinstance(txt, str) or len(txt) > 1_000_000:
            return {"error": "bad content"}
        os.makedirs(os.path.dirname(p), exist_ok=True)
        tmp = p + ".spark-tmp"
        with open(tmp, "w") as f:
            f.write(txt)
        os.replace(tmp, p)
        return {"ok": True, "path": p, "size": len(txt.encode())}
    try:
        with open(p, errors="replace") as f:
            return {"path": p, "content": f.read(1_000_000), "exists": True}
    except FileNotFoundError:
        return {"path": p, "content": "", "exists": False}


def drop_b64(v):
    """toolUseResult 里的图片 base64：message 里已有同一份，页面也不用；截图多的对话能少一半。"""
    if isinstance(v, dict):
        img = "media_type" in v or "mimeType" in v
        return {k: "" if isinstance(x, str) and len(x) > 2048 and (k == "base64" or (k == "data" and img)) else drop_b64(x) for k, x in v.items()}
    if isinstance(v, list):
        return [drop_b64(x) for x in v]
    return v


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
    if cmd in ("cfg", "cfgfile"):
        req = json.loads(sys.stdin.read() or "{}")
        print(json.dumps(cfg_list(req) if cmd == "cfg" else cfg_file(req)))
        return
    files = glob.glob(os.path.join(ROOT, "*", "*.jsonl"))
    if cmd == "list":
        limit = int(sys.argv[2]) if len(sys.argv) > 2 else 60
        out = []
        for p in sorted(files, key=os.path.getmtime, reverse=True):
            cwd, title = summarize(p)
            if title:  # 没有任何用户输入的对话（如只做过初始化）不列出
                st = os.stat(p)
                out.append({"id": os.path.basename(p)[:-6], "cwd": cwd, "title": title, "mtime": st.st_mtime, "size": st.st_size})
            if len(out) >= limit:
                break
        print(json.dumps(out))
    elif cmd == "move":
        try:
            print(json.dumps(move_chat(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else None)))
        except (OSError, ValueError) as e:
            print(json.dumps({"error": str(e)}))
    elif cmd == "compact-summary":
        path = next((p for p in files if os.path.basename(p) == sys.argv[2] + ".jsonl"), None)
        print(json.dumps({"summary": compact_summary(path) if path else None, "found": bool(path)}))
    elif cmd == "codex-meta":
        try:
            print(json.dumps(codex_meta(sys.argv[2], sys.argv[3])))
        except (OSError, ValueError) as e:
            print(json.dumps({"patched": False, "error": str(e)}))
    elif cmd == "folder-move":
        try:
            print(json.dumps(folder_move(sys.argv[2], sys.argv[3])))
        except (OSError, ValueError) as e:
            print(json.dumps({"error": str(e)}))
    elif cmd == "dir-move":
        src, dst = os.path.expanduser(sys.argv[2]), os.path.expanduser(sys.argv[3])
        unf = os.path.realpath(os.path.expanduser("~/.spark/chats")) + "/"
        if not os.path.realpath(dst).startswith(unf) or not os.path.isdir(src) or os.path.lexists(dst):
            print(json.dumps({"error": "cannot move the folder back"}))
        else:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.move(src, dst)
            print(json.dumps({"dest": dst}))
    elif cmd == "chats-md":
        d = os.path.expanduser(sys.argv[2])
        path = os.path.join(d, "CHATS.md")
        try:
            with open(path, encoding="utf-8") as f:
                old = f.read()
        except FileNotFoundError:
            old = None
        atomic_write(path, chats_md_merge(old, sys.stdin.read(), sys.argv[3] if len(sys.argv) > 3 else "Chats"), 0o644)
        print(json.dumps({"path": path, "created": old is None}))
    elif cmd == "report-write":
        try:
            print(json.dumps(report_write(sys.argv[2], sys.stdin.read())))
        except (OSError, ValueError) as e:
            print(json.dumps({"error": str(e)}))
    elif cmd == "context-write":  # context-write <项目目录> <名字>：stdin 写到 <项目>/.spark/context/<名字>.md（重名加 -2、-3…，从不覆盖）
        try:
            d = os.path.expanduser(sys.argv[2])
            name = re.sub(r"[^\w.-]+", "-", sys.argv[3]).strip(".-")[:60] or "topic"
            if not os.path.isdir(d):
                raise FileNotFoundError("project folder not found")
            cdir = os.path.join(d, ".spark", "context")
            os.makedirs(cdir, exist_ok=True)
            path, k = os.path.join(cdir, name + ".md"), 1
            while os.path.exists(path):
                k += 1
                path = os.path.join(cdir, f"{name}-{k}.md")
            atomic_write(path, sys.stdin.read(), 0o644)
            print(json.dumps({"path": path}))
        except (OSError, ValueError) as e:
            print(json.dumps({"error": str(e)}))
    elif cmd == "track-read":
        try:
            print(json.dumps(track_read(json.loads(sys.stdin.read() or "{}"))))
        except (ValueError, KeyError) as e:
            print(json.dumps({"error": str(e)[:300]}))
    elif cmd == "report-where":
        print(json.dumps({"path": report_path(os.path.expanduser(sys.argv[2]))}))
    elif cmd == "report-read":
        print(json.dumps(report_read(sys.argv[2])))
    elif cmd == "delete":
        sid = sys.argv[2]
        for p in files:
            if os.path.basename(p) == sid + ".jsonl":
                os.remove(p)
                print("deleted")
    elif cmd == "b64":
        try:
            print(json.dumps(b64_file(sys.argv[2])))
        except OSError as e:
            print(json.dumps({"error": str(e)}))
    elif cmd == "files":
        try:
            print(json.dumps(list_files(sys.argv[2])))
        except OSError as e:
            print(json.dumps({"error": str(e)}))
    elif cmd == "git":
        try:
            print(json.dumps(git_op(json.loads(sys.stdin.read() or "{}"))))
        except (RuntimeError, OSError, subprocess.SubprocessError, KeyError) as e:
            print(json.dumps({"error": str(e)[-600:]}))
    elif cmd == "search":
        print(json.dumps({"items": search_chats(" ".join(sys.argv[3:]), (sys.argv[2],) if sys.argv[2] != "all" else ("claude", "codex"))}))
    elif cmd == "forkpoint":
        path = next((p for p in files if os.path.basename(p) == sys.argv[2] + ".jsonl"), None)
        print(json.dumps(fork_point(path, int(sys.argv[3]), sys.stdin.read()) if path else {"error": "conversation not found"}))
    elif cmd == "read":
        sid = sys.argv[2]
        upto = sys.argv[4] if len(sys.argv) > 4 and sys.argv[3] == "--upto" else None
        path = next((p for p in files if os.path.basename(p) == sid + ".jsonl"), None)
        if not path:
            sys.exit("not found")
        with open(path, errors="replace") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if upto and d.get("uuid") == upto:
                    break
                if d.get("type") in ("user", "assistant") and not d.get("isSidechain") and not d.get("isMeta"):
                    if d["type"] == "user" and isinstance(d.get("message", {}).get("content"), str) \
                            and not real_prompt(d["message"]["content"]):
                        continue
                    if "toolUseResult" in d:
                        d["toolUseResult"] = drop_b64(d["toolUseResult"])
                    print(json.dumps({k: d[k] for k in ("type", "message", "uuid", "timestamp", "toolUseResult") if k in d}))


if __name__ == "__main__":
    main()
