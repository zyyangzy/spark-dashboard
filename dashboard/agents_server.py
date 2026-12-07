#!/usr/bin/env python3
"""Spark Agents：Claude Code / Codex / opencode / Antigravity 的全屏界面（用户服务 spark-agents，127.0.0.1:11005，Caddy /agents）。

和官方 VS Code 插件一样直接驱动 CLI 的程序化接口，本机或经 SSH 在已连接的服务器上运行：
  - Claude Code：每个对话一个 `claude -p --input-format/--output-format stream-json --permission-prompt-tool stdio`
    进程，权限确认走 control_request / control_response
  - Codex：每台机器一个 `codex app-server`（stdio JSON-RPC），所有对话（thread）复用
  - opencode：面板的 spark-opencode 服务（opencode serve）的 HTTP API + 事件流，仅本机
  - Antigravity：每个对话一个 `agy acp`（Agent Client Protocol，stdio JSON-RPC），权限确认走 session/request_permission
多账户：每个引擎可以有多个配置目录（见「账户」一节），对话记住自己用的账户。
浏览器经 SSE 收事件（断线后按序号补发），经 POST 发消息、审批、中断。
独立于面板后端运行，面板重启不影响进行中的对话。
"""
import base64, glob, json, os, posixpath, re, shlex, subprocess, sys, threading, time, uuid, zlib
import urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
CONF = os.path.join(HOME, ".config/spark")
LAUNCH = os.path.join(HERE, "agent-launch.sh")
HIST = os.path.join(HERE, "agent_hist.py")
PAGE = os.path.join(HERE, "agents.html")
STATE = os.environ.get("SPARK_AGENTS_STATE") or os.path.join(HOME, ".local/share/spark/agents")
PORT = int(os.environ.get("SPARK_AGENTS_PORT") or 11005)  # 测试时可另起一个实例
ALLOWED_HOST = re.compile(r"^(localhost|127\.0\.0\.1|[\w.-]+\.localhost|[\w.-]+\.ts\.net)(:\d+)?$")
LOCAL_PATH = (f"{HOME}/.local/share/mise/command-wrappers/bin:{HOME}/.local/share/mise/shims:{HOME}/.local/bin:"
              "/usr/local/bin:/usr/bin")

CLAUDE_MODES = ("default", "acceptEdits", "plan", "auto", "bypassPermissions")
EFFORTS = ("minimal", "none", "low", "medium", "high", "xhigh", "max")
EFFORT_RE = re.compile(r"[\w-]{1,30}")  # 各家的档位在变（Codex 已有 ultra）：只检查格式，由引擎自己判断


def effort_ok(e):
    return bool(e) and bool(EFFORT_RE.fullmatch(e))
claude_models = {}  # 目标机器 -> Claude Code initialize 返回的模型列表（带版本号，按账号/版本而不同）
# Codex 模式 -> (approvalPolicy, sandbox)，与官方插件的 Chat / Agent / Agent (full access) 对应
CODEX_MODES = {"read-only": ("on-request", "read-only"), "auto": ("on-request", "workspace-write"),
               "auto-review": ("on-request", "workspace-write"), "full-access": ("never", "danger-full-access")}
CODEX_REVIEWER = {"auto-review": "auto_review"}  # "替我审批"：由 Codex 的审查子代理按风险决定，不来问用户
IMG_MIME = ("image/png", "image/jpeg", "image/gif", "image/webp")


def read_attachment(target, path):
    """会话所在机器上的文件 -> (mime, base64)；失败抛异常。"""
    d = hist_json(target, "b64", path, timeout=90)
    return d["mime"], d["data"]


def image_parts(target, paths, pdf=False):
    """附件里的图片（和 Claude 的 PDF）：[(path, mime, data)]；读不到的跳过（路径仍在消息正文里）。"""
    out = []
    for p in paths or []:
        ext = os.path.splitext(p)[1].lower()
        if ext not in (".png", ".jpg", ".jpeg", ".gif", ".webp") and not (pdf and ext == ".pdf"):
            continue
        try:
            mime, data = read_attachment(target, p)
        except Exception:
            continue
        if mime in IMG_MIME or (pdf and mime == "application/pdf"):
            out.append((p, mime, data))
    return out


def send_static(h, path, ctype):
    """静态文件（两页共用的 glass_gl.js）：带 ETag 的协商缓存——浏览器每次用 If-None-Match 问一下，没变就回 304，
    部署新版本后马上生效（页面本身是 no-store）。"""
    st = os.stat(path)
    etag = f'"{int(st.st_mtime_ns):x}-{st.st_size:x}"'
    if h.headers.get("If-None-Match") == etag:
        h.send_response(304)
        h.send_header("ETag", etag)
        h.send_header("Cache-Control", "no-cache")
        h.end_headers()
        return
    with open(path, "rb") as f:
        body = f.read()
    h.send_response(200)
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Length", str(len(body)))
    h.send_header("ETag", etag)
    h.send_header("Cache-Control", "no-cache")
    h.end_headers()
    h.wfile.write(body)


def read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def servers():
    return read_json(os.path.join(CONF, "servers.json"), [])


def server(name):
    s = next((x for x in servers() if x["name"] == name), None)
    if not s:
        raise ValueError(f"unknown server {name}")
    return s


def ssh_base(name):
    return ["ssh", "-F", os.path.join(CONF, "ssh_config"), "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
            f"spark-{name}"]


def bin_override(target, tool):
    return (read_json(os.path.join(CONF, "agents.json"), {}).get(target) or {}).get(tool, "")


_unreach = {}  # 机器 -> (时间, 错误)：ssh 连不上
_synced = {}  # 机器 -> (时间, 本地脚本的 mtime)：10 分钟内脚本没变就不再同步（每次打开对话省两次 ssh）


def sync_helpers(target):
    """把启动器和历史脚本同步到远程 <base>/agents/（经 ControlMaster，很快）。"""
    d = f"{server(target)['base']}/agents"
    stamp = tuple(os.path.getmtime(x) for x in (LAUNCH, HIST))
    bad = _unreach.get(target)
    if bad and time.time() - bad[0] < 30:  # 刚连不上的机器：30 秒内直接报错（每次重试要等 10 秒超时）
        raise RuntimeError(bad[1])
    hit = _synced.get(target)
    if hit and hit[1] == stamp and time.time() - hit[0] < 600:
        return d
    for src in (LAUNCH, HIST):
        with open(src, "rb") as f:
            r = subprocess.run(ssh_base(target) + [f"mkdir -p {shlex.quote(d)} && cat > {shlex.quote(d)}/"
                                                    f"{os.path.basename(src)} && chmod 700 {shlex.quote(d)}/{os.path.basename(src)}"],
                               stdin=f, capture_output=True, timeout=60)
        if r.returncode:
            _synced.pop(target, None)
            msg = f"cannot reach {target}: " + r.stderr.decode(errors="replace").strip()[-200:]
            if r.returncode == 255:  # ssh 本身失败（网络 / 认证），不是远程命令出错
                _unreach[target] = (time.time(), msg)
            raise RuntimeError(msg)
    _synced[target] = (time.time(), stamp)
    _unreach.pop(target, None)
    return d


ACCT_ENV = {"claude": "CLAUDE_CONFIG_DIR", "codex": "CODEX_HOME", "agy": "AGY_HOME"}  # Antigravity 另加 --gemini_dir 参数


def acct_set(tool, acct):
    """选用的账户 -> 启动器的 SPARK_SET（空 = 默认账户，不覆盖）。"""
    k = ACCT_ENV.get(tool)
    return f"{k}={acct}" if k and acct else ""


def tool_cmd(target, tool, cwd, args, acct="", tty=False):
    """在目标机器上以登录环境（bash -i 读 ~/.bashrc）运行 claude / codex / agy，返回 Popen 参数。
    acct：账户目录（CLAUDE_CONFIG_DIR / CODEX_HOME），由启动器在 ~/.bashrc 之后设置。"""
    run = ["exec", tool, cwd, bin_override(target, tool), "--", *args]
    st = acct_set(tool, acct)
    if target == "local":
        return (["env", "SPARK_SET=" + st] if st else []) + ["bash", "-i", LAUNCH, *run]
    d = sync_helpers(target)
    pre = f"SPARK_SET={shlex.quote(st)} " if st else ""
    return ssh_base(target) + ["-tt" if tty else "-T", pre + "bash -i " + " ".join(shlex.quote(x) for x in [f"{d}/agent-launch.sh", *run])]


_renv = {}  # 远程机器 -> (时间, {"py": python3 的路径, "vars": ~/.bashrc 里设的账户目录变量})


def remote_env(target):
    """远程登录环境里的 python3 和 CLAUDE_CONFIG_DIR / CODEX_HOME（bash -i 读 ~/.bashrc 很慢，有的机器要近 2 秒）：
    每台机器取一次（1 小时），之后 agent_hist.py 直接用这个 python3 运行。取不到返回 None（照旧用 bash -ic）。"""
    hit = _renv.get(target)
    if hit and time.time() - hit[0] < 3600:
        return hit[1]
    probe = 'printf "@@SPARK_ENV@@%s\\t%s\\t%s\\t%s\\n" "$(command -v python3)" "${CLAUDE_CONFIG_DIR:-}" "${CODEX_HOME:-}" "$(command -v gzip)"'
    try:
        r = subprocess.run(ssh_base(target) + ["bash -ic " + shlex.quote(probe)], capture_output=True, text=True, errors="replace",
                           timeout=60, stdin=subprocess.DEVNULL)
        line = next((x for x in r.stdout.splitlines() if x.startswith("@@SPARK_ENV@@")), None)
    except (OSError, subprocess.SubprocessError):
        line = None
    if not line:
        return None
    py, cdir, xdir, gz = (line[len("@@SPARK_ENV@@"):].split("\t") + ["", "", "", ""])[:4]
    env = {"py": py.strip() or "python3", "vars": {k: v for k, v in (("CLAUDE_CONFIG_DIR", cdir), ("CODEX_HOME", xdir)) if v.strip()},
           "gzip": bool(gz.strip())}
    _renv[target] = (time.time(), env)
    return env


def run_hist(target, *args, timeout=60, acct="", tool="claude", input=None):
    """在目标机器上运行 agent_hist.py（tool 决定 acct 是 CLAUDE_CONFIG_DIR 还是 CODEX_HOME）；input 经 stdin 传入。"""
    st = acct_set(tool, acct)
    if target == "local":
        cmd = ["python3", "-I", HIST, *args]
    else:
        d = sync_helpers(target)
        run = " ".join(shlex.quote(x) for x in [f"{d}/agent_hist.py", *args])
        env = remote_env(target)
        if env:  # 不经 bash -i：用登录环境里记下的 python3 和账户目录变量；读对话记录（可能几 MB）时压缩传回
            pre = " ".join(f"{k}={shlex.quote(v)}" for k, v in env["vars"].items())
            gz = env.get("gzip") and args and args[0] == "read"
            cmd = ssh_base(target) + [f"env {pre} " + (f"SPARK_SET={shlex.quote(st)} " if st else "") + f"{shlex.quote(env['py'])} {run}"
                                      + (" | gzip -1" if gz else "")]
            if gz:
                r = subprocess.run(cmd, capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL, env={**os.environ, "PATH": LOCAL_PATH})
                try:
                    return zlib.decompress(r.stdout, 31).decode(errors="replace") if r.stdout else ""
                except zlib.error:
                    return ""
        else:
            cmd = ssh_base(target) + [(f"SPARK_SET={shlex.quote(st)} " if st else "") + "bash -ic " + shlex.quote("python3 " + run)]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout, input=input,
                       stdin=None if input is not None else subprocess.DEVNULL,
                       env={**os.environ, "PATH": LOCAL_PATH, **({"SPARK_SET": st} if st else {})})
    return r.stdout


def hist_json(target, *args, **kw):
    """agent_hist.py 的一行 JSON 输出；{"error": …} 变成异常。"""
    out = run_hist(target, *args, **kw)
    line = next((x for x in reversed(out.splitlines()) if x.startswith("{")), None)
    if not line:
        raise RuntimeError(f"agent_hist {args[0]} failed on {target}")
    d = json.loads(line)
    if d.get("error"):
        raise ValueError(d["error"])
    return d


def popen(cmd):
    return subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            errors="replace", bufsize=1, env={**os.environ, "PATH": LOCAL_PATH, "TERM": "dumb"},
                            start_new_session=True)


# ---------------------------------------------------------------- 会话

sessions = {}  # id -> Session
slock = threading.Lock()


def live_sessions():
    """sessions 的快照（在 slock 里拍）：别的线程同时增删会话时遍历不会抛 "dictionary changed size during iteration"。
    注意：已经持有 slock 时不要调用（Lock 不可重入）。"""
    with slock:
        return list(sessions.values())


def unregister(s):
    """从 sessions 里拿掉，并唤醒正在等事件的 SSE 流（它们看到会话没了就结束，不再每 15 秒空等一次）。"""
    with slock:
        sessions.pop(s.id, None)
    with s.cond:
        s.cond.notify_all()


class Session:
    """一个对话。events 是发给浏览器的事件序列（CLI 原始消息 + 少量 spark_* 本地事件），按序号补发。"""

    def __init__(self, engine, target, cwd, model, mode, title="", effort=None):
        self.id = uuid.uuid4().hex[:12]
        self.engine, self.target, self.cwd, self.model, self.mode = engine, target, cwd, model, mode
        self.effort = effort
        self.title, self.created, self.updated = title, time.time(), time.time()
        self.events, self.cond = [], threading.Condition()
        self.status = "starting"  # starting / idle / running / waiting / disconnected / error
        self.revive_lock = threading.Lock()
        self.native_id = None     # Claude session_id / Codex threadId
        self.pending = {}         # 待审批：请求 id -> 事件
        self.error = None
        self.acct = ""            # 账户目录（"" = 默认账户）
        self.ephemeral = False    # 临时提问：不进对话列表，关掉后连记录一起删
        self.watch, self.seen = 0, time.time()   # 正在看它的页面数 / 最后有人看的时间（临时提问没人看久了自动清理）
        self.queue = []           # 排队的消息：这一轮结束后按顺序发出（[{id, text, images}]）
        self.qlock = threading.Lock()
        self.sent = {}            # 页面给每条消息的 id -> "busy" / "ok"：断线后重试不会发两遍
        self.fork = None          # 分叉出来的新对话：{"from": 原对话的原生 id, "at": 分叉点}，start 时用

    def emit(self, ev):
        with self.cond:
            self.events.append(ev)
            self.updated = time.time()
            self.cond.notify_all()
        try:
            trk_observe(self, ev)   # 助手启动了后台任务：自动追踪
            link_observe(self, ev)  # 助手给了一个本机 / 服务器上的网址：自动转发成能直接打开的
        except Exception as e:
            print("trackers:", repr(e)[:300], file=sys.stderr, flush=True)

    def set_status(self, st, error=None):
        self.status, self.error = st, error or self.error
        self.emit({"type": "spark_status", "status": st, "error": error})
        if self.native_id:
            try:
                save_index()  # 随时更新索引：服务重启后能列出并重连（Claude 的会话 id 要等 init 之后才有）
            except Exception:
                pass
        if st == "idle" and self.queue and not getattr(self, "closed", False):
            threading.Thread(target=self._drain, daemon=True).start()

    def emit_queue(self):
        self.emit({"type": "spark_queue", "items": [{"id": q["id"], "text": q["text"], "images": q.get("images") or []} for q in self.queue]})

    def enqueue(self, text, images=None):
        with self.qlock:
            q = {"id": uuid.uuid4().hex[:8], "text": text, "images": images or []}
            self.queue.append(q)
        self.emit_queue()
        if self.status == "idle":  # 刚好结束了
            threading.Thread(target=self._drain, daemon=True).start()
        return q["id"]

    def unqueue(self, qid):
        with self.qlock:
            hit = next((q for q in self.queue if q["id"] == qid), None)
            if hit:
                self.queue.remove(hit)
        self.emit_queue()
        return hit

    def _drain(self):
        """一轮结束：发出排队的下一条（一次一条，下一条等这一轮也结束）。"""
        time.sleep(0.4)
        with self.qlock:
            if self.status != "idle" or not self.queue:
                return
            q = self.queue.pop(0)
        self.emit_queue()
        try:
            self.send(q["text"], images=q.get("images"))
        except Exception as e:
            self.emit({"type": "spark_error", "message": f"queued message not sent: {e}"})

    def revive(self, force=False):
        """进程或 SSH 断开后重新连上：从磁盘上的对话记录重建事件流（中间漏掉的也补回来），再继续。"""
        with self.revive_lock:
            if self.status not in ("disconnected", "error") or not self.native_id:
                return
            self.pending.clear()
            self.emit({"type": "spark_reset"})  # 前端清空后按下面的历史重新渲染
            self.set_status("starting")
            try:
                self.start(self.native_id, force=force)
            except Exception as e:
                self.set_status("disconnected", str(e))
                raise
            save_index()

    def summary(self):
        return {"id": self.id, "engine": self.engine, "target": self.target, "cwd": self.cwd, "model": self.model, "effort": self.effort,
                "mode": self.mode, "title": self.title, "created": self.created, "updated": self.updated,
                "status": self.status, "native_id": self.native_id, "error": self.error, "pending": len(self.pending),
                "acct": self.acct, "account": acct_id(self.engine, self.target, self.acct), **({"ephemeral": True} if self.ephemeral else {}),
                **({"queued": len(self.queue)} if self.queue else {}), **({"fast": True} if getattr(self, "fast", False) else {})}


BTW_PROMPT = ("[Side question asked with /btw while the main task continues. Answer briefly from the conversation so far. "
              "Do not use tools, run commands or change anything; this exchange is not kept in the conversation.]\n\n")


def _btw_run(self, q):
    bid = uuid.uuid4().hex[:8]
    self.emit({"type": "spark_btw", "id": bid, "q": q, "status": "run", "time": time.time()})

    def go():
        try:
            if not self.native_id:
                raise ValueError("the conversation has not started yet")
            ans = self.btw_answer(q)
            self.emit({"type": "spark_btw", "id": bid, "status": "done", "answer": ans or "(no answer)"})
        except Exception as e:
            self.emit({"type": "spark_btw", "id": bid, "status": "error", "error": str(e)[-500:]})
    threading.Thread(target=go, daemon=True).start()
    return bid


def _rename(self, title):
    title = " ".join((title or "").split())[:120]
    if not title:
        raise ValueError("empty title")
    self.title = title
    self.emit({"type": "spark_title", "title": title})
    if self.native_id:  # 侧栏 / 归档里也用这个名字（见 chat_rename）
        store_edit(META_FILE, self.target, chat_key(self.engine, acct_id(self.engine, self.target, self.acct), self.native_id), {"title": title})
    if self.engine == "codex" and self.native_id and not self.srv.dead:
        try:
            self.srv.request("thread/name/set", {"threadId": self.native_id, "name": title}, timeout=20)
        except Exception:
            pass
    save_index()


Session.btw = _btw_run
Session.rename = _rename


class ClaudeSession(Session):
    def start(self, resume=None, force=False):
        self.waiters = {}
        args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--include-partial-messages", "--permission-prompt-tool", "stdio", "--permission-mode", self.mode]
        if self.mode == "bypassPermissions":
            args.append("--allow-dangerously-skip-permissions")
        if self.model:
            args += ["--model", self.model]
        if self.effort:
            args += ["--effort", self.effort]
        if resume:
            self.native_id = resume
            for line in run_hist(self.target, "read", resume, acct=self.acct).splitlines():  # 先把历史消息放进事件流
                try:
                    self.emit({**json.loads(line), "spark_history": True})
                except ValueError:
                    pass
            args += ["--resume", resume]
        elif self.fork:  # 分叉：带上原对话（到分叉点为止）的记录，新的会话 id 在第一条消息后由 init 给出
            f = self.fork
            at = f.get("point") or {}
            if f.get("from") and (at.get("parent") or not f.get("at")):
                for line in run_hist(self.target, "read", f["from"], *(["--upto", at["uuid"]] if at.get("uuid") else []), acct=self.acct).splitlines():
                    try:
                        self.emit({**json.loads(line), "spark_history": True})
                    except ValueError:
                        pass
                args += ["--resume", f["from"], "--fork-session"] + (["--resume-session-at", at["parent"]] if at.get("parent") else [])
        self.proc = popen(tool_cmd(self.target, "claude", self.cwd, args, self.acct))
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._stderr, daemon=True).start()
        self._write({"type": "control_request", "request_id": "init-" + self.id, "request": {"subtype": "initialize", "hooks": None}})
        self.set_status("idle")

    def _write(self, msg):
        try:
            self.proc.stdin.write(json.dumps(msg) + "\n")
            self.proc.stdin.flush()
        except (BrokenPipeError, ValueError, OSError, AttributeError):
            self.set_status("disconnected", "the claude process is not running")
            raise ValueError("disconnected — reconnecting")

    def _stderr(self):
        tail = []
        for line in self.proc.stderr:
            tail = (tail + [line.rstrip()])[-6:]
        self.stderr_tail = "\n".join(x for x in tail if "job control" not in x and "process group" not in x)

    def _read(self):
        for line in self.proc.stdout:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                m = json.loads(line)
            except ValueError:
                continue
            t = m.get("type")
            if t == "spark_error":
                self.set_status("error", m.get("message"))
                continue
            if t == "control_response":  # initialize 的回应里有命令、模型等，前端用得上
                rid = (m.get("response") or {}).get("request_id")
                w = self.waiters.pop(rid, None) if rid else None
                if w:  # Spark 自己发的请求（回退文件等）：交给等着的线程
                    w[1] = m.get("response") or {}
                    w[0].set()
                    continue
                ms = ((m.get("response") or {}).get("response") or {}).get("models")
                if ms:
                    claude_models[(self.target, self.acct)] = claude_model_list(ms)
                self.emit(m)
                continue
            if t == "control_request":
                req = m.get("request") or {}
                if req.get("subtype") in ("can_use_tool", "elicitation"):  # elicitation：MCP 服务器要用户填一个表单 / 打开链接
                    self.pending[m["request_id"]] = m
                    self.emit(m)
                    self.set_status("waiting")
                else:  # 其他控制请求（hook / MCP / elicitation 等）界面不支持：立即回复，免得 CLI 一直等
                    try:
                        self._write({"type": "control_response", "response": {
                            "subtype": "error", "request_id": m.get("request_id"),
                            "error": f"{req.get('subtype')} is not supported by Spark Agents"}})
                    except ValueError:
                        pass
                continue
            if t == "system" and m.get("subtype") == "init":
                self.native_id = m.get("session_id") or self.native_id
                self.model = m.get("model") or self.model
            self.emit(m)
            if t == "result":
                self.set_status("idle")
        proc = self.proc
        proc.wait()
        time.sleep(0.3)
        if self.proc is not proc or self.closed:  # 已经重连或被关闭
            return
        self.pending.clear()
        self.set_status("disconnected", None if proc.returncode in (0, -15, -9) else
                        (getattr(self, "stderr_tail", "") or f"exit {proc.returncode}")[-400:])

    def send(self, text, images=None):
        if not self.title:
            self.title = " ".join(text.split())[:120]
        parts = image_parts(self.target, images, pdf=True)
        content = text
        if parts:  # 图片 / PDF 直接给模型看（路径仍在正文里，需要时它也能自己读）
            content = [{"type": "text", "text": text}] + [
                {"type": "document" if mime == "application/pdf" else "image", "source": {"type": "base64", "media_type": mime, "data": data}}
                for _, mime, data in parts]
        self.emit({"type": "spark_user", "text": text, "time": time.time(), **({"images": [p for p, _, _ in parts]} if parts else {})})
        self._write({"type": "user", "message": {"role": "user", "content": content}, "parent_tool_use_id": None,
                     "session_id": self.native_id or ""})
        self.set_status("running")

    def request(self, req, timeout=60):
        """发一个控制请求并等回应（response 部分）。"""
        rid = "spark-" + uuid.uuid4().hex[:10]
        w = self.waiters[rid] = [threading.Event(), None]
        self._write({"type": "control_request", "request_id": rid, "request": req})
        if not w[0].wait(timeout):
            self.waiters.pop(rid, None)
            raise RuntimeError(f"claude {req.get('subtype')}: no answer")
        r = w[1] or {}
        if r.get("subtype") == "error":
            raise RuntimeError(r.get("error") or "failed")
        return r.get("response") or {}

    def btw_answer(self, q):
        args = ["-p", "--resume", self.native_id, "--fork-session", "--no-session-persistence", "--tools", "",
                "--output-format", "text", *(["--model", self.model] if self.model else []), BTW_PROMPT + q]
        r = subprocess.run(tool_cmd(self.target, "claude", self.cwd, args, self.acct), input="", capture_output=True, text=True,
                           errors="replace", timeout=300, env={**os.environ, "PATH": LOCAL_PATH, "TERM": "dumb"})
        if r.returncode:
            raise RuntimeError((r.stderr or r.stdout).strip()[-400:] or f"exit {r.returncode}")
        return "\n".join(l for l in r.stdout.splitlines() if not l.startswith('{"type":"spark_')).strip()  # 去掉启动器的 pid 行

    def control(self, body):
        a = body.get("action")
        if a in ("btw", "rename"):
            return self.btw(body.get("q") or "") if a == "btw" else self.rename(body.get("title"))
        if a == "permission":
            rid = body["request_id"]
            req = self.pending.pop(rid, None)
            if not req:
                raise ValueError("this request was already answered")
            r = req["request"]
            if r.get("subtype") == "elicitation":
                act = {"allow": "accept", "allow_session": "accept", "deny": "decline"}.get(body.get("decision"), "cancel")
                resp = {"action": act, **({"content": body.get("content") or {}} if act == "accept" else {})}
            elif body.get("decision") in ("allow", "allow_session"):
                resp = {"behavior": "allow", "updatedInput": body.get("input") or r.get("input") or {}}
                if body["decision"] == "allow_session" and r.get("permission_suggestions"):
                    resp["updatedPermissions"] = r["permission_suggestions"]
            else:
                resp = {"behavior": "deny", "message": body.get("message") or "The user declined this action."}
            self._write({"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": resp}})
            self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": body.get("decision")})
            self.set_status("waiting" if self.pending else "running")
        elif a == "context":  # 上下文用了多少、各部分占多少（和 /context 一样）
            return self.request({"subtype": "get_context_usage"}, timeout=30)
        elif a == "rewind_files":  # 把文件恢复到某条用户消息之前（需要开着文件检查点的进程，见 agent-launch.sh）
            return self.rewind_files(body.get("at") or {}, bool(body.get("dry_run")))
        elif a == "fast":
            on = bool(body.get("on"))
            self._write({"type": "control_request", "request_id": "fast-" + uuid.uuid4().hex[:8],
                         "request": {"subtype": "apply_flag_settings", "settings": {"fastMode": on}}})
            self.fast = on
            self.emit({"type": "spark_fast", "on": on})
        elif a == "interrupt":
            for rid in list(self.pending):  # 中断时把待审批的都拒掉
                self.control({"action": "permission", "request_id": rid, "decision": "deny", "message": "Interrupted"})
            self._write({"type": "control_request", "request_id": "int-" + uuid.uuid4().hex[:8], "request": {"subtype": "interrupt"}})
            # 正在跑的工具可能要过一会才停；若 CLI 没有回 result，20 秒后不再显示"运行中"
            threading.Timer(20, lambda: self.status == "running" and self.set_status("idle")).start()
        elif a == "mode":
            if body.get("mode") not in CLAUDE_MODES:
                raise ValueError("bad mode")
            self.mode = body["mode"]
            self._write({"type": "control_request", "request_id": "mode-" + uuid.uuid4().hex[:8],
                         "request": {"subtype": "set_permission_mode", "mode": self.mode}})
            self.emit({"type": "spark_mode", "mode": self.mode})
        elif a == "model":
            self.model = body.get("model") or None
            self._write({"type": "control_request", "request_id": "model-" + uuid.uuid4().hex[:8],
                         "request": {"subtype": "set_model", "model": self.model or "default"}})
            self.emit({"type": "spark_model", "model": self.model})
        elif a == "effort":  # 和官方插件一样经 apply_flag_settings 改本会话的推理强度
            e = body.get("effort") or None
            if e and not effort_ok(e):
                raise ValueError("bad effort")
            self.effort = e
            self._write({"type": "control_request", "request_id": "effort-" + uuid.uuid4().hex[:8],
                         "request": {"subtype": "apply_flag_settings", "settings": {"effortLevel": e}}})
            self.emit({"type": "spark_effort", "effort": e})
        else:
            raise ValueError("unknown action")

    def rewind_files(self, at, dry_run=False):
        if not self.native_id:
            raise ValueError("the conversation has not started yet")
        pt = hist_json(self.target, "forkpoint", self.native_id, str(int(at.get("index") or 0)), input=at.get("text") or "", acct=self.acct)
        r = self.request({"subtype": "rewind_files", "user_message_id": pt["uuid"], **({"dry_run": True} if dry_run else {})}, timeout=120)
        if not r.get("canRewind", True) and not dry_run:
            raise ValueError(r.get("error") or "Claude has no file checkpoints for this message")
        return r

    closed = False
    fast = False

    def close(self):
        self.closed = True
        try:
            os.killpg(self.proc.pid, 15)
        except (OSError, AttributeError):
            pass


class _BtwSink:
    """/btw 临时 fork 的通知接收者（挂在 CodexServer.threads 上）。"""
    closed = False

    def __init__(self):
        self.text, self.final, self.error, self.done, self.pending = "", None, None, threading.Event(), {}

    def on_message(self, m):
        meth, p = m.get("method"), m.get("params") or {}
        if meth == "item/agentMessage/delta":
            self.text += p.get("delta") or ""
        elif meth == "item/completed" and (p.get("item") or {}).get("type") == "agentMessage":
            self.final = (p["item"].get("text") or "")
        elif meth == "error":
            self.error = ((p.get("error") or {}).get("message")) or json.dumps(p)[:300]
        elif meth == "turn/completed":
            err = (p.get("turn") or {}).get("error")
            if err and not self.error:
                self.error = err.get("message") if isinstance(err, dict) else str(err)
            self.done.set()

    def set_status(self, status, error=None):
        self.error = self.error or error
        self.done.set()

    def emit(self, ev):  # 限速通知会广播给所有线程，这里不需要
        pass


class CodexServer:
    """每台机器一个 codex app-server（JSON-RPC over stdio），所有 Codex 对话复用。"""
    servers = {}
    lock = threading.Lock()
    target_locks = {}

    @classmethod
    def get(cls, target, acct=""):
        key = (target, acct)  # 每个账户（CODEX_HOME）一个 app-server
        with cls.lock:  # 每台机器单独加锁：一台连不上（初始化最长 90 秒）不影响其他机器
            tl = cls.target_locks.setdefault(key, threading.Lock())
        with tl:
            s = cls.servers.get(key)
            if not s or s.proc.poll() is not None or s.dead:
                s = CodexServer(target, acct)
                with cls.lock:
                    cls.servers[key] = s
            return s

    def __init__(self, target, acct=""):
        self.target, self.acct, self.next_id, self.waiters, self.threads = target, acct, 0, {}, {}  # threadId -> CodexSession
        self.account, self.rate_limits, self.models = None, None, None
        self.pid = None  # app-server 在目标机器上的进程号（启动器 exec 前上报）
        self.dead = False
        self.wlock = threading.Lock()
        self.proc = popen(tool_cmd(target, "codex", "~", ["app-server"], acct))
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=lambda: [None for _ in self.proc.stderr], daemon=True).start()
        self.request("initialize", {"clientInfo": {"name": "spark_agents", "title": "Spark Agents", "version": "1.0"},
                                    "capabilities": None}, timeout=90)
        self.notify("initialized")

    def _send(self, msg):
        with self.wlock:
            try:
                self.proc.stdin.write(json.dumps(msg) + "\n")
                self.proc.stdin.flush()
            except (BrokenPipeError, ValueError, OSError):
                self.dead = True
                raise RuntimeError("connection to codex was lost")

    def notify(self, method, params=None):
        self._send({"method": method, "params": params or {}})

    def request(self, method, params, timeout=120):
        with self.wlock:
            self.next_id += 1
            rid = self.next_id
        ev = threading.Event()
        self.waiters[rid] = [ev, None]
        if self.dead:  # 读线程已经发现进程退出（可能在登记之前就唤醒过一轮）：不再死等
            self.waiters.pop(rid, None)
            raise RuntimeError(f"codex {method}: codex app-server exited")
        self._send({"id": rid, "method": method, "params": params})
        if not ev.wait(timeout):
            self.waiters.pop(rid, None)
            raise RuntimeError(f"codex {method}: timed out")
        msg = self.waiters.pop(rid)[1]
        if "error" in msg:
            raise RuntimeError(f"codex {method}: {msg['error'].get('message', msg['error'])}")
        return msg.get("result") or {}

    def respond(self, rid, result):
        self._send({"id": rid, "result": result})

    def shutdown(self):
        with CodexServer.lock:
            if CodexServer.servers.get((self.target, self.acct)) is self:
                CodexServer.servers.pop((self.target, self.acct))
        try:
            os.killpg(self.proc.pid, 15)
        except OSError:
            pass

    def release_if_idle(self):
        """app-server 不会因 unsubscribe 放开会话锁；没有对话在用时整个关掉，让 VS Code / 终端里的 Codex 能打开这些会话。"""
        if not self.threads:
            self.shutdown()

    def _read(self):
        for line in self.proc.stdout:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if m.get("type") == "spark_pid":
                self.pid = m.get("pid")
                continue
            if m.get("type") == "spark_error":
                for w in list(self.waiters.values()):
                    w[1] = {"error": {"message": m.get("message")}}
                    w[0].set()
                continue
            if "id" in m and "method" not in m:  # 回应
                w = self.waiters.get(m["id"])
                if w:
                    w[1] = m
                    w[0].set()
                continue
            p = m.get("params") or {}
            if m.get("method") == "account/updated":
                self.account = p
            elif m.get("method") == "account/rateLimits/updated":
                self.rate_limits = p.get("rateLimits")
            sess = self.threads.get(p.get("threadId") or (p.get("thread") or {}).get("id"))
            if sess:
                sess.on_message(m)
            elif m.get("method") == "account/rateLimits/updated":
                for s in list(self.threads.values()):
                    s.emit(m)
        # stdout 关闭 = app-server 退出：先唤醒所有等回包的请求（不然它们要白等 60-120 秒），再收尸
        self.dead = True
        self._fail_waiters()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        for s in list(self.threads.values()):
            if not s.closed:
                s.pending.clear()
                s.old_pid = self.pid  # 远程的旧 app-server 可能还在占着会话锁：重连时自动结束它
                s.set_status("disconnected", "connection to codex was lost")
        self.threads.clear()
        self._fail_waiters()

    def _fail_waiters(self):
        for w in list(self.waiters.values()):
            if not w[0].is_set():
                w[1] = {"error": {"message": "codex app-server exited"}}
                w[0].set()


class CodexSession(Session):
    closed = False
    old_pid = None
    turn_id = None
    fast = False
    REQ_APPROVAL = ("item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval",
                    "applyPatchApproval", "item/permissions/requestApproval")

    def start(self, resume=None, force=False):
        if self.home is None:
            self.home = remote_home(self.target)
        if resume and force:
            codex_takeover(self.target, resume, self.acct)
        self.srv = CodexServer.get(self.target, self.acct)
        approval, sandbox = CODEX_MODES.get(self.mode, CODEX_MODES["auto"])
        params = {"cwd": self.abs_cwd(), "approvalPolicy": approval, "sandbox": sandbox,
                  "approvalsReviewer": CODEX_REVIEWER.get(self.mode, "user")}
        if self.model:
            params["model"] = self.model
        if self.effort:
            params["config"] = {"model_reasoning_effort": self.effort}
        if not resume and self.fork and self.fork.get("from"):  # 分叉：整段，或到某一轮为止（point 里的 lastTurnId）
            pt = self.fork.get("point") or {}
            if not self.fork.get("at") or pt.get("lastTurnId"):
                r = self.srv.request("thread/fork", {"threadId": self.fork["from"], **params,
                                                     **({"lastTurnId": pt["lastTurnId"]} if pt.get("lastTurnId") else {})})
            else:
                r = self.srv.request("thread/start", params)
        elif resume:
            try:
                r = self.srv.request("thread/resume", {"threadId": resume, **params})
            except RuntimeError as e:
                hs = codex_lock_holders(self.target, resume, self.acct) if "active writer" in str(e) else []
                # 只被自己断线前的旧 app-server 占着：自动结束它再试
                if hs and self.old_pid and all(h["pid"] == self.old_pid for h in hs):
                    run_launcher(self.target, "codex-lock", resume, "kill", "0", acct=self.acct)
                    r = self.srv.request("thread/resume", {"threadId": resume, **params})
                else:
                    raise
        else:
            r = self.srv.request("thread/start", params)
        th = r.get("thread") or {}
        self.native_id = th.get("id")
        self.srv.threads[self.native_id] = self
        self.model = r.get("model") or self.model
        self.title = self.title or th.get("preview") or ""
        for turn in th.get("turns") or []:  # 恢复时把历史条目放进事件流
            for it in turn.get("items") or []:
                self.emit({"method": "item/completed", "params": {"item": it, "turnId": turn.get("id")}, "spark_history": True})
        if self.srv.rate_limits:
            self.emit({"method": "account/rateLimits/updated", "params": {"rateLimits": self.srv.rate_limits}})
        self.emit({"type": "spark_codex_thread", "thread": {k: th.get(k) for k in ("id", "preview", "cwd")},
                   "model": self.model, "reasoningEffort": r.get("reasoningEffort")})
        self.turn_id = None
        self.set_status("idle")

    def abs_cwd(self):
        c = self.cwd or "~"
        if c.startswith("~"):  # app-server 需要绝对路径：远程家目录由启动器展开，这里用状态里记下的 home
            c = (self.home or HOME) + c[1:]
        return c

    home = None

    def on_message(self, m):
        method, p = m.get("method"), m.get("params") or {}
        if "id" in m and method:  # 服务器发来的请求
            if method in self.REQ_APPROVAL or method in ("item/tool/requestUserInput", "mcpServer/elicitation/request"):
                self.pending[m["id"]] = m
                self.emit({"type": "spark_codex_request", "id": m["id"], "method": method, "params": p})
                self.set_status("waiting")
            else:  # MCP 交互、动态工具、认证刷新等界面不支持：立即回复错误，免得 Codex 一直等
                try:
                    self.srv._send({"id": m["id"], "error": {"code": -32601, "message": f"{method} is not supported by Spark Agents"}})
                except RuntimeError:
                    pass
            return
        if method == "turn/started":
            self.turn_id = (p.get("turn") or {}).get("id")
            self.set_status("running")
        self.emit(m)
        if method == "turn/completed":
            self.turn_id = None
            self.set_status("waiting" if self.pending else "idle")

    def send(self, text, images=None):
        if not self.title:
            self.title = " ".join(text.split())[:120]
        if self.srv.dead:
            self.set_status("disconnected", "connection to codex was lost")
            raise ValueError("disconnected — reconnecting")
        inp = [{"type": "text", "text": text, "text_elements": []}] + \
            [{"type": "localImage", "path": p} for p in images or [] if os.path.splitext(p)[1].lower() in (".png", ".jpg", ".jpeg", ".gif", ".webp")]
        if self.turn_id and self.status in ("running", "waiting"):  # 这一轮还在跑：插话（下次调用模型前送到）
            tid = self.turn_id

            def steer():
                try:
                    self.srv.request("turn/steer", {"threadId": self.native_id, "expectedTurnId": tid, "input": inp}, timeout=60)
                except Exception as e:
                    if self.turn_id is None and self.status == "idle":  # 刚好结束了：作为新的一轮发出
                        return self.send(text, images)
                    self.emit({"type": "spark_error", "message": f"could not add the message to the running turn: {e}"})
            threading.Thread(target=steer, daemon=True).start()
            return
        approval, sandbox = CODEX_MODES.get(self.mode, CODEX_MODES["auto"])
        pol = {"read-only": {"type": "readOnly", "networkAccess": False},
               "workspace-write": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False,
                                   "excludeTmpdirEnvVar": False, "excludeSlashTmp": False},
               "danger-full-access": {"type": "dangerFullAccess"}}[sandbox]
        params = {"threadId": self.native_id, "input": inp, "approvalPolicy": approval, "sandboxPolicy": pol,
                  "approvalsReviewer": CODEX_REVIEWER.get(self.mode, "user")}
        if self.model:
            params["model"] = self.model
        if self.effort:
            params["effort"] = self.effort
        if self.fast:
            params["serviceTier"] = "fast"
        self.set_status("running")
        threading.Thread(target=self._turn, args=(params,), daemon=True).start()

    def _turn(self, params):
        try:
            self.srv.request("turn/start", params)
        except Exception as e:
            self.emit({"type": "spark_error", "message": str(e)})
            self.set_status("idle", str(e))

    def btw_answer(self, q):
        srv = self.srv
        if srv.dead:
            raise ValueError("disconnected — reconnect first")
        fork = srv.request("thread/fork", {"threadId": self.native_id, "ephemeral": True, "excludeTurns": True, "sandbox": "read-only",
                                           "approvalPolicy": "never", **({"model": self.model} if self.model else {})}, timeout=60)
        fid = (fork.get("thread") or {}).get("id")
        if not fid:
            raise RuntimeError("codex could not fork the conversation")
        sink = _BtwSink()
        srv.threads[fid] = sink
        try:
            srv.request("turn/start", {"threadId": fid, "input": [{"type": "text", "text": BTW_PROMPT + q, "text_elements": []}],
                                       "approvalPolicy": "never", "sandboxPolicy": {"type": "readOnly", "networkAccess": False},
                                       **({"effort": self.effort} if self.effort else {})}, timeout=60)
            if not sink.done.wait(300):
                raise RuntimeError("no answer within 5 minutes")
        finally:
            srv.threads.pop(fid, None)
            try:
                srv.request("thread/unsubscribe", {"threadId": fid}, timeout=10)
            except Exception:
                pass
        if sink.error and not (sink.final or sink.text):
            raise RuntimeError(sink.error)
        return (sink.final or sink.text).strip()

    def control(self, body):
        a = body.get("action")
        if a in ("btw", "rename"):
            return self.btw(body.get("q") or "") if a == "btw" else self.rename(body.get("title"))
        if a in ("compact", "review"):
            if self.srv.dead:
                raise ValueError("disconnected — reconnect first")
            if self.status in ("running", "waiting"):
                raise ValueError("wait for the current turn to finish (or stop it) first")
            if a == "compact":
                self.srv.request("thread/compact/start", {"threadId": self.native_id}, timeout=60)
            else:
                ins = (body.get("instructions") or "").strip()
                self.srv.request("review/start", {"threadId": self.native_id, "delivery": "inline",
                                                  "target": {"type": "custom", "instructions": ins} if ins else {"type": "uncommittedChanges"}}, timeout=60)
            self.set_status("running")
            return
        if a == "permission":
            rid = body["request_id"]
            req = self.pending.pop(rid, None) or self.pending.pop(str(rid), None)
            if not req:
                raise ValueError("this request was already answered")
            self.srv.respond(req["id"], codex_reply(req, body))
            self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": body.get("decision")})
            self.set_status("waiting" if self.pending else "running")
            if body.get("decision") == "deny" and (body.get("message") or "").strip():  # 拒绝时附的理由：作为插话发给它
                threading.Timer(0.5, lambda: self.send(body["message"].strip())).start()
        elif a == "interrupt":
            for rid in list(self.pending):
                self.control({"action": "permission", "request_id": rid, "decision": "cancel"})
            if self.turn_id:
                self.srv.request("turn/interrupt", {"threadId": self.native_id, "turnId": self.turn_id}, timeout=30)
        elif a == "mode":
            if body.get("mode") not in CODEX_MODES:
                raise ValueError("bad mode")
            self.mode = body["mode"]  # 下一轮 turn/start 生效
            self.emit({"type": "spark_mode", "mode": self.mode})
        elif a == "model":
            self.model = body.get("model") or None
            self.emit({"type": "spark_model", "model": self.model})
        elif a == "fast":  # 下一轮 turn/start 生效（serviceTier）
            self.fast = bool(body.get("on"))
            self.emit({"type": "spark_fast", "on": self.fast})
        elif a == "goal":  # Codex 的持久目标：一直做到完成；objective 为空 = 清除
            obj = (body.get("objective") or "").strip()
            if obj:
                self.srv.request("thread/goal/set", {"threadId": self.native_id, "objective": obj[:4000]}, timeout=60)
            else:
                self.srv.request("thread/goal/clear", {"threadId": self.native_id}, timeout=60)
            self.emit({"type": "spark_goal", "objective": obj})
        elif a == "effort":  # 下一轮 turn/start 生效
            e = body.get("effort") or None
            if e and not effort_ok(e):
                raise ValueError("bad effort")
            self.effort = e
            self.emit({"type": "spark_effort", "effort": e})
        else:
            raise ValueError("unknown action")

    def close(self):
        self.closed = True
        srv = getattr(self, "srv", None)
        if not srv or srv.dead:
            return
        if srv.threads.get(self.native_id) is self:
            srv.threads.pop(self.native_id, None)
        if any(x is not self and x.engine == "codex" and x.native_id == self.native_id and x.target == self.target for x in live_sessions()):
            return  # 关闭期间又打开了同一个对话：不退订（会把新会话也退掉）
        try:
            srv.request("thread/unsubscribe", {"threadId": self.native_id}, timeout=10)
        except Exception:
            pass
        srv.release_if_idle()


def codex_reply(req, body):
    """按请求类型组装审批 / 提问的回复。"""
    method, p, d = req.get("method"), req.get("params") or {}, body.get("decision", "deny")
    if method == "mcpServer/elicitation/request":
        act = {"allow": "accept", "allow_session": "accept", "deny": "decline"}.get(d, "cancel")
        return {"action": act, "content": (body.get("content") or {}) if act == "accept" else None}
    if method == "item/tool/requestUserInput":
        ans = body.get("answers") or {}
        return {"answers": {k: {"answers": [str(x) for x in (v if isinstance(v, list) else [v])]} for k, v in ans.items()}}
    if method == "item/permissions/requestApproval":
        req_perm = p.get("permissions") or {}
        granted = {k: v for k, v in req_perm.items() if v} if d.startswith("allow") else {}
        return {"permissions": granted, "scope": "session" if d == "allow_session" else "turn"}
    if method in ("execCommandApproval", "applyPatchApproval"):  # 旧版协议
        return {"decision": {"allow": "approved", "allow_session": "approved_for_session", "cancel": "abort"}.get(
            d, {"denied": {"rejection": body.get("message") or "The user declined."}})}
    return {"decision": {"allow": "accept", "allow_session": "acceptForSession", "deny": "decline", "cancel": "cancel"}.get(d, "decline")}


# ---------------------------------------------------------------- opencode（第三个引擎）
# 复用面板的 spark-opencode 服务（opencode serve，127.0.0.1:4096，密码在 ~/.config/spark/opencode_token），
# 走它的 HTTP API：建会话 / 发消息 / 审批；一条 /api/event SSE 连接按 sessionID 分发给各个会话。
# 事件原样（只去掉无用字段）转发给页面，页面按 opencode 的事件类型渲染。目前只支持本机。
OC_URL = os.environ.get("SPARK_OPENCODE_URL") or "http://127.0.0.1:4096"
OC_MODES = {  # 权限规则叠加在 build agent 之上；plan 模式换成只读的 plan agent
    "default": [{"action": "edit", "resource": "*", "effect": "ask"}, {"action": "shell", "resource": "*", "effect": "ask"}],
    "auto": [],
    "plan": [],
    "full-access": [{"action": "*", "resource": "*", "effect": "allow"}],
}


def oc_req(method, path, body=None, timeout=30):
    try:
        with open(os.path.join(CONF, "opencode_token")) as f:
            pw = f.read().strip()
    except OSError:
        pw = ""
    req = urllib.request.Request(OC_URL + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json",
                                          "Authorization": "Basic " + base64.b64encode(f"opencode:{pw}".encode()).decode()})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            data = r.read()
    except urllib.error.HTTPError as e:
        msg = e.read().decode(errors="replace")
        try:
            j = json.loads(msg)
            msg = j.get("message") or (j.get("error") or {}).get("message") or (j.get("data") or {}).get("message") or msg
        except ValueError:
            pass
        raise ValueError(f"opencode: {str(msg)[:300]}")
    except (urllib.error.URLError, OSError) as e:
        raise ValueError(f"opencode is not reachable ({e}) — is the spark-opencode service running?")
    return json.loads(data) if data.strip() else {}


def oc_model_ref(model):
    if not model or "/" not in model:
        return None
    prov, mid = model.split("/", 1)
    return {"providerID": prov, "id": mid}


class OpencodeHub:
    """一条 SSE 连接（断了自动重连），按 sessionID 把事件交给对应的 OpencodeSession。"""
    sessions = {}  # opencode 会话 id -> OpencodeSession
    started = False
    lock = threading.Lock()

    @classmethod
    def register(cls, s):
        cls.sessions[s.native_id] = s
        with cls.lock:
            if not cls.started:
                cls.started = True
                threading.Thread(target=cls._loop, daemon=True).start()

    @classmethod
    def _loop(cls):
        while True:
            try:
                with open(os.path.join(CONF, "opencode_token")) as f:
                    pw = f.read().strip()
                req = urllib.request.Request(OC_URL + "/api/event", headers={
                    "Accept": "text/event-stream", "Authorization": "Basic " + base64.b64encode(f"opencode:{pw}".encode()).decode()})
                with urllib.request.urlopen(req, timeout=60) as r:
                    for raw in r:
                        line = raw.decode(errors="replace").strip()
                        if not line.startswith("data:"):
                            continue
                        try:
                            e = json.loads(line[5:])
                        except ValueError:
                            continue
                        d = e.get("data") or {}
                        sid = d.get("sessionID") or ((d.get("info") or {}).get("metadata") or {}).get("sessionID")
                        s = cls.sessions.get(sid)
                        if s:
                            try:
                                s.on_event(e)
                            except Exception:
                                pass
            except Exception:
                pass
            time.sleep(2)


class OpencodeSession(Session):
    closed = False

    def abs_cwd(self):
        c = self.cwd or "~"
        return HOME + c[1:] if c.startswith("~") else c

    def start(self, resume=None, force=False):
        if self.target != "local":
            raise ValueError("opencode runs on this Spark only")
        if not resume and self.fork and self.fork.get("from"):  # 分叉：opencode 自己复制（到某条消息之前）
            pt = self.fork.get("point") or {}
            r = oc_req("POST", f"/api/session/{self.fork['from']}/fork", {"before": pt["before"]} if pt.get("before") else {})
            resume = (r.get("data") or r).get("id")
            if not resume:
                raise ValueError("opencode could not fork the conversation")
        if resume:
            self.native_id = resume
            info = (oc_req("GET", f"/api/session/{resume}").get("data") or {})
            m = info.get("model") or {}
            if m.get("providerID"):
                self.model = f"{m['providerID']}/{m['id']}"
            self.title = self.title or info.get("title") or ""
            cursor, n = None, 0
            while n < 40:  # 历史消息（按时间正序分页）
                q = f"?cursor={urllib.parse.quote(cursor)}" if cursor else "?order=asc&limit=200"
                r = oc_req("GET", f"/api/session/{resume}/message{q}", timeout=60)
                for msg in r.get("data") or []:
                    self.emit({"type": "spark_oc_msg", "msg": msg, "spark_history": True})
                cursor = (r.get("cursor") or {}).get("next")
                n += 1
                if not cursor or not r.get("data"):
                    break
        else:
            body = {"title": self.title or None, "location": {"directory": self.abs_cwd()},
                    "permissions": OC_MODES.get(self.mode, [])}
            ref = oc_model_ref(self.model)
            if ref:
                if self.effort:
                    ref["variant"] = self.effort
                body["model"] = ref
            if self.mode == "plan":
                body["agent"] = "plan"
            info = oc_req("POST", "/api/session", body).get("data") or {}
            self.native_id = info.get("id")
            m = info.get("model") or {}
            if m.get("providerID"):
                self.model = f"{m['providerID']}/{m['id']}"
        OpencodeHub.register(self)
        self.emit({"type": "spark_oc_session", "id": self.native_id, "model": self.model, "cwd": self.abs_cwd()})
        self.set_status("idle")

    def on_event(self, e):
        t, d = e.get("type") or "", dict(e.get("data") or {})
        d.pop("sessionID", None)
        if t in ("session.text.delta", "session.reasoning.delta", "session.tool.input.delta", "session.text.started",
                 "session.reasoning.started", "session.tool.input.started", "session.tool.input.ended", "session.tool.called",
                 "session.tool.progress", "session.tool.success", "session.tool.failed", "session.text.ended",
                 "session.reasoning.ended", "session.step.started", "session.step.ended", "session.step.failed",
                 "session.usage.updated", "session.retry.scheduled", "session.compaction.started", "session.compaction.ended",
                 "session.compaction.failed", "session.execution.started", "session.execution.succeeded",
                 "session.execution.failed", "session.execution.interrupted", "session.model.selected",
                 "session.agent.selected", "session.inbox.delivered", "session.synthetic", "session.shell.started",
                 "session.shell.ended"):
            self.emit({"type": t, "data": d, "t": e.get("created")})
        if t == "session.execution.started":
            self.set_status("waiting" if self.pending else "running")
        elif t in ("session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"):
            for rid in list(self.pending):
                self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": "cancel"})
            self.pending.clear()
            self.set_status("idle")
        elif t == "session.model.selected":
            m = d.get("model") or {}
            if m.get("providerID"):
                self.model = f"{m['providerID']}/{m['id']}"
        elif t == "session.renamed" and d.get("title"):
            self.title = d["title"]
            self.emit({"type": "spark_title", "title": self.title})
        elif t == "permission.asked":
            self.pending[d["id"]] = d
            self.emit({"type": "spark_oc_permission", **d})
            self.set_status("waiting")
        elif t == "permission.replied":
            rid = d.get("id") or d.get("requestID")
            if rid in self.pending:
                self.pending.pop(rid, None)
                self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": d.get("decision") or d.get("reply")})
                self.set_status("waiting" if self.pending else "running")

    def send(self, text, images=None):
        if not self.title:
            self.title = " ".join(text.split())[:120]
        files = [{"uri": "file://" + urllib.parse.quote(p), "name": os.path.basename(p)} for p in images or []]
        self.emit({"type": "spark_user", "text": text, "time": time.time(), **({"images": list(images)} if images else {})})
        oc_req("POST", f"/api/session/{self.native_id}/prompt", {"text": text, **({"files": files} if files else {}),
                                                                  "delivery": "steer"}, timeout=60)
        self.set_status("waiting" if self.pending else "running")

    def btw_answer(self, q):
        r = oc_req("POST", f"/api/session/{self.native_id}/generate", {"prompt": BTW_PROMPT + q}, timeout=300)
        d = r.get("data", r)
        if isinstance(d, dict):
            return d.get("text") or d.get("content") or json.dumps(d)[:2000]
        return str(d)

    def control(self, body):
        a, sid = body.get("action"), self.native_id
        if a in ("btw", "rename"):
            if a == "rename":
                oc_req("PATCH", f"/api/session/{sid}", {"title": " ".join((body.get("title") or "").split())[:120]})
                return self.rename(body.get("title"))
            return self.btw(body.get("q") or "")
        if a == "permission":
            rid = body["request_id"]
            if rid not in self.pending:
                raise ValueError("this request was already answered")
            dec = {"allow": "once", "allow_session": "always"}.get(body.get("decision"), "reject")
            oc_req("POST", f"/api/session/{sid}/permission/{rid}/reply",
                   {"decision": dec, **({"message": body["message"]} if body.get("message") else {})})
            self.pending.pop(rid, None)
            self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": body.get("decision")})
            self.set_status("waiting" if self.pending else "running")
        elif a == "interrupt":
            oc_req("POST", f"/api/session/{sid}/interrupt", {})
        elif a == "compact":
            if self.status in ("running", "waiting"):
                raise ValueError("wait for the current turn to finish (or stop it) first")
            oc_req("POST", f"/api/session/{sid}/compact", {})
            self.set_status("running")
        elif a == "mode":
            mode = body.get("mode")
            if mode not in OC_MODES:
                raise ValueError("bad mode")
            oc_req("PATCH", f"/api/session/{sid}", {"permissions": OC_MODES[mode]})
            if (mode == "plan") != (self.mode == "plan"):
                oc_req("POST", f"/api/session/{sid}/agent", {"agent": "plan" if mode == "plan" else "build"})
            self.mode = mode
            self.emit({"type": "spark_mode", "mode": mode})
        elif a in ("model", "effort"):
            model = (body.get("model") or None) if a == "model" else self.model
            effort = (body.get("effort") or None) if a == "effort" else self.effort
            ref = oc_model_ref(model)
            if ref:
                if effort:
                    ref["variant"] = effort
                oc_req("POST", f"/api/session/{sid}/model", {"model": ref})
            self.model, self.effort = model, effort
            self.emit({"type": "spark_model", "model": model})
            self.emit({"type": "spark_effort", "effort": effort})
        else:
            raise ValueError("unknown action")

    def close(self):
        self.closed = True
        OpencodeHub.sessions.pop(self.native_id, None)


def oc_models():
    r = oc_req("GET", "/api/model", timeout=30)
    try:
        dm = oc_req("GET", "/api/model/default").get("data") or {}
        default = f"{dm.get('providerID')}/{dm.get('id')}"
    except ValueError:
        default = None
    out = []
    for m in r.get("data") or []:
        if m.get("enabled") is False or m.get("status") not in (None, "active"):
            continue
        mid = f"{m.get('providerID')}/{m.get('id')}"
        local = str(m.get("providerID", "")).startswith("spark-")
        out.append({"id": mid, "name": m.get("name") or mid, "default": mid == default,
                    "description": ("On this Spark" if local else m.get("providerID")) +
                                   ("" if (m.get("capabilities") or {}).get("tools", True) else " · no tool calling"),
                    "efforts": [v.get("id") for v in m.get("variants") or [] if v.get("id")]})
    out.sort(key=lambda x: (not x["default"], not x["id"].startswith("spark-"), x["name"].lower()))
    return out


def oc_history():
    r = oc_req("GET", f"/api/session?limit={HIST_LIMIT}&order=desc&parentID=null", timeout=30)
    return [{"id": s["id"], "cwd": (s.get("location") or {}).get("directory"), "title": " ".join((s.get("title") or "").split())[:160],
             "mtime": ((s.get("time") or {}).get("updated") or 0) / 1000} for s in r.get("data") or [] if s.get("title")]


# ---------------------------------------------------------------- 账户（多账户、自动发现、用量、登录 / 登出）
#
# 一个账户 = (engine, 机器, 配置目录)。目录 "" 表示默认账户（不覆盖 ~/.bashrc 里的设置）。
#   Claude Code：CLAUDE_CONFIG_DIR     Codex：CODEX_HOME     Antigravity：agy --gemini_dir
# 自动发现：默认目录、~/.claude-* / ~/.codex-* / ~/.gemini-*、Spark 新建的 ~/.local/share/spark/accounts/<engine>/<名字>，
# 以及手动添加的路径。凭据只在目标机器上读取（用量也在那台机器上查），不经过 Spark。

ACCT_ENGINES = ("claude", "codex", "antigravity")
ACCT_FILE = os.path.join(STATE, "accounts.json")
ACCT_ROOT = ".local/share/spark/accounts"  # 相对目标机器的家目录
acct_lock = threading.Lock()


def acct_id(engine, target, d):
    import hashlib
    return hashlib.sha1(f"{engine}|{target}|{d or ''}".encode()).hexdigest()[:10]


def acct_reg():
    r = read_json(ACCT_FILE, {})
    for k, v in (("extra", []), ("labels", {}), ("hidden", []), ("active", {}), ("known", [])):
        r.setdefault(k, v)
    return r


def acct_save(r):
    os.makedirs(STATE, exist_ok=True)
    tmp = ACCT_FILE + f".{threading.get_ident()}.tmp"
    with open(tmp, "w") as f:
        json.dump(r, f, indent=1)
    os.replace(tmp, ACCT_FILE)


ACCT_PROBE = r'''
import base64, glob, json, os, re, shutil, subprocess, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
H = os.path.expanduser("~")
A = json.loads(sys.argv[1])
ex = os.path.expanduser
def rj(p):
    try:
        with open(p) as f: return json.load(f)
    except Exception: return None
def ts(s):
    try: return datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except Exception: return None
def get(url, hdr):
    r = urllib.request.Request(url, headers={"User-Agent": "spark-agents/1.0", "Accept": "application/json", **hdr})
    with urllib.request.urlopen(r, timeout=15) as f: return json.load(f)
def jwt(t):
    try:
        p = t.split(".")[1]; p += "=" * (-len(p) % 4)
        return json.loads(base64.urlsafe_b64decode(p))
    except Exception: return {}
def short(p): return "~" + p[len(H):] if p == H or p.startswith(H + "/") else p
def find(tool):
    p = shutil.which(tool)
    if p or tool == "agy": return p
    pat = ("extensions/anthropic.claude-code-*/resources/native-binary/claude" if tool == "claude"
           else "extensions/openai.chatgpt-*/bin/linux-*/codex")
    for r in (H + "/.vscode-server", "/scratch/%s/.vscode-server" % os.environ.get("USER", "")):
        m = sorted(glob.glob(r + "/" + pat))
        if m: return m[-1]
    return None
bins = {e: find(t) for e, t in (("claude", "claude"), ("codex", "codex"), ("antigravity", "agy"))}
envdef = {"claude": os.environ.get("CLAUDE_CONFIG_DIR"), "codex": os.environ.get("CODEX_HOME")}
cands = []
def add(e, d, default=False):
    if A.get("only") and [e, d if default else os.path.abspath(ex(d))] != A["only"] and not (default and A["only"] == [e, ""]): return
    p = os.path.abspath(ex(d))
    for c in cands:
        if c["engine"] == e and c["path"] == p: return
    if not default and not os.path.isdir(p): return
    cands.append({"engine": e, "dir": "" if default else p, "path": p, "default": default})
add("claude", envdef["claude"] or "~/.claude", True)
add("codex", envdef["codex"] or "~/.codex", True)
add("antigravity", "~/.gemini", True)
for e, pats in (("claude", ("~/.claude-*", "~/.claude_*")), ("codex", ("~/.codex-*", "~/.codex_*")), ("antigravity", ("~/.gemini-*",))):
    for pat in pats + ("~/%s/%s/*" % ("''' + ACCT_ROOT + r'''", e),):
        for d in sorted(glob.glob(ex(pat))):
            if os.path.isdir(d) and not d.endswith((".json", ".bak", ".tmp")): add(e, d)
for e, ds in (A.get("extra") or {}).items():
    for d in ds:
        if e in bins: add(e, d)

def claude(c):
    d = c["path"]
    o = (rj(os.path.join(d, ".credentials.json")) or {}).get("claudeAiOauth") or {}
    cfg = rj(ex("~/.claude.json") if c["default"] and not envdef["claude"] else os.path.join(d, ".claude.json")) or {}
    oa = cfg.get("oauthAccount") or {}
    key = c["default"] and os.environ.get("ANTHROPIC_API_KEY")
    c.update(loggedIn=bool(o.get("accessToken") or key), email=oa.get("emailAddress"), name=oa.get("displayName") or oa.get("fullName"),
             org=oa.get("organizationName"), plan=o.get("subscriptionType"), tier=o.get("rateLimitTier"),
             method="Claude account" if o.get("accessToken") else ("API key" if key else None))
    if not (A.get("usage") and o.get("accessToken")): return
    if (o.get("expiresAt") or 0) / 1000 < time.time():
        c["usage"] = {"error": "Sign-in token expired. Usage shows again after the next chat with this account.", "windows": []}; return
    u = get("https://api.anthropic.com/api/oauth/usage", {"Authorization": "Bearer " + o["accessToken"], "anthropic-beta": "oauth-2025-04-20"})
    w = []
    for l in u.get("limits") or []:
        sc = ((l.get("scope") or {}).get("model") or {}).get("display_name")
        t = {"session": "Current session", "weekly_all": "This week"}.get(l.get("kind")) or sc or str(l.get("kind", "")).replace("_", " ").capitalize()
        w.append({"title": t, "group": l.get("group"), "percent": l.get("percent_precise", l.get("percent")), "resetsAt": ts(l.get("resets_at")),
                  "severity": l.get("severity"), "detail": ("Model limit" if sc else None)})
    if not w:
        for k, t in (("five_hour", "Current session"), ("seven_day", "This week"), ("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")):
            v = u.get(k)
            if v: w.append({"title": t, "group": "session" if k == "five_hour" else "weekly", "percent": v.get("utilization"), "resetsAt": ts(v.get("resets_at"))})
    x = u.get("extra_usage") or {}
    cr = None
    if x:
        cr = {"enabled": bool(x.get("is_enabled")), "used": x.get("used_credits"), "limit": x.get("monthly_limit"), "currency": x.get("currency")}
    c["usage"] = {"windows": w, "credits": cr}

def codex(c):
    d = c["path"]
    au = rj(os.path.join(d, "auth.json")) or {}
    t = au.get("tokens") or {}
    cl = jwt(t.get("id_token") or "")
    pa = cl.get("https://api.openai.com/auth") or {}
    key = au.get("OPENAI_API_KEY") or (c["default"] and os.environ.get("OPENAI_API_KEY"))
    c.update(loggedIn=bool(t.get("access_token") or key), email=cl.get("email"), name=cl.get("name"), plan=pa.get("chatgpt_plan_type"),
             method="ChatGPT account" if t.get("access_token") else ("API key" if key else None))
    if not (A.get("usage") and t.get("access_token")): return
    if (jwt(t["access_token"]).get("exp") or 0) < time.time():
        c["usage"] = {"error": "Sign-in token expired. Usage shows again after the next chat with this account.", "windows": []}; return
    u = get("https://chatgpt.com/backend-api/wham/usage", {"Authorization": "Bearer " + t["access_token"], "ChatGPT-Account-Id": t.get("account_id") or ""})
    c["email"] = c["email"] or u.get("email"); c["plan"] = u.get("plan_type") or c["plan"]
    w = []
    def win(v, label=None):
        if not v: return
        s = v.get("limit_window_seconds") or 0
        t = label or ("Current session" if s and s <= 6 * 3600 else "This week" if 6 * 86400 <= s <= 8 * 86400 else ("%d-hour limit" % round(s / 3600) if s < 172800 else "%d-day limit" % round(s / 86400)))
        w.append({"title": t, "group": "session" if s and s <= 6 * 3600 else "weekly", "percent": v.get("used_percent"), "resetsAt": v.get("reset_at")})
    rl = u.get("rate_limit") or {}
    win(rl.get("primary_window")); win(rl.get("secondary_window"))
    for k, v in (u.get("additional_rate_limits") or {}).items() if isinstance(u.get("additional_rate_limits"), dict) else []:
        if isinstance(v, dict): win(v.get("primary_window"), k)
    cr = u.get("credits") or {}
    c["usage"] = {"windows": w, "limitReached": bool(rl.get("limit_reached")),
                  "credits": {"balance": cr.get("balance"), "unlimited": cr.get("unlimited"), "has": cr.get("has_credits")} if cr else None}

def agy(c):
    if not bins["antigravity"]:
        c.update(loggedIn=False); return
    args = [bins["antigravity"]] + ([] if c["default"] else ["--gemini_dir=" + c["path"]]) + ["usage"]
    iso = {} if c["default"] else {"XDG_CONFIG_HOME": os.path.join(c["path"], "xdg"), "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "true"}
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=40, stdin=subprocess.DEVNULL, errors="replace",
                           env={**os.environ, "TERM": "dumb", "NO_COLOR": "1", "BROWSER": "true", **iso})
        out = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", r.stdout + r.stderr)
    except Exception as e:
        c.update(loggedIn=None, usage={"error": str(e), "windows": []}); return
    if re.search(r"sign in|not signed|log ?in", out, re.I) and r.returncode:
        c.update(loggedIn=False); return
    c["loggedIn"] = r.returncode == 0
    lines = [l.rstrip() for l in out.splitlines() if l.strip()]
    m = re.search(r"[\w.+-]+@[\w-]+\.[\w.-]+", out)
    if m: c["email"] = m.group(0)
    m = re.search(r"(?im)^\s*(?:plan|tier|subscription)\s*[:：]\s*(.+)$", out)
    if m: c["plan"] = m.group(1).strip()
    c["method"] = "Google account"
    w = []
    for l in lines:  # agy usage：制表符分隔「模型组 / 限额 / 剩余百分比 / 重置时间」
        f = [x.strip() for x in l.split("\t")]
        if len(f) < 3: continue
        kind = re.sub(r"\s*remaining\s*", " ", f[1], flags=re.I).strip()
        pm = re.match(r"(\d+(?:\.\d+)?)\s*%", f[2])
        r_at = ts(f[3]) if len(f) > 3 else None
        w.append({"title": f[0], "detail": kind.capitalize(), "group": "session" if re.search(r"hour", kind, re.I) else "weekly",
                  "percent": (100 - float(pm.group(1))) if pm else None, "disabled": not pm,
                  "resetsAt": r_at if r_at and r_at > 1e9 else None})
    for i, l in enumerate(lines if not w else []):
        pm = re.search(r"(\d+(?:\.\d+)?)\s*%", l)
        if not pm: continue
        title = re.split(r"[:：|]|\s{2,}|\d", l.strip(" -•*"))[0].strip() or (lines[i - 1].strip(" -•*:") if i else "Quota")
        pct = float(pm.group(1))
        if re.search(r"remain|left|available", l, re.I): pct = 100 - pct
        rm = re.search(r"reset[s]?\s*(?:in|at|:)?\s*(.+)$", l, re.I) or (re.search(r"reset[s]?\s*(?:in|at|:)?\s*(.+)$", lines[i + 1], re.I) if i + 1 < len(lines) else None)
        w.append({"title": title[:60], "percent": pct, "resetsText": rm.group(1).strip()[:60] if rm else None})
    c["usage"] = {"windows": w, "text": lines[:40]}

def run(c):
    try:
        {"claude": claude, "codex": codex, "antigravity": agy}[c["engine"]](c)
    except Exception as e:
        c.setdefault("usage", {"windows": []})
        c["usage"]["error"] = (getattr(e, "reason", None) and str(e.reason)) or str(e)[:200]
    c["usage"] = c.get("usage") and {**c["usage"], "at": time.time()}
    return c
with ThreadPoolExecutor(8) as p:
    out = list(p.map(run, cands))
for c in out:
    c["path"] = short(c["path"])
    c["installed"] = bool(bins[c["engine"]])
print(json.dumps({"home": H, "installed": {k: bool(v) for k, v in bins.items()}, "accounts": out}))
'''

_acct_cache = {}   # 机器 -> (time, 结果)
_acct_dirs = {}    # 账户 id -> (engine, 机器, 目录)


def run_probe(target, arg, timeout=90):
    """在目标机器的登录环境（读 ~/.bashrc，拿到 CODEX_HOME 等设置和 PATH）里运行一段 Python。"""
    a = json.dumps(arg)
    if target == "local":
        cmd = ["bash", "-ic", "exec python3 - " + shlex.quote(a)]
    else:
        server(target)
        cmd = ssh_base(target) + ["bash -ic " + shlex.quote("exec python3 - " + shlex.quote(a))]
    r = subprocess.run(cmd, input=ACCT_PROBE, capture_output=True, text=True, timeout=timeout, errors="replace",
                       env={**os.environ, "PATH": LOCAL_PATH})
    line = next((x for x in reversed(r.stdout.splitlines()) if x.startswith("{")), None)
    if not line:
        raise RuntimeError((r.stderr.strip() or "cannot read accounts")[-300:])
    return json.loads(line)


def accounts(target, refresh=False, usage=True):
    hit = _acct_cache.get(target)
    if hit and not refresh and time.time() - hit[0] < 90:
        return hit[1]
    reg = acct_reg()
    extra = {e: [x["dir"] for x in reg["extra"] if x["target"] == target and x["engine"] == e] for e in ACCT_ENGINES}
    d = run_probe(target, {"extra": extra, "usage": usage})
    out = []
    for a in d["accounts"]:
        aid = acct_id(a["engine"], target, a["dir"])
        _acct_dirs[aid] = (a["engine"], target, a["dir"])
        if aid in reg["hidden"] and not a.get("loggedIn"):
            continue
        managed = f"/{ACCT_ROOT}/{a['engine']}/" in a["dir"]
        signing = any(j.target == target and j.engine == a["engine"] and j.dir == a["dir"] and j.state in ("starting", "waiting", "verifying")
                      for j in LoginJob.jobs.values())
        if managed and not a.get("loggedIn") and aid not in reg["known"] and not signing:
            continue  # Spark 新建、从没登录成功过的目录（登录被放弃）：不显示
        if not (a["default"] or a.get("loggedIn") or managed or any(x["dir"] == a["dir"] for x in reg["extra"])):
            continue  # 没登录的 ~/.claude-xxx 之类：多半不是账户目录
        a.update(id=aid, target=target, label=reg["labels"].get(aid), managed=managed, hidden=aid in reg["hidden"])
        if managed and a.get("loggedIn") and aid not in reg["known"]:
            with acct_lock:
                r2 = acct_reg(); r2["known"].append(aid); acct_save(r2)
                reg["known"] = r2["known"]
        out.append(a)
    for e in ACCT_ENGINES:  # 当前选用的账户：手动选的，否则第一个已登录的（默认目录优先）
        mine = [a for a in out if a["engine"] == e]
        act = reg["active"].get(f"{e}|{target}")
        if not any(a["id"] == act for a in mine):
            act = next((a["id"] for a in mine if a.get("loggedIn")), mine[0]["id"] if mine else None)
        for a in mine:
            a["active"] = a["id"] == act
    res = {"target": target, "home": d.get("home"), "installed": d.get("installed"), "accounts": out, "at": time.time()}
    _acct_cache[target] = (time.time(), res)
    return res


def acct_lookup(aid, engine=None, target=None):
    if not aid:
        return ""
    if aid not in _acct_dirs and target:
        try:
            accounts(target, usage=False, refresh=True)
        except Exception:
            pass
    hit = _acct_dirs.get(aid)
    if not hit or (engine and hit[0] != engine) or (target and hit[1] != target):
        raise ValueError("unknown account; refresh the account list")
    return hit[2]


def active_acct(engine, target):
    """没指定账户时用这台机器上这个引擎当前选用的账户。"""
    hit = _acct_cache.get(target)
    if hit:
        a = next((a for a in hit[1]["accounts"] if a["engine"] == engine and a.get("active")), None)
        return a["dir"] if a else ""
    act = acct_reg()["active"].get(f"{engine}|{target}")
    return _acct_dirs.get(act, (None, None, ""))[2] if act else ""


def acct_target_home(target):
    hit = _acct_cache.get(target)
    return (hit and hit[1].get("home")) or (HOME if target == "local" else remote_home(target))


def acct_mkdir(target, d):
    if target == "local":
        os.makedirs(d, mode=0o700, exist_ok=True)
    else:
        r = subprocess.run(ssh_base(target) + ["mkdir -p -m 700 " + shlex.quote(d)], capture_output=True, text=True, timeout=30)
        if r.returncode:
            raise RuntimeError(r.stderr.strip()[-200:] or "mkdir failed")


ANSI = re.compile(r"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][\w]|\x1b[=>78DEHM]|\r")


class LoginJob:
    """在伪终端里运行官方的登录命令，读出登录链接（和设备码），需要时把浏览器里得到的授权码写回去。
      Claude Code：claude auth login（链接 + 粘贴授权码）
      Codex：codex login --device-auth（链接 + 一次性设备码，不需要粘贴）
      Antigravity：agy（选择 Google 登录 -> 链接 + 粘贴授权码）"""
    jobs = {}

    def __init__(self, target, engine, d, label=None):
        import pty, fcntl, termios, struct
        self.id = uuid.uuid4().hex[:10]
        self.target, self.engine, self.dir, self.label = target, engine, d, label
        self.state, self.url, self.user_code, self.error, self.out = "starting", None, None, None, ""
        self.needs_code = engine in ("claude", "antigravity")
        self.created, self.code_sent, self.picked, self.fresh = time.time(), False, False, False
        tool, args = {"claude": ("claude", ["auth", "login", "--claudeai"]), "codex": ("codex", ["login", "--device-auth"]),
                      "antigravity": ("agy", [f"--gemini_dir={d}"] if d else [])}[engine]
        cmd = tool_cmd(target, tool, "~", args, d, tty=True)
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 60, 4000, 0, 0))  # 很宽：长链接不折行
        env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "WAYLAND_DISPLAY")}  # 不在 Spark 的桌面上打开浏览器
        env.update(PATH=LOCAL_PATH, TERM="xterm-256color", BROWSER="true", COLUMNS="4000")
        self.proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True, close_fds=True)
        os.close(slave)
        LoginJob.jobs[self.id] = self
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._watch, daemon=True).start()

    def write(self, s):
        try:
            os.write(self.master, s.encode())
        except OSError:
            pass

    def _read(self):
        while True:
            try:
                b = os.read(self.master, 65536)
            except OSError:
                break
            if not b:
                break
            self.out = (self.out + ANSI.sub("", b.decode(errors="replace")))[-200000:]
            self._parse()
        self.proc.wait()

    def _parse(self):
        o = self.out
        if self.engine == "antigravity" and not self.picked and "login method" in o:
            self.picked = True  # 第一项就是 Google OAuth
            threading.Timer(0.6, lambda: self.write("\r")).start()
        if not self.url:
            pat = {"claude": r"https://(?:claude\.ai|claude\.com|console\.anthropic\.com|platform\.claude\.com)/\S*oauth\S*",
                   "codex": r"https://auth\.openai\.com/\S+",
                   "antigravity": r"https://accounts\.google\.com/\S+"}[self.engine]
            m = re.search(pat, o)
            if m:
                self.url = m.group(0).rstrip(".,)")
        if self.engine == "codex" and not self.user_code:
            m = re.search(r"\b([A-Z0-9]{4}-[A-Z0-9]{4,6})\b", o)
            if m:
                self.user_code = m.group(1)
        if self.state == "starting" and self.url and (self.user_code or self.needs_code):
            self.state = "waiting"

    def _done(self, ok, err=None):
        if self.state in ("done", "error", "cancelled"):
            return
        self.state, self.error = ("done", None) if ok else ("error", err)
        if not ok:
            threading.Thread(target=self.cleanup, daemon=True).start()
        if ok:
            _acct_cache.pop(self.target, None)
            with acct_lock:
                reg = acct_reg()
                aid = acct_id(self.engine, self.target, self.dir)
                if aid in reg["hidden"]:
                    reg["hidden"].remove(aid)
                if aid not in reg["known"]:
                    reg["known"].append(aid)
                if self.label:
                    reg["labels"][aid] = self.label
                if self.dir and f"/{ACCT_ROOT}/" not in self.dir and not any(
                        x["dir"] == self.dir and x["target"] == self.target and x["engine"] == self.engine for x in reg["extra"]):
                    reg["extra"].append({"engine": self.engine, "target": self.target, "dir": self.dir})
                reg["active"][f"{self.engine}|{self.target}"] = aid  # 刚登录的账户设为当前账户
                acct_save(reg)
            claude_models.pop((self.target, self.dir), None)
        self.kill()

    def tail(self):
        lines = [l for l in self.out.splitlines() if l.strip()]
        return "\n".join(lines[-6:])[-600:]

    def _logged_in(self):
        try:
            d = run_probe(self.target, {"only": [self.engine, self.dir], "usage": False}, timeout=60)
            return any(a.get("loggedIn") for a in d["accounts"])
        except Exception:
            return False

    def _watch(self):
        end = time.time() + 15 * 60
        while time.time() < end and self.state not in ("done", "error", "cancelled"):
            rc = self.proc.poll()
            if rc is not None:
                time.sleep(0.3)  # 让最后的输出读完
                if rc == 0 and self._logged_in():
                    return self._done(True)
                return self._done(False, self.tail() or f"login exited with code {rc}")
            if self.engine == "antigravity" and self.code_sent:
                if re.search(r"(invalid|failed|error)[^\n]*(code|grant|auth)", self.out[-3000:], re.I):
                    return self._done(False, self.tail())
                if time.time() - self.code_sent > 3 and self._logged_in():
                    return self._done(True)
                time.sleep(2)
            else:
                time.sleep(0.5)
        if self.state not in ("done", "error", "cancelled"):
            self._done(False, "timed out")

    def submit(self, code):
        code = (code or "").strip()
        if not code or len(code) > 2000 or not re.fullmatch(r"[\w\-.#~/=+%&:]+", code):
            raise ValueError("invalid code")
        if self.state not in ("waiting", "verifying"):
            raise ValueError("this sign-in is not waiting for a code")
        self.write(code)
        time.sleep(0.2)
        self.write("\r")
        self.code_sent, self.state = time.time(), "verifying"

    def kill(self):
        try:
            os.killpg(self.proc.pid, 15)
        except OSError:
            pass
        threading.Timer(2, lambda: os.close(self.master) if self.proc.poll() is not None else None).start()

    def cancel(self):
        self.state = "cancelled"
        self.kill()
        self.cleanup()

    def cleanup(self):
        """没登录成功：删掉为这次登录新建的账户目录（列表里不留空账户）。"""
        if not self.fresh or not re.fullmatch(rf"/[\w./ +@-]+/{re.escape(ACCT_ROOT)}/{self.engine}/[\w.-]+", self.dir):
            return
        try:
            self.proc.wait(8)  # 等登录进程退出（它退出前还可能往目录里写东西）
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.5)
        if self.target == "local":
            import shutil
            shutil.rmtree(self.dir, ignore_errors=True)
        else:
            subprocess.run(ssh_base(self.target) + ["rm -rf -- " + shlex.quote(self.dir)], capture_output=True, timeout=60)

    def summary(self):
        return {"id": self.id, "engine": self.engine, "target": self.target, "dir": self.dir, "state": self.state,
                "url": self.url, "userCode": self.user_code, "needsCode": self.needs_code, "error": self.error,
                "account": acct_id(self.engine, self.target, self.dir), "output": self.tail() if self.state != "waiting" else None}


def acct_slug(s):
    s = re.sub(r"[^\w.-]+", "-", (s or "").strip().lower()).strip("-.")[:40]
    return s or "account-" + uuid.uuid4().hex[:4]


def login_start(body):
    target, engine = body.get("target") or "local", body.get("engine")
    if engine not in ACCT_ENGINES:
        raise ValueError("engine must be claude, codex or antigravity")
    if target != "local":
        server(target)
    label = " ".join((body.get("label") or "").split())[:60] or None
    fresh = False
    if body.get("account"):  # 重新登录已有账户
        d = acct_lookup(body["account"], engine, target)
    elif body.get("dir"):  # 指定路径
        d = body["dir"].strip()
        if not re.fullmatch(r"~?/[\w./ +@-]{1,300}", d) or ".." in d:
            raise ValueError("invalid folder")
        home = acct_target_home(target)
        d = home + d[1:] if d.startswith("~") else d
        acct_mkdir(target, d)
    elif body.get("useDefault"):
        d = ""
    else:  # 新账户：~/.local/share/spark/accounts/<engine>/<名字>
        d = f"{acct_target_home(target)}/{ACCT_ROOT}/{engine}/{acct_slug(label)}"
        fresh = not any(a["dir"] == d for a in (_acct_cache.get(target) or (0, {"accounts": []}))[1]["accounts"])
        acct_mkdir(target, d)
    for j in list(LoginJob.jobs.values()):  # 同一个账户只保留一个登录过程
        if (j.target, j.engine, j.dir) == (target, engine, d) and j.state in ("starting", "waiting", "verifying"):
            j.cancel()
    j = LoginJob(target, engine, d, label)
    j.fresh = fresh
    end = time.time() + 45
    while time.time() < end and j.state == "starting" and j.proc.poll() is None:
        time.sleep(0.3)
    if j.state == "starting":
        time.sleep(0.5)
        if j.proc.poll() is not None or not j.url:
            err = j.tail() or "could not start sign-in"
            j.cancel()
            raise RuntimeError(err)
    return j.summary()


def acct_cli(target, engine, d, args, timeout=60):
    tool = {"claude": "claude", "codex": "codex", "antigravity": "agy"}[engine]
    if engine == "antigravity" and d:
        args = [f"--gemini_dir={d}", *args]
    r = subprocess.run(tool_cmd(target, tool, "~", args, d), capture_output=True, text=True, timeout=timeout,
                       stdin=subprocess.DEVNULL, errors="replace", env={**os.environ, "PATH": LOCAL_PATH, "BROWSER": "true"})
    return r.returncode, ANSI.sub("", r.stdout + r.stderr)


def logout(body):
    aid = body.get("account")
    target = body.get("target") or (_acct_dirs.get(aid) or (None, "local"))[1]
    engine, target, d = _acct_dirs.get(aid) or (None, target, None)
    if engine is None:
        d = acct_lookup(aid, None, target)
        engine, target, d = _acct_dirs[aid]
    busy = [s for s in live_sessions() if s.engine == engine and s.target == target and s.acct == d
            and s.status in ("running", "waiting")]
    if busy:
        raise ValueError("a chat is still running with this account; stop it first")
    if engine == "claude":
        rc, out = acct_cli(target, engine, d, ["auth", "logout"])
    elif engine == "codex":
        for k in [k for k in CodexServer.servers if k == (target, d)]:
            CodexServer.servers[k].shutdown()
        rc, out = acct_cli(target, engine, d, ["logout"])
    else:
        rc, out = agy_logout(target, d)
    _acct_cache.pop(target, None)
    claude_models.pop((target, d), None)
    if rc:
        raise RuntimeError(out.strip()[-300:] or "sign out failed")
    return {"ok": True}


def acct_forget(body):
    """从列表移除：Spark 新建的账户目录直接删除（先登出）；其他目录只是隐藏，不动文件。"""
    aid = body.get("account")
    engine, target, d = _acct_dirs.get(aid) or (None, None, None)
    if not engine:
        raise ValueError("unknown account; refresh the account list")
    if any(s.acct == d and s.engine == engine and s.target == target for s in live_sessions()):
        raise ValueError("close the chats that use this account first")
    with acct_lock:
        reg = acct_reg()
        reg["extra"] = [x for x in reg["extra"] if not (x["engine"] == engine and x["target"] == target and x["dir"] == d)]
        reg["labels"].pop(aid, None)
        if f"/{ACCT_ROOT}/{engine}/" in d and body.get("delete", True):
            try:
                logout({"account": aid})
            except Exception:
                pass
            if not re.fullmatch(rf"/[\w./ +@-]+/{re.escape(ACCT_ROOT)}/{engine}/[\w.-]+", d):
                raise ValueError("refusing to delete this folder")
            if target == "local":
                import shutil
                shutil.rmtree(d, ignore_errors=True)
            else:
                subprocess.run(ssh_base(target) + ["rm -rf -- " + shlex.quote(d)], capture_output=True, timeout=60)
        elif aid not in reg["hidden"]:
            reg["hidden"].append(aid)
        for k, v in list(reg["active"].items()):
            if v == aid:
                reg["active"].pop(k)
        acct_save(reg)
    _acct_cache.pop(target, None)
    return {"ok": True}


def acct_update(body):
    aid = body.get("account")
    engine, target, d = _acct_dirs.get(aid) or (None, None, None)
    if not engine:
        raise ValueError("unknown account; refresh the account list")
    with acct_lock:
        reg = acct_reg()
        if "label" in body:
            lb = " ".join((body.get("label") or "").split())[:60]
            if lb:
                reg["labels"][aid] = lb
            else:
                reg["labels"].pop(aid, None)
        if body.get("use"):
            reg["active"][f"{engine}|{target}"] = aid
        acct_save(reg)
    hit = _acct_cache.get(target)
    if hit:  # 不必重新探测：直接改缓存
        for a in hit[1]["accounts"]:
            if a["id"] == aid and "label" in body:
                a["label"] = reg["labels"].get(aid)
            if body.get("use") and a["engine"] == engine:
                a["active"] = a["id"] == aid
    return {"ok": True}


def acct_add(body):
    """手动添加一个已有的配置目录（例如另一个 CLAUDE_CONFIG_DIR）。"""
    target, engine = body.get("target") or "local", body.get("engine")
    if engine not in ACCT_ENGINES:
        raise ValueError("bad engine")
    d = (body.get("dir") or "").strip()
    if not re.fullmatch(r"~?/[\w./ +@-]{1,300}", d) or ".." in d:
        raise ValueError("invalid folder")
    home = acct_target_home(target)
    d = (home + d[1:] if d.startswith("~") else d).rstrip("/")
    with acct_lock:
        reg = acct_reg()
        if not any(x["dir"] == d and x["target"] == target and x["engine"] == engine for x in reg["extra"]):
            reg["extra"].append({"engine": engine, "target": target, "dir": d})
        aid = acct_id(engine, target, d)
        if aid in reg["hidden"]:
            reg["hidden"].remove(aid)
        if body.get("label"):
            reg["labels"][aid] = " ".join(body["label"].split())[:60]
        acct_save(reg)
    return accounts(target, refresh=True)


# ---------------------------------------------------------------- Antigravity（agy acp：Agent Client Protocol，stdio JSON-RPC 2.0）

class AcpConn:
    """一个 `agy acp` 进程。每个对话一个连接（历史列表 / 模型列表用临时连接）。"""

    def __init__(self, target, cwd, acct, on_notify=None, on_request=None, on_exit=None):
        self.next_id, self.waiters, self.dead, self.err = 0, {}, False, []
        self.wlock = threading.Lock()
        self.on_notify, self.on_request, self.on_exit = on_notify, on_request, on_exit
        args = ["acp"] + ([f"--gemini_dir={acct}"] if acct else [])
        self.proc = popen(tool_cmd(target, "agy", cwd, args, acct))
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._stderr, daemon=True).start()
        self.init = self.request("initialize", {"protocolVersion": 1, "clientInfo": {"name": "spark-agents", "title": "Spark Agents", "version": "1.0"},
                                                "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False}},
                                 timeout=90)

    def _stderr(self):
        for line in self.proc.stderr:
            line = ANSI.sub("", line).strip()
            if line and not re.match(r"^[EWI]\d{4} ", line):  # 跳过 glog 日志行
                self.err = (self.err + [line])[-8:]

    def _send(self, msg):
        with self.wlock:
            try:
                self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", **msg}) + "\n")
                self.proc.stdin.flush()
            except (BrokenPipeError, ValueError, OSError):
                self.dead = True
                raise RuntimeError("connection to Antigravity was lost")

    def notify(self, method, params=None):
        self._send({"method": method, "params": params or {}})

    def request(self, method, params, timeout=120):
        with self.wlock:
            self.next_id += 1
            rid = self.next_id
        ev = threading.Event()
        self.waiters[rid] = [ev, None]
        self._send({"id": rid, "method": method, "params": params})
        if not ev.wait(timeout):
            self.waiters.pop(rid, None)
            raise RuntimeError(f"antigravity {method}: timed out")
        msg = self.waiters.pop(rid)[1]
        if "error" in msg:
            e = msg["error"]
            raise RuntimeError(e.get("message", str(e)) if isinstance(e, dict) else str(e))
        return msg.get("result") or {}

    def respond(self, rid, result=None, error=None):
        self._send({"id": rid, **({"error": error} if error else {"result": result if result is not None else {}})})

    def _read(self):
        for line in self.proc.stdout:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if m.get("type") == "spark_error":
                self.err.append(m.get("message") or "")
                break
            if m.get("type") == "spark_pid":
                continue
            if "method" in m and "id" in m:
                try:
                    if self.on_request:
                        self.on_request(m)
                    else:
                        self.respond(m["id"], error={"code": -32601, "message": "not supported"})
                except Exception:
                    pass
            elif "method" in m:
                if self.on_notify:
                    try:
                        self.on_notify(m)
                    except Exception:
                        pass
            elif "id" in m:
                w = self.waiters.get(m["id"])
                if w:
                    w[1] = m
                    w[0].set()
        self.proc.wait()
        self.dead = True
        why = "; ".join(self.err[-2:]) or "Antigravity exited"
        for w in list(self.waiters.values()):
            w[1] = {"error": {"message": why}}
            w[0].set()
        if self.on_exit:
            self.on_exit(why)

    def close(self):
        self.on_exit = None
        try:
            os.killpg(self.proc.pid, 15)
        except OSError:
            pass


agy_cache = {}  # (机器, 账户) -> {"models": [...], "modes": [...]}，来自最近一次 session/new


def acp_options(r):
    """session/new 结果里的模式、模型、配置项（新旧两种写法都认）。"""
    modes = (r.get("modes") or {})
    models = (r.get("models") or {})
    cfg = r.get("configOptions") or []
    out = {"modes": [{"id": m.get("id"), "name": m.get("name") or m.get("id"), "description": m.get("description")}
                     for m in modes.get("availableModes") or []],
           "mode": modes.get("currentModeId"),
           "models": [{"id": m.get("modelId") or m.get("id"), "name": m.get("name") or m.get("modelId"), "description": m.get("description")}
                      for m in models.get("availableModels") or []],
           "model": models.get("currentModelId"), "config": cfg}
    for o in cfg:  # configOptions：category = mode / model / thought_level
        cat, opts = o.get("category") or o.get("id"), o.get("options") or []
        flat = []
        for x in opts:
            flat += x.get("options") if isinstance(x, dict) and x.get("options") else [x]
        vals = [{"id": x.get("value") or x.get("id"), "name": x.get("name") or x.get("value"), "description": x.get("description")} for x in flat if isinstance(x, dict)]
        if cat == "model":  # 新写法优先：模型和思考强度分开选（旧的 models 列表是二者的组合）
            out["models"], out["model"] = vals, o.get("currentValue")
        elif cat == "mode" and not out["modes"]:
            out["modes"], out["mode"] = vals, o.get("currentValue")
        elif cat in ("thought_level", "effort", "reasoning_effort"):
            out["efforts"], out["effort"], out["effortOption"] = vals, o.get("currentValue"), o.get("id")
        if cat == "model":
            out["modelOption"] = o.get("id")
        if cat == "mode":
            out["modeOption"] = o.get("id")
    return out


class AgySession(Session):
    conn = None
    closed = False
    loading = False
    home = None
    opts = None
    turn = 0

    def abs_cwd(self):
        c = self.cwd or "~"
        return (self.home or HOME) + c[1:] if c.startswith("~") else c

    def start(self, resume=None, force=False):
        if self.home is None:
            self.home = acct_target_home(self.target)
        if self.conn:
            self.conn.close()
        self.conn = AcpConn(self.target, self.cwd, self.acct, self.on_notify, self.on_request, self.on_exit)
        cwd = self.abs_cwd()
        try:
            if not resume and self.fork and self.fork.get("from"):  # 分叉整段对话：临时连接里 fork，再像恢复一样加载（带历史）
                tmp = AcpConn(self.target, self.cwd, self.acct)
                try:
                    resume = tmp.request("session/fork", {"sessionId": self.fork["from"], "cwd": cwd, "mcpServers": []}, timeout=180).get("sessionId")
                finally:
                    tmp.close()
                if not resume:
                    raise RuntimeError("Antigravity could not fork the conversation")
            if resume:
                self.native_id, self.loading = resume, True
                try:
                    r = self.conn.request("session/load", {"sessionId": resume, "cwd": cwd, "mcpServers": []}, timeout=300)
                finally:
                    self.loading = False
            else:
                r = self.conn.request("session/new", {"cwd": cwd, "mcpServers": []}, timeout=180)
                self.native_id = r.get("sessionId")
        except RuntimeError as e:
            if "auth" in str(e).lower():
                raise RuntimeError("Antigravity is not signed in on this machine. Sign in from the account menu.")
            raise
        self.opts = acp_options(r)
        agy_cache[(self.target, self.acct)] = {k: self.opts.get(k) for k in ("models", "modes", "efforts")}
        want_mode = self.mode if self.mode and self.mode != "default" else None
        if want_mode and want_mode != self.opts.get("mode") and any(m["id"] == want_mode for m in self.opts["modes"]):
            self._set("mode", want_mode)
        if self.model and self.model != self.opts.get("model"):
            try:
                self._set("model", self.model)
            except Exception:
                self.model = self.opts.get("model")
        if self.effort and self.opts.get("effortOption"):
            try:
                self._set("effort", self.effort)
            except Exception:
                pass
        self.mode = self.opts.get("mode") or self.mode
        self.model = self.opts.get("model") or self.model
        self.effort = self.opts.get("effort") or self.effort
        self.emit({"type": "spark_acp_session", "sessionId": self.native_id, "cwd": cwd, **{k: v for k, v in self.opts.items() if k != "config"},
                   "agent": (self.conn.init.get("agentInfo") or {})})
        self.set_status("idle")

    def _set(self, what, value):
        o = self.opts or {}
        opt = o.get(f"{what}Option")
        if opt:
            r = self.conn.request("session/set_config_option", {"sessionId": self.native_id, "configId": opt, "value": value}, timeout=60)
            if r.get("configOptions"):
                self.opts.update({k: v for k, v in acp_options({"configOptions": r["configOptions"]}).items() if v})
        elif what == "mode":
            self.conn.request("session/set_mode", {"sessionId": self.native_id, "modeId": value}, timeout=60)
        elif what == "model":
            self.conn.request("session/set_model", {"sessionId": self.native_id, "modelId": value}, timeout=60)
        else:
            raise ValueError(f"Antigravity does not support changing {what}")
        o[what] = value

    def on_notify(self, m):
        if m.get("method") != "session/update":
            return self.emit({"type": "acp_notify", "method": m.get("method"), "params": m.get("params")})
        u = (m.get("params") or {}).get("update") or {}
        ev = {"type": "acp", "update": u}
        if self.loading:
            ev["spark_history"] = True
        k = u.get("sessionUpdate")
        if k == "current_mode_update":
            self.mode = u.get("currentModeId") or u.get("modeId") or self.mode
        elif k == "config_option_update" and u.get("configOptions"):
            o = acp_options({"configOptions": u["configOptions"]})
            self.opts.update({k2: v for k2, v in o.items() if v}) if self.opts else None
            self.model, self.mode = o.get("model") or self.model, o.get("mode") or self.mode
            self.effort = o.get("effort") or self.effort
        elif k == "session_info_update" and u.get("title") and not self.loading:
            self.title = " ".join(u["title"].split())[:120]
            self.emit({"type": "spark_title", "title": self.title})
        self.emit(ev)

    def on_request(self, m):
        if m.get("method") == "session/request_permission":
            rid = str(m["id"])
            self.pending[rid] = m
            p = m.get("params") or {}
            self.emit({"type": "spark_acp_permission", "request_id": rid, "toolCall": p.get("toolCall"), "options": p.get("options") or []})
            self.set_status("waiting")
        else:
            self.conn.respond(m["id"], error={"code": -32601, "message": f"{m.get('method')} is not supported by Spark Agents"})

    def on_exit(self, why):
        if self.closed:
            return
        self.pending.clear()
        self.set_status("disconnected", why)

    def send(self, text, images=None, blocks=None):
        if not self.conn or self.conn.dead:
            raise ValueError("disconnected")
        if not self.title:
            self.title = " ".join(text.split())[:120]
        caps = ((self.conn.init or {}).get("agentCapabilities") or {}).get("promptCapabilities") or {}
        parts = image_parts(self.target, images) if images and caps.get("image") else []
        if parts and not blocks:
            blocks = [{"type": "text", "text": text}] + [{"type": "image", "mimeType": mime, "data": data} for _, mime, data in parts]
        self.emit({"type": "spark_user", "text": text, "time": time.time(), **({"images": [p for p, _, _ in parts]} if parts else {})})
        self.turn += 1
        n = self.turn
        self.set_status("running")

        def go():
            try:
                r = self.conn.request("session/prompt", {"sessionId": self.native_id, "prompt": blocks or [{"type": "text", "text": text}]},
                                      timeout=24 * 3600)
                self.emit({"type": "spark_acp_done", "stopReason": r.get("stopReason"), "usage": r.get("usage") or r.get("_meta")})
            except Exception as e:
                if self.closed or (self.conn and self.conn.dead):
                    return
                self.emit({"type": "spark_acp_done", "stopReason": "error", "error": str(e)[-500:]})
            for rid in list(self.pending):
                self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": "cancel"})
            self.pending.clear()
            if n == self.turn:
                self.set_status("idle")
        threading.Thread(target=go, daemon=True).start()

    def btw_answer(self, q):
        """/btw：在临时连接里分叉（fork）当前对话再问，不影响主对话。"""
        c = AcpConn(self.target, self.cwd, self.acct)
        sid = None
        try:
            parts = []
            c.on_notify = lambda m: parts.append(((m.get("params") or {}).get("update") or {}))
            r = c.request("session/fork", {"sessionId": self.native_id, "cwd": self.abs_cwd(), "mcpServers": []}, timeout=120)
            sid = r.get("sessionId")
            o = acp_options(r)
            for what, val in (("model", self.model), ("effort", self.effort)):  # 和主对话用同一个模型
                if val and o.get(f"{what}Option") and val != o.get(what):
                    try:
                        c.request("session/set_config_option", {"sessionId": sid, "configId": o[f"{what}Option"], "value": val}, timeout=30)
                    except Exception:
                        pass
            if any(m["id"] == "plan" for m in o["modes"]):
                c.request("session/set_mode", {"sessionId": sid, "modeId": "plan"}, timeout=30)
            parts.clear()
            c.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": BTW_PROMPT + q}]}, timeout=600)
            return "".join(((u.get("content") or {}).get("text") or "") for u in parts if u.get("sessionUpdate") == "agent_message_chunk")
        finally:
            c.close()
            if sid:  # 分叉出来的对话不留在历史里
                threading.Thread(target=lambda: acct_cli(self.target, "antigravity", self.acct, ["conversations", "clean", "--yes", sid]),
                                 daemon=True).start()

    def control(self, body):
        a = body.get("action")
        if a == "btw":
            return self.btw(body.get("q") or "")
        if a == "rename":
            return self.rename(body.get("title"))
        if not self.conn or self.conn.dead:
            raise ValueError("disconnected")
        if a == "permission":
            rid = str(body["request_id"])
            m = self.pending.get(rid)
            if not m:
                raise ValueError("this request was already answered")
            opts = (m.get("params") or {}).get("options") or []
            oid = body.get("option")
            if not oid:
                kind = {"allow": "allow_once", "allow_session": "allow_always", "deny": "reject_once"}.get(body.get("decision"), "reject_once")
                oid = next((o.get("optionId") for o in opts if o.get("kind") == kind), None) or \
                    next((o.get("optionId") for o in opts if (o.get("kind") or "").startswith(kind.split("_")[0])), None)
            if oid:
                self.conn.respond(m["id"], {"outcome": {"outcome": "selected", "optionId": oid}})
            else:
                self.conn.respond(m["id"], {"outcome": {"outcome": "cancelled"}})
            self.pending.pop(rid, None)
            self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": body.get("decision") or oid})
            self.set_status("waiting" if self.pending else "running")
            if (body.get("message") or "").strip():  # 拒绝时附的理由：作为插话发给它
                threading.Timer(0.5, lambda: self.send(body["message"].strip())).start()
        elif a == "interrupt":
            for rid, m in list(self.pending.items()):
                self.conn.respond(m["id"], {"outcome": {"outcome": "cancelled"}})
                self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": "cancel"})
            self.pending.clear()
            self.conn.notify("session/cancel", {"sessionId": self.native_id})
        elif a == "mode":
            self._set("mode", body.get("mode"))
            self.mode = body.get("mode")
            self.emit({"type": "spark_mode", "mode": self.mode})
        elif a == "model":
            self._set("model", body.get("model"))
            self.model = body.get("model")
            self.emit({"type": "spark_model", "model": self.model})
        elif a == "effort":
            self._set("effort", body.get("effort"))
            self.effort = body.get("effort")
            self.emit({"type": "spark_effort", "effort": self.effort})
        elif a == "compact":
            self.send("/compact")
        else:
            raise ValueError("unknown action")

    def close(self):
        self.closed = True
        if self.conn:
            try:
                if self.native_id and not self.conn.dead:
                    self.conn.request("session/close", {"sessionId": self.native_id}, timeout=5)
            except Exception:
                pass
            self.conn.close()


def agy_history(target, acct=""):
    c = AcpConn(target, "~", acct)
    try:
        out, cursor = [], None
        for _ in range(10):
            r = c.request("session/list", {"cursor": cursor} if cursor else {}, timeout=60)
            for s in r.get("sessions") or []:
                t = s.get("updatedAt") or s.get("lastUpdated")
                out.append({"id": s.get("sessionId"), "cwd": s.get("cwd"), "title": " ".join((s.get("title") or "").split())[:160] or "Untitled",
                            "mtime": (ts_parse(t) if isinstance(t, str) else (t / 1000 if t and t > 1e11 else t)) or 0})
            cursor = r.get("nextCursor")
            if not cursor or len(out) >= HIST_LIMIT:
                break
        out.sort(key=lambda x: -(x["mtime"] or 0))
        return out[:HIST_LIMIT]
    except RuntimeError as e:
        if "auth" in str(e).lower():
            return []
        raise
    finally:
        c.close()


def ts_parse(s):
    from datetime import datetime
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def agy_delete(target, acct, hid):
    rc, out = acct_cli(target, "antigravity", acct, ["conversations", "clean", "--yes", hid])
    if rc:
        raise ValueError(out.strip()[-200:] or "delete failed")


def agy_models(target, acct=""):
    hit = agy_cache.get((target, acct))
    if hit and hit.get("models"):
        return [{**m, "efforts": [e["id"] for e in hit.get("efforts") or []]} for m in hit["models"]]
    rc, out = acct_cli(target, "antigravity", acct, ["models"], timeout=60)
    if rc:
        return []
    res, seen = [], {}
    for l in out.splitlines():  # 制表符分隔："gemini-4-neon-high<TAB>Gemini 4 Neon (High)"
        f = l.strip().split("\t")
        if len(f) >= 2 and re.fullmatch(r"[\w.:/-]+", f[0]):
            m = re.match(r"^(.*?)\s*\((low|medium|high|xhigh|max|extra)\)\s*$", f[1].strip(), re.I)
            eff = {"extra": "xhigh"}.get(m.group(2).lower(), m.group(2).lower()) if m else None
            base = f[0][:-(len(eff) + 1)] if eff and f[0].endswith("-" + eff) else f[0]
            if base not in seen:
                seen[base] = {"id": base, "name": m.group(1) if m else f[1].strip(), "efforts": []}
                res.append(seen[base])
            if eff and eff not in seen[base]["efforts"]:
                seen[base]["efforts"].append(eff)
    if res:
        return res
    for l in out.splitlines():  # 旧格式：形如 "  gemini-x  Gemini X (default)" 或 "- Gemini X (gemini-x)"
        l = l.strip(" -*•\t")
        if not l or l.lower().startswith(("fetching", "available", "model")):
            continue
        m = re.match(r"^(.+?)\s*\(([\w.:/-]+)\)\s*(\(default\))?$", l) or re.match(r"^([\w.:/-]+)\s{2,}(.+?)$", l)
        if m:
            a, b = m.group(1).strip(), m.group(2).strip()
            mid, name = (b, a) if " " in a or re.match(r"^\(", l) else (a, b)
            res.append({"id": mid, "name": name, "default": "default" in l.lower()})
    return res


def agy_logout(target, d):
    c = AcpConn(target, "~", d)
    try:
        c.request("logout", {}, timeout=30)
        return 0, ""
    except RuntimeError as e:
        return 1, str(e)
    finally:
        c.close()


ENGINES = {"claude": ClaudeSession, "codex": CodexSession, "opencode": OpencodeSession, "antigravity": AgySession}
ENGINE_MODES = {"claude": CLAUDE_MODES, "codex": CODEX_MODES, "opencode": OC_MODES, "antigravity": None}  # Antigravity 的模式由 agy 提供
DEFAULT_MODE = {"claude": "default", "codex": "auto", "opencode": "default", "antigravity": "default"}


LS_DIRS = r"""
import json, os, sys
p = os.path.expanduser(sys.argv[1] or "~")
p = os.path.abspath(p if os.path.isabs(p) else os.path.join(os.path.expanduser("~"), p))
out = {"path": p, "home": os.path.expanduser("~"), "parent": os.path.dirname(p) if p != "/" else None, "dirs": [], "ok": True}
try:
    with os.scandir(p) as it:
        for e in it:
            try:
                if e.is_dir():
                    out["dirs"].append([e.name, os.path.isdir(os.path.join(e.path, ".git"))])
            except OSError:
                pass
except OSError as ex:
    out["ok"] = False; out["error"] = ex.strerror or str(ex)
out["dirs"].sort(key=lambda d: (d[0].startswith("."), d[0].lower()))
out["more"] = len(out["dirs"]) > 800; out["dirs"] = out["dirs"][:800]
print(json.dumps(out))
"""


def list_dirs(target, path):
    """文件夹浏览器：列出 path 下的子目录（[名字, 是否 git 仓库]）。本机直接跑，远程经 ssh 跑同一段脚本。"""
    path = (path or "~").strip()
    if not re.fullmatch(r"~?/?[\w./ +@-]{0,300}", path):
        raise ValueError("invalid folder")
    if target == "local":
        cmd = [sys.executable, "-c", LS_DIRS, path]
    else:
        server(target)
        cmd = ssh_base(target) + ["python3 - " + shlex.quote(path)]
    r = subprocess.run(cmd, input=None if target == "local" else LS_DIRS, capture_output=True, text=True, timeout=30)
    if r.returncode:
        raise RuntimeError((r.stderr.strip() or "cannot list folder")[-200:])
    return json.loads(r.stdout)


def remote_home(target):
    if target == "local":
        return HOME
    r = subprocess.run(ssh_base(target) + ["printf %s \"$HOME\""], capture_output=True, text=True, timeout=30)
    return r.stdout.strip() or None


def new_session(body):
    engine, target = body.get("engine"), body.get("target") or "local"
    if engine not in ENGINES:
        raise ValueError("engine must be claude, codex, opencode or antigravity")
    if engine == "opencode" and (body.get("target") or "local") != "local":
        raise ValueError("opencode runs on this Spark only")
    if target != "local":
        server(target)
    cwd = (body.get("cwd") or "").strip()  # 空 = 未归档（新建时给它一个自己的目录，见 new_unfiled_dir）；"~" 仍是家目录
    if cwd and not re.fullmatch(r"~?/?[\w./ +@-]{0,300}", cwd):
        raise ValueError("invalid folder")
    mode = body.get("mode") or DEFAULT_MODE[engine]
    if (mode not in ENGINE_MODES[engine]) if ENGINE_MODES[engine] is not None else not re.fullmatch(r"[\w-]{1,40}", mode):
        raise ValueError("invalid mode")
    acct = acct_lookup(body["account"], engine, target) if body.get("account") else \
        (active_acct(engine, target) if engine in ACCT_ENGINES else "")
    model = (body.get("model") or "").strip() or None
    if model and not re.fullmatch(r"[\w.:\[\]/-]{1,80}", model):
        raise ValueError("invalid model")
    effort = (body.get("effort") or "").strip() or None
    if effort and not effort_ok(effort):
        raise ValueError("invalid effort")
    resume = body.get("resume") or None
    if resume and not re.fullmatch(r"[\w-]{8,80}", resume):
        raise ValueError("invalid session id")
    if resume:
        old = next((x for x in live_sessions() if x.native_id == resume and x.target == target and x.engine == engine), None)
        if old:  # 已在 Spark Agents 里打开（或断开了）：回到那个对话，必要时重连
            if old.status in ("disconnected", "error"):
                try:
                    old.revive(force=bool(body.get("force")))
                except Exception as e:
                    if "active writer" in str(e):
                        return {"locked": True, "message": str(e), "holders": codex_lock_holders(target, resume, old.acct), "session": old.id}
                    raise ValueError(str(e))
            return old.summary()
    if resume and engine == "codex" and body.get("force"):
        codex_takeover(target, resume, acct)
    if not cwd:
        cwd = "~" if resume else new_unfiled_dir(target)
    if body.get("worktree") and not resume:  # 在独立的 git worktree 里做：<仓库>.worktrees/<名字>，分支 spark/<名字>
        wt = hist_json(target, "git", input=json.dumps({"op": "worktree_add", "cwd": cwd, "name": body.get("worktree_name") or ""}), timeout=180)
        home = target_home(target)
        cwd = short_path(wt["path"], home)
        store_edit(PROJ_FILE, target, cwd, {"worktree_of": wt["repo"], "branch": wt["branch"]})
    s = ENGINES[engine](engine, target, cwd, model, mode, body.get("title") or "", effort)
    s.acct = acct
    s.ephemeral = bool(body.get("ephemeral")) and not resume
    s.native_id = resume  # 先记下：连点两次回到同一个会话；启动失败也能用 revive 重试
    with slock:
        sessions[s.id] = s

    def boot():  # 在后台启动（读历史 / 连 SSH / 起 app-server 可能要几秒）：请求马上返回，页面先显示对话框架，历史经 SSE 到达
        try:
            s.start(resume)
        except Exception as e:
            if engine == "codex" and resume and "active writer" in str(e):  # 会话被别的 Codex 进程占着：页面弹出接管确认
                try:
                    hs = codex_lock_holders(target, resume, acct)
                except Exception:
                    hs = []
                s.emit({"type": "spark_locked", "message": str(e), "holders": hs})
            s.set_status("error", str(e))
        try:
            save_index()
        except Exception:
            pass
    threading.Thread(target=boot, daemon=True).start()
    return s.summary()


def fork_point(s, at):
    """分叉点 at = {"index": 第几条用户消息, "text": 它的原文} -> 各引擎需要的信息；None = 整段复制。"""
    if not at:
        return None
    idx, text = int(at.get("index") or 0), at.get("text") or ""
    want = " ".join(text.split())[:300]
    if s.engine == "claude":
        return hist_json(s.target, "forkpoint", s.native_id, str(idx), input=text, acct=s.acct)
    if s.engine == "codex":
        th = (s.srv.request("thread/read", {"threadId": s.native_id, "includeTurns": True}, timeout=120).get("thread") or {})
        users = []  # (轮次序号, 文本)
        turns = th.get("turns") or []
        for ti, turn in enumerate(turns):
            for it in turn.get("items") or []:
                if it.get("type") == "userMessage":
                    users.append((ti, "\n".join(x.get("text") or "" for x in it.get("content") or [])))
        hits = [i for i, u in enumerate(users) if want and " ".join(u[1].split())[:300].startswith(want[:200])]
        i = min(hits, key=lambda k: abs(k - idx)) if hits else idx
        if not 0 <= i < len(users):
            raise ValueError("could not find that message in the conversation")
        ti = users[i][0]
        return {"lastTurnId": turns[ti - 1].get("id") if ti > 0 else None}
    if s.engine == "opencode":
        msgs, cursor = [], None
        for _ in range(40):
            q = f"?cursor={urllib.parse.quote(cursor)}" if cursor else "?order=asc&limit=200"
            r = oc_req("GET", f"/api/session/{s.native_id}/message{q}", timeout=60)
            msgs += r.get("data") or []
            cursor = (r.get("cursor") or {}).get("next")
            if not cursor or not r.get("data"):
                break
        users = [m for m in msgs if (m.get("role") or m.get("type")) == "user"]
        def mtext(m):
            return " ".join(" ".join(str(x.get("text") or "") for x in (m.get("parts") or m.get("content") or []) if isinstance(x, dict)).split()) or \
                " ".join(str(m.get("text") or "").split())
        hits = [i for i, m in enumerate(users) if want and mtext(m)[:300].startswith(want[:200])]
        i = min(hits, key=lambda k: abs(k - idx)) if hits else idx
        if not 0 <= i < len(users):
            raise ValueError("could not find that message in the conversation")
        return {"before": users[i].get("id")}
    raise ValueError(f"{s.engine} can only fork the whole conversation")


def fork_session(s, body):
    """从 s 分叉出一个新对话（原对话不变）。body.at：从哪条用户消息之前分叉（不给 = 整段复制）；
    body.text / images：分叉后马上发出的消息（编辑后重发）；body.restore_files：Claude 先把文件恢复到那条消息之前。"""
    if not s.native_id:
        raise ValueError("the conversation has not started yet")
    at = body.get("at") or None
    if at and s.engine == "antigravity":
        raise ValueError("Antigravity can only fork the whole conversation")
    if s.status in ("disconnected", "error"):
        s.revive()
    point = fork_point(s, at)
    files = None
    if body.get("restore_files"):
        if s.engine != "claude":
            raise ValueError("only Claude Code can restore files")
        files = s.rewind_files(at or {})
    text, images = (body.get("text") or "").strip(), [x for x in body.get("images") or [] if isinstance(x, str)]
    title = " ".join((body.get("title") or (s.title or "Chat") + " · branch").split())[:120]
    s2 = ENGINES[s.engine](s.engine, s.target, s.cwd, s.model, s.mode, title, s.effort)
    s2.acct = s.acct
    s2.home = getattr(s, "home", None)
    s2.fork = {"from": s.native_id, "at": at, "point": point}
    with slock:
        sessions[s2.id] = s2

    def boot():
        try:
            s2.start(None)
            if text:
                s2.send(text, images=images)
            for _ in range(600):  # Claude 的新会话 id 在第一条消息后才有：有了就把名字记下来
                if s2.native_id or s2.closed:
                    break
                time.sleep(0.5)
            if s2.native_id:
                try:
                    s2.rename(title)
                except Exception:
                    pass
        except Exception as e:
            s2.set_status("error", str(e))
        try:
            save_index()
        except Exception:
            pass
    threading.Thread(target=boot, daemon=True).start()
    return {**s2.summary(), **({"files": files} if files else {})}


_files_cache = {}  # (机器, 目录) -> (时间, 结果)


def list_files(target, cwd):
    """@ 引用的补全：目录下的文件（git 仓库按 git ls-files，含未跟踪的）；缓存 60 秒。"""
    if not re.fullmatch(r"~?/?[\w./ +@-]{0,300}", cwd or "~"):
        raise ValueError("invalid folder")
    k = (target, cwd or "~")
    hit = _files_cache.get(k)
    if hit and time.time() - hit[0] < 60:
        return hit[1]
    d = hist_json(target, "files", cwd or "~", timeout=60)
    _files_cache[k] = (time.time(), d)
    return d


def run_launcher(target, *args, timeout=60, acct=""):
    st = acct_set("codex", acct)
    if target == "local":
        cmd = ["bash", "-i", LAUNCH, *args]
    else:
        d = sync_helpers(target)
        cmd = ssh_base(target) + [(f"SPARK_SET={shlex.quote(st)} " if st else "") + "bash -i " +
                                  " ".join(shlex.quote(x) for x in [f"{d}/agent-launch.sh", *args])]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout, stdin=subprocess.DEVNULL,
                       env={**os.environ, "PATH": LOCAL_PATH, **({"SPARK_SET": st} if st else {})})
    line = next((x for x in r.stdout.splitlines() if x.startswith("@@SPARK@@")), None)
    if not line:
        raise RuntimeError((r.stderr or r.stdout).strip()[-300:] or "launcher failed")
    return json.loads(line[len("@@SPARK@@"):])


def codex_lock_holders(target, tid, acct=""):
    srv = CodexServer.servers.get((target, acct))
    own = srv.pid if srv and srv.proc.poll() is None else None
    hs = run_launcher(target, "codex-lock", tid, acct=acct).get("holders", [])
    for h in hs:
        h["spark"] = h["pid"] == own  # Spark Agents 自己的 app-server
    return hs


def codex_takeover(target, tid, acct=""):
    """强制接管：结束占着这个 Codex 会话的其他进程（只限自己的进程）。如果是自己的 app-server 占着，就重启它。"""
    srv = CodexServer.servers.get((target, acct))
    own = srv.pid if srv and srv.proc.poll() is None else None
    hs = run_launcher(target, "codex-lock", tid, acct=acct).get("holders", [])
    if own and any(h["pid"] == own for h in hs):
        busy = [x for x in live_sessions() if x.engine == "codex" and x.target == target and x.acct == acct
                and x.status not in ("disconnected", "error")]
        if busy:
            raise ValueError("Spark Agents itself still holds this conversation; close the other Codex chats on this machine first")
        srv.shutdown()
        own = None  # 已经关掉：它若还没退出，也一并结束
        time.sleep(1)
    left = run_launcher(target, "codex-lock", tid, "kill", str(own or 0), acct=acct).get("holders", [])
    left = [h for h in left if h["pid"] != own]
    if left:
        raise ValueError(f"could not stop pid {left[0]['pid']}")
    _hist_cache.pop((target, "codex", acct), None)


def save_index():
    """进行中对话的索引（服务重启后显示为可恢复）。"""
    os.makedirs(STATE, exist_ok=True)
    with slock:
        data = [x.summary() for x in sessions.values() if x.native_id]
    tmp = os.path.join(STATE, f"sessions.json.{threading.get_ident()}.tmp")
    with open(tmp, "w") as f:
        json.dump(data, f)
    os.replace(tmp, os.path.join(STATE, "sessions.json"))


def restore_index():
    """服务重启后把之前的会话列为"已断开"，打开时自动重连。"""
    for d in read_json(os.path.join(STATE, "sessions.json"), []):
        if d.get("engine") not in ENGINES or not d.get("native_id"):
            continue
        s = ENGINES[d["engine"]](
            d["engine"], d.get("target") or "local", d.get("cwd") or "~", d.get("model"), d.get("mode") or
            DEFAULT_MODE[d["engine"]], d.get("title") or "", d.get("effort"))
        s.id, s.native_id, s.created, s.updated = d["id"], d["native_id"], d.get("created", time.time()), d.get("updated", time.time())
        s.acct = d.get("acct") or ""
        s.ephemeral = bool(d.get("ephemeral"))
        s.status, s.error = "disconnected", None
        sessions[s.id] = s


_hist_cache = {}   # (机器, 引擎, 账户目录) -> (时间, 列表)
_hist_locks = {}
_hist_busy = set()
HIST_LIMIT = 500   # 每个引擎 / 账户最多列出的对话数（归档要看得到 30 天以前的对话）
HIST_TTL = 30


def remember_closed(s):
    """刚关掉的会话：历史缓存里还没有它（新对话 / 列表还没刷新）就先补一条，侧栏不用 refresh=1 也能马上显示。"""
    if not s.native_id:
        return
    hit = _hist_cache.get((s.target, s.engine, s.acct))
    if hit and not any(h.get("id") == s.native_id for h in hit[1]):
        hit[1].insert(0, {"id": s.native_id, "cwd": s.cwd, "title": s.title or "", "mtime": s.updated})


_hist_fail = {}    # (机器, 引擎, 账户目录) -> 上次失败的时间：共享项目的侧栏 60 秒内不再等它


def history(target, engine, refresh=False, acct=""):
    """各引擎自己的历史对话 [{id, cwd, title, mtime[, size]}]。缓存 30 秒；过期后先返回旧的，后台刷新（侧栏轮询不必等 ssh）。"""
    key = (target, engine, acct)
    hit = _hist_cache.get(key)
    if hit and not refresh:
        if time.time() - hit[0] >= HIST_TTL and key not in _hist_busy:
            _hist_busy.add(key)

            def bg():
                try:
                    _hist_fetch(key, True)
                except Exception:
                    pass
                finally:
                    _hist_busy.discard(key)
            threading.Thread(target=bg, daemon=True).start()
        return hit[1]
    try:
        out = _hist_fetch(key, refresh)
    except Exception:
        _hist_fail[key] = time.time()
        raise
    _hist_fail.pop(key, None)
    return out


def _hist_fetch(key, refresh):
    with _hist_locks.setdefault(key, threading.Lock()):  # 同一个列表同时只取一次，后到的直接用结果
        hit = _hist_cache.get(key)
        if hit and time.time() - hit[0] < (2 if refresh else HIST_TTL):
            return hit[1]
        target, engine, acct = key
        if engine == "opencode":
            out = oc_history() if target == "local" else []
        elif engine == "claude":
            try:
                out = json.loads(run_hist(target, "list", str(HIST_LIMIT), acct=acct) or "[]")
            except ValueError:
                out = []
        elif engine == "antigravity":
            out = agy_history(target, acct)
        else:
            srv = CodexServer.get(target, acct)
            r = srv.request("thread/list", {"limit": HIST_LIMIT}, timeout=60)
            try:  # Codex 自己归档的（含合并整理时归档的原对话）：放进 Spark 的归档，可在那里恢复
                ra = srv.request("thread/list", {"limit": HIST_LIMIT, "archived": True}, timeout=60)
            except Exception:
                ra = {}
            out = [{"id": t["id"], "cwd": next((e.get("cwd") for e in (t.get("environments") or []) if e.get("cwd")), t.get("cwd")),
                    "title": " ".join((t.get("name") or t.get("preview") or "").split())[:160],
                    "mtime": t.get("updatedAt") or t.get("createdAt"), **({"archived": True} if arc else {})}
                   for arc, rr in ((False, r), (True, ra)) for t in rr.get("data") or []]
            seen = set()  # thread/list 偶尔会重复返回同一个会话
            out = [x for x in out if x["title"] and not (x["id"] in seen or seen.add(x["id"]))]
        _hist_cache[key] = (time.time(), out)
        return out


def delete_history(target, engine, hid, acct=""):
    if not re.fullmatch(r"[\w-]{8,80}", hid or ""):
        raise ValueError("invalid id")
    if any(s.native_id == hid for s in live_sessions()):
        raise ValueError("close this conversation first")
    if engine == "opencode":
        oc_req("DELETE", f"/api/session/{hid}")
    elif engine == "claude":
        if "deleted" not in run_hist(target, "delete", hid, acct=acct):
            raise ValueError("not found")
    elif engine == "antigravity":
        agy_delete(target, acct, hid)
    else:
        srv = CodexServer.get(target, acct)
        srv.threads.pop(hid, None)
        try:
            srv.request("thread/unsubscribe", {"threadId": hid}, timeout=20)
        except Exception:
            pass
        srv.request("thread/delete", {"threadId": hid}, timeout=60)
    _hist_cache.pop((target, engine, acct), None)
    store_edit(META_FILE, target, chat_key(engine, acct_id(engine, target, acct), hid), {"title": None, "archived": None, "at": None})
    return {"ok": True}


# ---------------------------------------------------------------- 侧栏：项目 / 未归档 / 归档
#
# 服务器是唯一的数据来源：把 Spark 里打开的会话和各引擎自己的历史按原生 id 合并成"对话"，按文件夹分成项目，
# 网页和 Mac 版只负责显示（GET /agents/api/sidebar、/agents/api/archive）。
#   项目 = 文件夹（每台机器一份，所有助手共用）。STATE/projects.json：{机器: {绝对路径: {"name": 自定名, "added": 时间}}}，
#          只存自定名和手动添加的（还没有对话的）项目。
#   未归档 = 不选文件夹新建的对话：每个对话一个新目录 ~/.spark/chats/<时间>-<4 位十六进制>（互不干扰）；
#          在家目录里开的旧对话也算未归档。
#   归档 = 未归档的对话 30 天没动过（且没在 Spark 里运行）自动归档；任何对话都能手动归档 / 恢复。
#          STATE/chats.json：{机器: {"引擎:账户id:对话id": {"title": 自定标题, "archived": bool, "at": 设置时间}}}；
#          恢复（archived=false）后从恢复时间重新计 30 天。

UNFILED_REL = ".spark/chats"
ARCHIVE_DAYS = 30
PROJ_FILE = os.path.join(STATE, "projects.json")
META_FILE = os.path.join(STATE, "chats.json")
LIVE = ("starting", "idle", "running", "waiting")   # 在 Spark 里活着的会话（侧栏的绿点）
store_lock = threading.Lock()
_homes = {}


def write_json(path, data):
    path = os.path.realpath(path)  # 状态文件可以是软链接（测试实例共用真实的 chats.json / projects.json）
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{threading.get_ident()}.tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=1)
    os.replace(tmp, path)


def store_edit(path, target, key, fields):
    """改 {机器: {键: {字段}}} 里的一项；字段值为 None 表示删掉该字段，删空了整项去掉。"""
    with store_lock:
        d = read_json(path, {})
        if key not in (d.get(target) or {}) and all(v is None for v in fields.values()):
            return
        e = d.setdefault(target, {}).setdefault(key, {})
        for k, v in fields.items():
            if v is None:
                e.pop(k, None)
            else:
                e[k] = v
        if not e:
            d[target].pop(key)
        if not d[target]:
            d.pop(target)
        write_json(path, d)


def target_home(target):
    if target == "local":
        return HOME
    if target not in _homes:
        h = acct_target_home(target)
        if not h:
            return None
        _homes[target] = h
    return _homes[target]


def norm_path(p, home):
    p = (p or "").strip()
    if home and (p == "~" or p.startswith("~/")):
        p = home + p[1:]
    return posixpath.normpath(p) if p.startswith("/") else p


def short_path(p, home):
    return "~" + p[len(home):] if home and (p == home or p.startswith(home + "/")) else p


def is_unfiled(p, home):
    if not p or p == "~" or p.startswith(f"~/{UNFILED_REL}/"):
        return True
    return bool(home) and (p == home or p.startswith(f"{home}/{UNFILED_REL}/"))


def chat_key(engine, aid, hid):
    return f"{engine}:{aid}:{hid}"


def acct_of(engine, target, aid):
    """请求里的账户 id -> 目录（没给就用当前账户；opencode 没有账户）。"""
    if engine not in ENGINES:
        raise ValueError("unknown engine")
    if engine not in ACCT_ENGINES:
        return ""
    return acct_lookup(aid, engine, target) if aid else active_acct(engine, target)


def chats_for(target, engine, acct, hist, home, meta, any_acct=False):
    """一个引擎 / 账户的历史 + Spark 里打开的会话 -> 对话列表（按原生 id 合并，新的在前）。
    any_acct：也并入这个引擎其他账户在 Spark 里打开的会话（侧栏用；归档按账户逐个算，不重复）。"""
    now = time.time()
    live = [x for x in live_sessions() if x.target == target and x.engine == engine and (any_acct or x.acct == acct)]
    by_nid = {x.native_id: x for x in live if x.native_id}
    rows, seen = [], set(ephemeral_ids(target, engine))   # 临时提问（进行中的和等着删的）不进列表
    live = [x for x in live if not x.ephemeral]

    def row(hid, s, h):
        a = s.acct if s else acct
        aid = acct_id(engine, target, a)
        m = meta.get(chat_key(engine, aid, hid)) or {} if hid else {}
        cwd = norm_path(m.get("cwd") or (h or {}).get("cwd") or (s.cwd if s else ""), home)  # 移动过的对话以 chats.json 为准
        mtime = max(float((h or {}).get("mtime") or 0), s.updated if s else 0)
        active = bool(s and s.status in LIVE)
        unf = is_unfiled(cwd, home)
        if active or not hid:
            archived = False
        elif m.get("archived") or (h or {}).get("archived"):  # Spark 归档的，或 Codex 自己归档的
            archived = True
        else:
            archived = unf and now - max(mtime, m.get("at") or 0) > ARCHIVE_DAYS * 86400
        c = {"id": hid, "sid": s.id if s else None, "engine": engine, "account": aid,
             "title": m.get("title") or (s.title if s else "") or (h or {}).get("title") or "", "cwd": cwd or None,
             "mtime": mtime, "active": active, "status": s.status if s else None, "unfiled": unf, "archived": archived,
             "movable": engine != "antigravity" and bool(hid), "_acct": a}
        for k in ("reason", "merged_into", "merged_from", "thread", "joined", "context"):
            if m.get(k):
                c[k] = m[k]
        if (h or {}).get("archived"):
            c["native_archived"] = True
        if h and h.get("size") is not None:
            c["size"] = h["size"]
        return c

    for h in hist or []:
        if h.get("id") and h["id"] not in seen:
            seen.add(h["id"])
            rows.append(row(h["id"], by_nid.get(h["id"]), h))
    for s in live:  # 还没有历史记录（刚开始 / 超出列表长度）的会话
        if not s.native_id or s.native_id not in seen:
            seen.add(s.native_id)
            rows.append(row(s.native_id, s, None))
    rows.sort(key=lambda c: -c["mtime"])
    return rows


def public(c):
    return {k: v for k, v in c.items() if not k.startswith("_")}


# ---- 项目分组：同一个文件夹的不同写法（软链接）算一个项目；共享的项目再把所有同名项目并进来
_real = {}        # (机器, 路径) -> (真实路径, 时间)
REAL_TTL = 3600
REAL_PY = "import os,sys,json; print(json.dumps({p: os.path.realpath(p) for p in sys.argv[1:]}))"


def real_paths(target, paths):
    """路径 -> 解开软链接后的真实路径（一次 ssh 批量解析，缓存一小时；失败时按原样）。"""
    now = time.time()
    need = sorted({p for p in paths if p and p.startswith("/") and now - _real.get((target, p), ("", 0))[1] > REAL_TTL})
    if need:
        got = {}
        try:
            if target == "local":
                got = {p: os.path.realpath(p) for p in need}
            else:
                r = subprocess.run(ssh_base(target) + ["python3 -c " + shlex.quote(REAL_PY) + " " + " ".join(shlex.quote(p) for p in need)],
                                   capture_output=True, text=True, timeout=20)
                got = json.loads(r.stdout) if r.returncode == 0 else {}
        except Exception:
            got = {}
        for p in need:
            _real[(target, p)] = (got.get(p) or p, now if p in got else now - REAL_TTL + 300)  # 失败的 5 分钟后再试
    return {p: _real.get((target, p), (p, 0))[0] for p in paths}


def project_groups(target, home, reg, cwds):
    """返回 (路径 -> 代表路径, 代表路径 -> {members, name, named, shared, added, report})。
    规则：真实路径相同的是同一个项目；共享的项目把所有同名（不分大小写）的项目也并进来。
    代表路径：优先已登记且共享的、有名字的、已登记的路径。"""
    paths = {p for p in set(cwds) | set(reg) if p and not is_unfiled(p, home)}
    wts = {p: short_path((reg.get(p) or {}).get("worktree_of"), home) for p in paths if (reg.get(p) or {}).get("worktree_of")}
    paths |= set(wts.values())  # Spark 建的 worktree：并进它的仓库那一组
    real = real_paths(target, paths)
    parent = {p: p for p in paths}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a, b):
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[rb] = ra
    by_real = {}
    for p in sorted(paths):
        by_real.setdefault(real.get(p, p), []).append(p)
    for ps in by_real.values():
        for p in ps[1:]:
            union(ps[0], p)
    for w, r in wts.items():
        union(r, w)

    def info():
        g = {}
        for p in paths:
            g.setdefault(find(p), []).append(p)
        out = {}
        for ms in g.values():
            ms.sort(key=lambda p: (p in wts, not (reg.get(p) or {}).get("shared"), not (reg.get(p) or {}).get("name"), p not in reg, len(p), p))
            e = [reg.get(p) or {} for p in ms]
            name = next((x["name"] for x in e if x.get("name")), None)
            out[ms[0]] = {"members": ms, "name": name, "shared": any(x.get("shared") for x in e),
                          "added": any(x.get("added") for x in e), "report": any(x.get("report") for x in e)}
        return out
    g = info()
    shared_names = {v["name"].strip().lower() for v in g.values() if v["shared"] and v["name"]}
    if shared_names:
        firsts = {}
        for r, v in g.items():
            k = (v["name"] or "").strip().lower()
            if k in shared_names:
                if k in firsts:
                    union(firsts[k], r)
                else:
                    firsts[k] = r
        g = info()
    gmap = {p: r for r, v in g.items() for p in v["members"]}
    return gmap, g


def project_group_of(target, path, extra=()):
    """一个项目路径所在的组：(代表路径, 组信息, 路径 -> 代表路径)。"""
    home = target_home(target)
    reg = read_json(PROJ_FILE, {}).get(target) or {}
    gmap, g = project_groups(target, home, reg, [path, *extra])
    rep = gmap.get(path, path)
    return rep, g.get(rep) or {"members": [path], "name": None, "shared": False}, gmap


def is_shared(target, cwd):
    return bool(project_group_of(target, cwd)[1].get("shared"))


_side_cache = {}   # (机器, 引擎, 账户, 写操作代数) -> (时间, 结果)：多个页面同时轮询时只算一次
_side_gen = [0]    # 任何 POST 都加一，缓存立即失效
SIDE_TTL = 2.0


def sidebar(target, engine, acct, refresh=False):
    key = (target, engine, acct, _side_gen[0], tuple(sorted((s.id, s.status) for s in live_sessions())))
    hit = _side_cache.get(key)
    if hit and not refresh and time.time() - hit[0] < SIDE_TTL:
        return hit[1]
    out = _sidebar(target, engine, acct, refresh)
    if len(_side_cache) > 32:
        _side_cache.clear()
    _side_cache[key] = (time.time(), out)
    return out


def _sidebar(target, engine, acct, refresh=False):
    """侧栏：当前机器 + 当前助手的全部对话，分成项目（按文件夹）和未归档；归档的不在这里，只给个数。"""
    if engine not in ENGINES:
        raise ValueError("unknown engine")
    if target != "local":
        server(target)
    home = target_home(target)
    hist = [] if engine == "opencode" and target != "local" else history(target, engine, refresh, acct)
    meta = read_json(META_FILE, {}).get(target) or {}
    reg = read_json(PROJ_FILE, {}).get(target) or {}
    groups, unfiled = {}, []
    rows = chats_for(target, engine, acct, hist, home, meta, any_acct=True)
    if any(e.get("shared") for e in reg.values()):  # 有共享的项目：也取其他助手的对话（分组后只留共享项目里的）
        seen = {(c["engine"], c["id"]) for c in rows}
        for c in shared_rows(target, engine, acct, home, meta, None):
            if (c["engine"], c["id"]) not in seen:
                seen.add((c["engine"], c["id"]))
                rows.append({**c, "_ext": True})   # 其他助手 / 账户的：只在共享项目里出现
    gmap, ginfo = project_groups(target, home, reg, [c["cwd"] for c in rows if c["cwd"] and not c["unfiled"]])
    shared = {r for r, v in ginfo.items() if v["shared"]}
    for c in rows:
        gk = gmap.get(c["cwd"], c["cwd"])
        if c["archived"] or ((c.get("_ext") or c["engine"] != engine) and gk not in shared):
            continue
        (unfiled if c["unfiled"] else groups.setdefault(gk, [])).append(public(c))
    for r, v in ginfo.items():  # 手动添加、还没有对话的项目
        if v["added"]:
            groups.setdefault(r, [])
    projects = []
    for p, cs in groups.items():
        v = ginfo.get(p) or {"members": [p]}
        e = reg.get(p) or {}
        cs.sort(key=lambda c: -c["mtime"])
        if p in shared:
            cs = thread_rows(cs, engine)
        projects.append({"path": p, "name": v.get("name") or short_path(p, home), "named": bool(v.get("name")),
                         "added": bool(v.get("added")), "shared": p in shared, "report": bool(v.get("report")),
                         "aliases": [m for m in v["members"] if m != p],
                         "mtime": max([c["mtime"] for c in cs] + [e.get("added") or 0]), "chats": cs})
    projects.sort(key=lambda x: -x["mtime"])
    warm_archive(target)
    return {"target": target, "engine": engine, "account": acct_id(engine, target, acct), "home": home,
            "projects": projects, "unfiled": unfiled, "archived": archive_count(target, home, meta)}


def archive_scope(target):
    """这台机器上所有引擎 × 账户（归档不分助手）。"""
    hit = _acct_cache.get(target)
    try:
        accts = (hit[1] if hit else accounts(target))["accounts"]
        out = [(a["engine"], a["dir"]) for a in accts if a["engine"] in ACCT_ENGINES]
    except Exception:
        out = [(e, active_acct(e, target)) for e in ACCT_ENGINES]
    return out + ([("opencode", "")] if target == "local" else [])


def archive_list(target, refresh=False):
    if target != "local":
        server(target)
    home = target_home(target)
    meta = read_json(META_FILE, {}).get(target) or {}
    scope = archive_scope(target)
    res, errors = {}, []

    def one(ea):
        try:
            res[ea] = history(target, ea[0], refresh, ea[1])
        except Exception as e:
            errors.append({"engine": ea[0], "account": acct_id(ea[0], target, ea[1]), "error": str(e)[-200:]})
    ts = [threading.Thread(target=one, args=(ea,), daemon=True) for ea in scope]
    [t.start() for t in ts]
    [t.join(120) for t in ts]
    items = [c for ea in scope if ea in res for c in chats_for(target, ea[0], ea[1], res[ea], home, meta) if c["archived"]]
    items.sort(key=lambda c: -c["mtime"])
    return items, errors


_arc_n = {}


def archive_count(target, home, meta):
    """侧栏上的归档数：只用已缓存的历史，不等任何引擎（后台由 warm_archive 补齐）。历史列表没换、30 秒内直接用上次的数。"""
    sig = (_side_gen[0], tuple(sorted((k, id(v[1])) for k, v in list(_hist_cache.items()) if k[0] == target)))
    hit = _arc_n.get(target)
    if hit and hit[0] == sig and time.time() - hit[1] < 30:
        return hit[2]
    n = 0
    for (t, e, a), (_, hist) in list(_hist_cache.items()):
        if t == target:
            n += sum(1 for c in chats_for(target, e, a, hist, home, meta) if c["archived"])
    _arc_n[target] = (sig, time.time(), n)
    return n


_warm = {}


def warm_archive(target):
    """后台把这台机器所有引擎 / 账户的历史取一遍（每 5 分钟最多一次），归档数才准。"""
    if time.time() - _warm.get(target, 0) < 300:
        return
    _warm[target] = time.time()
    threading.Thread(target=lambda: archive_list(target), daemon=True).start()


def archive_set(body):
    target, engine = body.get("target") or "local", body.get("engine")
    hid = body.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    acct = acct_of(engine, target, body.get("account"))
    on = bool(body.get("archived"))
    s = next((x for x in live_sessions() if x.native_id == hid and x.target == target and x.engine == engine), None)
    if on and s and s.status in LIVE:
        raise ValueError("this conversation is running in Spark; close it first")
    key = chat_key(engine, acct_id(engine, target, acct), hid)
    m = (read_json(META_FILE, {}).get(target) or {}).get(key) or {}
    if not on and engine == "codex":  # Codex 自己也归档了（合并整理时，或在别处归档的）：一并恢复
        h = next((x for x in history(target, engine, False, acct) if x.get("id") == hid), None)
        if m.get("codex_archived") or (h or {}).get("archived"):
            CodexServer.get(target, acct).request("thread/unarchive", {"threadId": hid}, timeout=60)
            _hist_cache.pop((target, engine, acct), None)
    store_edit(META_FILE, target, key, {"archived": on, "at": time.time(),
                                        **({} if on else {"reason": None, "codex_archived": None})})
    return {"ok": True}


def archive_delete(body):
    """永久删除归档里的对话（只删对话记录，不碰文件夹和文件）。正在 Spark 里运行的跳过并说明原因。"""
    # 只删确认时列出的那些（助手 + 账户 + 对话 id 精确匹配）；不接受"全部"——列表可能在确认之后变了
    target = body.get("target") or "local"
    if body.get("all") and not body.get("items"):
        raise ValueError("list the chats to delete (this client is out of date; update it)")
    items, _ = archive_list(target)
    arch = {(c["engine"], c["account"], c["id"]): c for c in items}
    want = [(i.get("engine"), i.get("account"), i.get("id")) for i in body.get("items") or [] if isinstance(i, dict)]
    deleted, skipped = [], []
    for engine, aid, hid in want:
        c = arch.get((engine, aid, hid))
        if not c:
            skipped.append({"id": hid, "engine": engine, "account": aid, "reason": "not in the archive (restored or already deleted)"})
            continue
        s = next((x for x in live_sessions() if x.native_id == hid and x.target == target and x.engine == engine
                  and acct_id(engine, target, x.acct) == aid), None)
        if s and s.status in LIVE:
            skipped.append({"id": hid, "engine": engine, "account": aid, "reason": "open in Spark"})
            continue
        if s:  # 断开了的旧会话（服务重启后留下的）：先从 Spark 里关掉
            s.close()
            unregister(s)
            save_index()
        try:
            delete_history(target, engine, hid, c["_acct"])
        except Exception as e:
            skipped.append({"id": hid, "engine": engine, "account": aid, "reason": str(e)[-200:]})
            continue
        deleted.append({"id": hid, "engine": engine, "account": aid})
    return {"deleted": [d["id"] for d in deleted], "deleted_items": deleted, "skipped": skipped}


def chat_rename(body):
    """对话改名（空 = 恢复原标题）。存在 chats.json 里，所有客户端一致；在 Spark 里打开着的也同步改。"""
    target, engine = body.get("target") or "local", body.get("engine")
    hid = body.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    acct = acct_of(engine, target, body.get("account"))
    title = " ".join((body.get("title") or "").split())[:120]
    s = next((x for x in live_sessions() if x.native_id == hid and x.target == target and x.engine == engine), None)
    if s and title:
        s.rename(title)  # 也会写进 chats.json
    else:
        store_edit(META_FILE, target, chat_key(engine, acct_id(engine, target, acct), hid), {"title": title or None})
    return {"ok": True}


def project_edit(body, op):
    """项目：rename（name 为空 = 去掉自定名）/ add（先建一个还没有对话的项目）/ remove（只去掉登记，不动文件和对话）。"""
    target = body.get("target") or "local"
    if target != "local":
        server(target)
    home = target_home(target)
    path = norm_path(body.get("path"), home)
    if not re.fullmatch(r"/[\w./ +@-]{0,300}", path):
        raise ValueError("invalid folder")
    name = " ".join((body.get("name") or "").split())[:80]
    if op == "add":
        if is_unfiled(path, home):
            raise ValueError("this folder holds unfiled chats; pick a project folder")
        if body.get("create"):  # 新建项目时顺便建文件夹（已存在不报错）
            if target == "local":
                os.makedirs(path, exist_ok=True)
            else:
                r = subprocess.run(ssh_base(target) + ["mkdir -p -- " + shlex.quote(path)], capture_output=True, text=True, timeout=30)
                if r.returncode:
                    raise ValueError((r.stderr.strip() or "could not create the folder")[-200:])
        d = list_dirs(target, path)
        if not d.get("ok"):
            raise ValueError(d.get("error") or "folder not found")
        path = d["path"]
        store_edit(PROJ_FILE, target, path, {"added": time.time(), **({"name": name} if name else {})})
    elif op == "rename":  # 组里登记过的路径一起改名（软链接的另一种写法 / 共享的同名项目）
        reg = read_json(PROJ_FILE, {}).get(target) or {}
        _, g, _ = project_group_of(target, path)
        for p in {path, *[m for m in g["members"] if m in reg]}:
            store_edit(PROJ_FILE, target, p, {"name": name or None})
    elif op == "share":  # 所有助手共用这个项目里的对话（见 shared_rows / handoff）；同名项目自动并进来
        if body.get("shared"):
            store_edit(PROJ_FILE, target, path, {"shared": True})
        else:
            reg = read_json(PROJ_FILE, {}).get(target) or {}
            _, g, _ = project_group_of(target, path)
            for p in {path, *g["members"]}:
                if p in reg:
                    store_edit(PROJ_FILE, target, p, {"shared": None})
    else:
        with store_lock:
            d = read_json(PROJ_FILE, {})
            if (d.get(target) or {}).pop(path, None) is not None:
                if not d[target]:
                    d.pop(target)
                write_json(PROJ_FILE, d)
    return {"ok": True, "path": path}


def new_unfiled_dir(target):
    """不选文件夹的新对话：每个对话一个新目录 ~/.spark/chats/<时间>-<4 位十六进制>。"""
    name = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:4]
    rel = f"{UNFILED_REL}/{name}"
    if target == "local":
        os.makedirs(os.path.join(HOME, rel))
    else:
        r = subprocess.run(ssh_base(target) + [f"mkdir -p ~/{rel}"], capture_output=True, text=True, timeout=30)
        if r.returncode:
            raise RuntimeError(r.stderr.strip()[-200:] or "cannot create the chat folder")
    return "~/" + rel


def claude_model_list(ms):
    return [{"id": "" if m.get("value") == "default" else m.get("value"), "name": m.get("displayName") or m.get("value"),
             "description": m.get("description"), "resolved": m.get("resolvedModel"),
             "efforts": m.get("supportedEffortLevels") or [] if m.get("supportsEffort") else []} for m in ms]


def probe_claude_models(target, acct=""):
    """启动一次 claude（不发消息）读 initialize 返回的模型列表：名称带版本号，并随账号/版本变化。"""
    p = popen(tool_cmd(target, "claude", "~", ["-p", "--input-format", "stream-json", "--output-format", "stream-json",
                                               "--verbose", "--permission-prompt-tool", "stdio"], acct))
    try:
        p.stdin.write(json.dumps({"type": "control_request", "request_id": "models",
                                  "request": {"subtype": "initialize", "hooks": None}}) + "\n")
        p.stdin.flush()
        end = time.time() + 90
        for line in p.stdout:
            if time.time() > end:
                break
            if line.startswith("{") and '"control_response"' in line:
                ms = ((json.loads(line).get("response") or {}).get("response") or {}).get("models")
                if ms:
                    return claude_model_list(ms)
    finally:
        try:
            os.killpg(p.pid, 15)
        except OSError:
            pass
    return None


def models(target, engine, acct=""):
    if engine == "opencode":
        return oc_models() if target == "local" else []
    if engine == "antigravity":
        return agy_models(target, acct)
    if engine == "claude":
        if (target, acct) not in claude_models:
            claude_models[(target, acct)] = probe_claude_models(target, acct) or [
                {"id": "", "name": "Default"}, {"id": "opus", "name": "Opus"}, {"id": "sonnet", "name": "Sonnet"},
                {"id": "haiku", "name": "Haiku"}]
        return claude_models[(target, acct)]
    srv = CodexServer.get(target, acct)
    if srv.models is None:
        r = srv.request("model/list", {"limit": 50}, timeout=60)
        srv.models = [{"id": m["model"], "name": m.get("displayName") or m["model"], "default": m.get("isDefault"),
                       "efforts": [e.get("reasoningEffort") or e.get("effort") or e for e in m.get("supportedReasoningEfforts") or []],
                       "defaultEffort": m.get("defaultReasoningEffort"), "description": m.get("description")}
                      for m in r.get("data") or [] if not m.get("hidden")]
    return srv.models


def account(target, acct=""):
    srv = CodexServer.get(target, acct)
    return {"account": srv.account, "rateLimits": srv.rate_limits}


# ---------------------------------------------------------------- 跨助手共享、合并整理、移动对话
#
# 共享（Feature 2）：projects.json 里项目带 "shared": true 时，侧栏在这个项目下列出所有助手的对话；chats.json 里同一个
#   "thread" 的对话（不同助手接力同一个话题）在侧栏合成一行。切换助手 = handoff：目标助手已有这个话题的对话就补上
#   对方新增的轮次（synced_upto 记着每个成员已同步到第几轮），没有就新建一个，用来源对话的压缩摘要 + 最后几轮开头。
# 合并整理（Feature 1）：后台任务（STATE/jobs/<id>.json），逐个压缩 -> 按目标分组 -> 建合并后的对话 -> 写 CHATS.md
#   -> 原对话归档（reason=merged，不删除）。
# 移动（Feature 3）：/chats/move，各助手用官方方式改对话的工作目录（Claude 没有官方方式：搬记录文件、只改 cwd 字段）。

SYNC_MARK = "[Spark handoff]"   # 交接 / 同步时发给助手的消息以此开头；导出轮次时跳过（不会被同步回去）
SEED_MARK = "[Spark merge]"     # 合并整理新建对话的第一条消息
ENGINE_NAME = {"claude": "Claude Code", "codex": "Codex", "opencode": "opencode", "antigravity": "Antigravity"}
JOBS_DIR = os.path.join(STATE, "jobs")
CHUNK = 60000        # 导出的对话文字：每段最多这么多字符，长对话分段摘要再合并
MAX_CHUNKS = 8       # 超过就保留开头 1 段 + 最后 7 段
SUMMARY_SPEC = ("Write a compact but complete summary of this conversation in Markdown with these sections: "
                "## Goal (what the user wanted), ## Outcome (final conclusions and answers, stated completely), "
                "## Key steps (commands run, decisions and why, files and paths touched, important values), "
                "## Dead ends (what was tried and did not work), ## Open questions. "
                "Keep exact commands, paths, names and numbers. Do not invent anything.")


REQ_TITLE = "User requirements (highest priority — follow exactly; they override every other instruction below):"


def with_extra(spec, extra):
    """用户在合并整理里填的要求：放在说明的最前面，优先级最高。"""
    extra = (extra or "").strip()
    return (f"{REQ_TITLE}\n{extra}\n\n---\n\n" if extra else "") + spec


SHARED_WAIT = 1.5   # 共享项目：其他助手 / 账户的历史没缓存时最多等这么多秒（之后先用 Spark 里打开的，后台继续取）


def shared_rows(target, engine, acct, home, meta, shared):
    """共享项目里这台机器上其他助手和账户的对话（当前助手当前账户的已经在列表里），不管选了哪个助手列表都一样。"""
    scope = [ea for ea in archive_scope(target) if ea != (engine, acct) and not (ea[0] == "opencode" and target != "local")]
    res = {}
    for ea in scope:  # 已缓存的直接用；最近失败过的（没装 / 连不上）不等
        hit = _hist_cache.get((target, *ea))
        if hit:
            res[ea] = history(target, ea[0], False, ea[1])
    late = [ea for ea in scope if ea not in res and time.time() - _hist_fail.get((target, *ea), 0) > 60]

    def one(ea):
        try:
            res[ea] = history(target, ea[0], False, ea[1])
        except Exception:
            pass
    ts = [threading.Thread(target=one, args=(ea,), daemon=True) for ea in late]
    [t.start() for t in ts]
    end = time.time() + SHARED_WAIT
    for t in ts:
        t.join(max(0.0, end - time.time()))
    out = []
    for ea in scope:
        out += [c for c in chats_for(target, ea[0], ea[1], res.get(ea, []), home, meta) if shared is None or c["cwd"] in shared]
    return out


def thread_rows(chats, engine):
    """同一个 thread 的对话合成一行：标题 = 最近的成员，代表 = 当前助手的成员（没有就最近的），members 列出全部。"""
    by, out = {}, []
    for c in chats:
        tid = c.get("thread")
        if tid:
            if tid not in by:
                by[tid] = []
                out.append(("t", tid))
            by[tid].append(c)
        else:
            out.append(("c", c))
    rows = []
    for kind, x in out:
        if kind == "c":
            rows.append({**x, "engines": [x["engine"]]})
            continue
        ms = sorted(by[x], key=lambda c: -c["mtime"])
        rep = next((c for c in ms if c["engine"] == engine), ms[0])
        engs = []  # 图标的顺序：起点的助手在前，之后按加入的先后（后加入的叠在上面）
        for c in sorted(ms, key=lambda c: (c.get("joined") or 0, c["mtime"])):
            if c["engine"] not in engs:
                engs.append(c["engine"])
        rows.append({**rep, "title": ms[0]["title"] or rep["title"], "mtime": ms[0]["mtime"], "active": any(c["active"] for c in ms),
                     "status": next((c["status"] for c in ms if c["active"]), rep["status"]), "engines": engs,
                     "members": [{k: c.get(k) for k in ("engine", "account", "id", "sid", "title", "mtime", "active", "status", "movable")} for c in ms]})
    rows.sort(key=lambda c: -c["mtime"])
    return rows


# ---- 后台任务

class JobCancelled(Exception):
    pass


class Job:
    """长时间运行的任务（合并整理 / 交接）。状态随时写进 STATE/jobs/<id>.json，服务重启后可以接着做（各步可重复执行）。"""
    jobs = {}
    lock = threading.Lock()

    def __init__(self, kind, target, params, data=None, persist=True):
        self.data = data or {"id": uuid.uuid4().hex[:12], "kind": kind, "target": target, "params": params, "state": "running",
                             "stage": None, "steps": [], "chats": [], "goals": None, "result": None, "error": None,
                             "created": time.time(), "updated": time.time(), "log": []}
        self.id = self.data["id"]
        self.persist = persist   # 无感切换助手时的小任务（tsend）不写文件
        self.cancelled = False
        self.slock = threading.Lock()
        Job.jobs[self.id] = self

    def save(self):
        with self.slock:
            self.data["updated"] = time.time()
            if not self.persist:
                return
            for _ in range(20):  # 并行的步骤可能正在往里加字段：序列化失败就稍后重试
                try:
                    txt = json.dumps(self.data, indent=1)
                    break
                except RuntimeError:
                    time.sleep(0.02)
            else:
                return
            path = os.path.join(JOBS_DIR, self.id + ".json")
            os.makedirs(JOBS_DIR, exist_ok=True)
            tmp = f"{path}.{threading.get_ident()}.tmp"
            with open(tmp, "w") as f:
                f.write(txt)
            os.replace(tmp, path)

    def log(self, msg):
        self.data["log"] = (self.data["log"] + [{"t": time.time(), "msg": str(msg)[:400]}])[-60:]
        self.save()

    def step(self, key, status="running", detail=None):
        st = next((x for x in self.data["steps"] if x["key"] == key), None)
        if not st:
            st = {"key": key, "status": "pending"}
            self.data["steps"].append(st)
        st["status"] = status
        if detail is not None:
            st["detail"] = detail
        if status == "running":
            self.data["stage"] = key
            st.setdefault("at", time.time())
        self.save()

    def check(self):
        if self.cancelled:
            raise JobCancelled()

    def public(self):
        """给页面的任务状态：去掉摘要、笔记、正文和账户目录（这些只在服务器上用）。"""
        with self.slock:
            data = json.loads(json.dumps(self.data))
        d = {k: v for k, v in data.items() if k not in ("params", "synth")}
        heavy = ("summary", "acct", "agent", "human")
        d["chats"] = [{**{k: v for k, v in c.items() if k not in heavy + ("segments", "members")},
                       "members": [{k: v for k, v in m.items() if k != "acct"} for m in c.get("members") or []] or None,
                       "segments": [{k: v for k, v in x.items() if k not in heavy} for x in c.get("segments") or []] or None}
                      for c in data.get("chats") or []]
        d["goals"] = [{k: v for k, v in g.items() if k != "summary_markdown"} for g in data.get("goals") or []] or None
        d["supersede"] = [{k: v for k, v in x.items() if k != "acct"} for x in data.get("supersede") or []]
        pl = data.get("plan")
        d["plan"] = {"title": pl.get("title"), "parts": [{k: v for k, v in x.items() if k != "section"} for x in pl.get("parts") or []],
                     "topics": [{k: v for k, v in x.items() if k not in ("agent", "human")} for x in pl.get("topics") or []]} if pl else None
        pp = data.get("params") or {}
        d["params"] = {"path": pp.get("path"), "name": pp.get("name"), "cwd": pp.get("cwd"), "instructions": pp.get("instructions") or "",
                       "redo": bool(pp.get("redo")), "include": pp.get("include") or [], "mode": pp.get("mode") or "merge",
                       "count": pp.get("count") or {"mode": "auto"}, "source": pp.get("source") or "", "dest": pp.get("dest"),
                       **{k: {x: y for x, y in (pp.get(k) or {}).items() if x != "acct"} for k in ("worker", "src", "to") if pp.get(k)}}
        return d

    def run(self, fn):
        def go():
            try:
                self.data.update(state="running", error=None)
                self.save()
                fn(self)
                self.data["state"] = "done"
            except JobCancelled:
                self.data["state"] = "cancelled"
            except Exception as e:
                self.data.update(state="error", error=str(e)[-600:])
            self.save()
        threading.Thread(target=go, daemon=True).start()
        return self


def jobs_restore():
    """服务重启后：没做完的任务标成 interrupted（可在界面里继续）。"""
    for f in glob.glob(os.path.join(JOBS_DIR, "*.json")):
        d = read_json(f, None)
        if not d or not d.get("id"):
            continue
        if d.get("kind") == "tsend":
            continue
        if d.get("state") in ("running", "cancelling"):
            d["state"] = "interrupted"
        j = Job(d.get("kind"), d.get("target"), d.get("params"), data=d)
        if d.get("state") == "interrupted":
            j.save()


def job_get(jid):
    j = Job.jobs.get(jid or "")
    if not j:
        raise ValueError("no such job")
    return j


# ---- 一次性运行（不留记录的临时对话）

def _strip_spark(out):
    return "\n".join(l for l in (out or "").splitlines() if not l.startswith('{"type":"spark_')).strip()


def llm_once(target, engine, acct, cwd, model, prompt, timeout=900):
    """用某个助手回答一个问题，不留对话记录（不用工具）。Claude：-p --no-session-persistence；Codex：ephemeral 线程；
    opencode：临时会话的 /generate（随后删除）；Antigravity：临时会话（随后清掉）。"""
    cwd = cwd or "~"
    if engine == "claude":
        args = ["-p", "--no-session-persistence", "--tools", "", "--output-format", "text", *(["--model", model] if model else [])]
        r = subprocess.run(tool_cmd(target, "claude", cwd, args, acct), input=prompt, capture_output=True, text=True, errors="replace",
                           timeout=timeout, env={**os.environ, "PATH": LOCAL_PATH, "TERM": "dumb"})
        out = _strip_spark(r.stdout)
        if r.returncode or not out:
            raise RuntimeError((r.stderr or r.stdout).strip()[-400:] or f"claude exited {r.returncode}")
        return out
    if engine == "codex":
        srv = CodexServer.get(target, acct)
        home = acct_target_home(target) or HOME
        c = home + cwd[1:] if cwd.startswith("~") else cwd
        th = srv.request("thread/start", {"cwd": c, "ephemeral": True, "approvalPolicy": "never", "sandbox": "read-only",
                                          **({"model": model} if model else {})}, timeout=90)
        tid = (th.get("thread") or {}).get("id")
        return _codex_turn(srv, tid, prompt, timeout)
    if engine == "opencode":
        body = {"title": "Spark scratch", "location": {"directory": HOME + cwd[1:] if cwd.startswith("~") else cwd}}
        ref = oc_model_ref(model)
        if ref:
            body["model"] = ref
        sid = (oc_req("POST", "/api/session", body).get("data") or {}).get("id")
        try:
            r = oc_req("POST", f"/api/session/{sid}/generate", {"prompt": prompt}, timeout=timeout)
            d = r.get("data", r)
            return (d.get("text") if isinstance(d, dict) else str(d)) or ""
        finally:
            try:
                oc_req("DELETE", f"/api/session/{sid}")
            except Exception:
                pass
    if engine == "antigravity":
        c = AcpConn(target, cwd, acct)
        sid = None
        try:
            parts = []
            c.on_notify = lambda m: parts.append(((m.get("params") or {}).get("update") or {}))
            r = c.request("session/new", {"cwd": (acct_target_home(target) or HOME) + cwd[1:] if cwd.startswith("~") else cwd,
                                          "mcpServers": []}, timeout=180)
            sid = r.get("sessionId")
            o = acp_options(r)
            if model and o.get("modelOption"):
                try:
                    c.request("session/set_config_option", {"sessionId": sid, "configId": o["modelOption"], "value": model}, timeout=30)
                except Exception:
                    pass
            if any(m["id"] == "plan" for m in o["modes"]):
                c.request("session/set_mode", {"sessionId": sid, "modeId": "plan"}, timeout=30)
            parts.clear()
            c.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": prompt}]}, timeout=timeout)
            return "".join(((u.get("content") or {}).get("text") or "") for u in parts if u.get("sessionUpdate") == "agent_message_chunk").strip()
        finally:
            c.close()
            if sid:
                try:
                    acct_cli(target, "antigravity", acct, ["conversations", "clean", "--yes", sid])
                except Exception:
                    pass
    raise ValueError("unknown engine")


def _codex_turn(srv, tid, prompt, timeout=900):
    if not tid:
        raise RuntimeError("codex could not start a thread")
    sink = _BtwSink()
    srv.threads[tid] = sink
    try:
        srv.request("turn/start", {"threadId": tid, "input": [{"type": "text", "text": prompt, "text_elements": []}],
                                   "approvalPolicy": "never", "sandboxPolicy": {"type": "readOnly", "networkAccess": False}}, timeout=90)
        if not sink.done.wait(timeout):
            raise RuntimeError("codex did not answer in time")
    finally:
        srv.threads.pop(tid, None)
        try:
            srv.request("thread/unsubscribe", {"threadId": tid}, timeout=10)
        except Exception:
            pass
    if sink.error and not (sink.final or sink.text):
        raise RuntimeError(sink.error)
    return (sink.final or sink.text).strip()


# ---- 导出对话（轮次）

def _clip_text(t, n):
    t = (t or "").strip()
    return t if len(t) <= n else t[:n * 2 // 3] + f"\n… [{len(t) - n:,} chars omitted] …\n" + t[-n // 3:]


def _turns_add(turns, role, text, ts=None):
    """tk 与 a 一一对应：这一项是不是工具调用的摘要；ts：用户消息的时间（有的话）。"""
    text = (text or "").strip()
    if not text:
        return
    if role == "user" or not turns:
        t = {"u": text if role == "user" else "", "a": [] if role == "user" else [text], "tk": [] if role == "user" else [role == "tool"]}
        if ts:
            t["ts"] = ts
        turns.append(t)
    else:
        turns[-1]["a"].append(text)
        turns[-1].setdefault("tk", []).append(role == "tool")


def _claude_turns(lines):
    turns = []
    for d in lines:
        msg, ty = d.get("message") or {}, d.get("type")
        c = msg.get("content")
        if ty == "user":
            ts = ts_parse(d["timestamp"]) if d.get("timestamp") else None
            if isinstance(c, str):
                _turns_add(turns, "user", c, ts)
                continue
            for b in c or []:
                if not isinstance(b, dict):
                    continue
                if b.get("type") == "text":
                    _turns_add(turns, "user", b.get("text"), ts)
                elif b.get("type") == "tool_result":
                    rc = b.get("content")
                    rt = rc if isinstance(rc, str) else " ".join(x.get("text", "") for x in rc or [] if isinstance(x, dict))
                    _turns_add(turns, "tool", "[result] " + _clip_text(rt, 600))
        elif ty == "assistant":
            for b in c or []:
                if not isinstance(b, dict):
                    continue
                if b.get("type") == "text":
                    _turns_add(turns, "assistant", b.get("text"))
                elif b.get("type") == "tool_use":
                    i = b.get("input") or {}
                    arg = i.get("command") or i.get("file_path") or i.get("pattern") or i.get("url") or i.get("description") or json.dumps(i)[:200]
                    _turns_add(turns, "tool", f"[{b.get('name')}] {_clip_text(str(arg), 400)}")
    return turns


def _codex_turns(th):
    turns = []
    for t in th.get("turns") or []:
        for it in t.get("items") or []:
            ty = it.get("type")
            if ty == "userMessage":
                _turns_add(turns, "user", " ".join(x.get("text", "") for x in it.get("content") or [] if isinstance(x, dict)))
            elif ty == "agentMessage":
                _turns_add(turns, "assistant", it.get("text"))
            elif ty == "commandExecution":
                _turns_add(turns, "tool", f"[shell] {it.get('command')}\n{_clip_text(it.get('aggregatedOutput') or '', 600)}")
            elif ty == "fileChange":
                _turns_add(turns, "tool", "[edit] " + ", ".join(str(c.get("path")) for c in it.get("changes") or [] if isinstance(c, dict)))
    return turns


def _oc_turns(msgs):
    turns = []
    for m in msgs:
        if m.get("type") == "user":
            _turns_add(turns, "user", m.get("text"))
        elif m.get("type") == "assistant":
            for p in m.get("content") or []:
                if p.get("type") == "text":
                    _turns_add(turns, "assistant", p.get("text"))
                elif p.get("type") == "tool":
                    _turns_add(turns, "tool", f"[{p.get('name') or p.get('tool')}] {_clip_text(json.dumps(p.get('input') or p.get('state') or {})[:400], 400)}")
        elif m.get("type") == "compaction" and m.get("summary"):
            _turns_add(turns, "assistant", "[earlier conversation, compacted]\n" + m["summary"])
    return turns


def _acp_turns(updates):
    turns, last = [], None
    for u in updates:
        k = u.get("sessionUpdate")
        txt = (u.get("content") or {}).get("text") if isinstance(u.get("content"), dict) else None
        if k == "user_message_chunk":
            if last == "user" and turns:
                turns[-1]["u"] += txt or ""
            else:
                _turns_add(turns, "user", txt or " ")
            last = "user"
        elif k == "agent_message_chunk":
            if last == "agent" and turns and turns[-1]["a"]:
                turns[-1]["a"][-1] += txt or ""
            else:
                _turns_add(turns, "assistant", txt or " ")
            last = "agent"
        elif k == "tool_call":
            _turns_add(turns, "tool", f"[{u.get('kind') or 'tool'}] {u.get('title') or ''}")
            last = "tool"
    return turns


def export_turns(target, engine, acct, hid, skip_sync=False):
    """一个对话的轮次 [{u: 用户消息, a: [助手文字 / 工具摘要…]}]。skip_sync：去掉交接时发的同步消息那一轮。"""
    if engine == "claude":
        lines = []
        for line in run_hist(target, "read", hid, acct=acct, timeout=180).splitlines():
            try:
                lines.append(json.loads(line))
            except ValueError:
                pass
        turns = _claude_turns(lines)
    elif engine == "codex":
        r = CodexServer.get(target, acct).request("thread/read", {"threadId": hid, "includeTurns": True}, timeout=180)
        turns = _codex_turns(r.get("thread") or {})
    elif engine == "opencode":
        msgs, cursor = [], None
        for _ in range(60):
            q = f"?cursor={urllib.parse.quote(cursor)}" if cursor else "?order=asc&limit=200"
            r = oc_req("GET", f"/api/session/{hid}/message{q}", timeout=60)
            msgs += r.get("data") or []
            cursor = (r.get("cursor") or {}).get("next")
            if not cursor or not r.get("data"):
                break
        turns = _oc_turns(msgs)
    else:
        ups = []
        c = AcpConn(target, "~", acct, on_notify=lambda m: ups.append(((m.get("params") or {}).get("update") or {})))
        try:
            c.request("session/load", {"sessionId": hid, "cwd": (acct_target_home(target) or HOME), "mcpServers": []}, timeout=300)
            try:
                c.request("session/close", {"sessionId": hid}, timeout=10)
            except Exception:
                pass
        finally:
            c.close()
        turns = _acp_turns(ups)
    if skip_sync:  # 交接消息那一轮去掉；带着用户原话的（无感切换时发的）只留用户的原话
        out = []
        for t in turns:
            is_s, _, user = split_sync(t["u"])
            if not is_s:
                out.append(t)
            elif user:
                out.append({**t, "u": user})
        turns = out
    return turns


_turns_cache = {}  # (机器, 引擎, 账户目录, 对话 id) -> (修改时间, 轮次)：共享话题每次打开都要导出所有成员，没变的不再导出


def chat_stamp(target, engine, acct, hid):
    """对话的最后修改时间（Spark 里打开着的用会话的更新时间，否则用已缓存的历史列表）；不知道返回 None（不用缓存）。"""
    s = next((x for x in live_sessions() if x.native_id == hid and x.engine == engine and x.target == target), None)
    if s:
        return ("live", s.updated, len(s.events))
    hit = _hist_cache.get((target, engine, acct))
    h = next((x for x in hit[1] if x.get("id") == hid), None) if hit else None
    return ("hist", h.get("mtime"), h.get("size")) if h and h.get("mtime") else None


def export_turns_cached(target, engine, acct, hid):
    key, st = (target, engine, acct, hid), chat_stamp(target, engine, acct, hid)
    hit = _turns_cache.get(key)
    if st and hit and hit[0] == st:
        return hit[1]
    turns = export_turns(target, engine, acct, hid)
    if st:
        _turns_cache[key] = (st, turns)
        while len(_turns_cache) > 64:
            _turns_cache.pop(next(iter(_turns_cache)))
    return turns


def render_turns(turns, per_turn=6000):
    """轮次 -> 文字（共享话题合在一起的轮次标出是哪个助手回答的）。"""
    out = []
    for i, t in enumerate(turns):
        if t["u"]:
            out.append(f"### User\n{_clip_text(t['u'], per_turn)}")
        if t["a"]:
            who = f" ({ENGINE_NAME.get(t['who'], t['who'])})" if t.get("who") else ""
            out.append(f"### Assistant{who}\n{_clip_text(chr(10).join(t['a']), per_turn)}")
    return "\n\n".join(out)


def chunk_text(text, size=CHUNK, max_chunks=MAX_CHUNKS):
    """按段落切成不超过 size 的块；太多就保留第一块和最后几块（中间说明省略）。"""
    parts, cur = [], ""
    for para in text.split("\n\n"):
        while len(para) > size:
            if cur:
                parts.append(cur)
                cur = ""
            parts.append(para[:size])
            para = para[size:]
        if len(cur) + len(para) + 2 > size and cur:
            parts.append(cur)
            cur = ""
        cur = cur + "\n\n" + para if cur else para
    if cur:
        parts.append(cur)
    if len(parts) > max_chunks:
        skipped = len(parts) - max_chunks
        parts = parts[:1] + [f"[… {skipped} middle part(s) of this long conversation omitted …]\n\n" + parts[-(max_chunks - 1)]] + parts[-(max_chunks - 2):]
    return parts


# ---- 摘要：同一个助手优先用官方的 fork + 压缩，否则导出文字让工作助手摘要

def official_summary(target, engine, acct, hid, cwd, model=None, spec=SUMMARY_SPEC):
    """在分叉出来的副本上做官方压缩并读出摘要，原对话不变；副本随后删除。返回 (摘要, 方式)。"""
    if engine == "claude":
        args = ["-p", "--resume", hid, "--fork-session", "--output-format", "json", *(["--model", model] if model else []),
                "/compact " + spec]
        r = subprocess.run(tool_cmd(target, "claude", cwd or "~", args, acct), input="", capture_output=True, text=True, errors="replace",
                           timeout=900, env={**os.environ, "PATH": LOCAL_PATH, "TERM": "dumb"})
        fork = None
        for line in r.stdout.splitlines():
            if line.startswith("{") and '"session_id"' in line:
                try:
                    fork = json.loads(line).get("session_id") or fork
                except ValueError:
                    pass
        if not fork or fork == hid:
            raise RuntimeError((r.stderr or r.stdout).strip()[-300:] or "claude could not fork the chat")
        try:
            summ = hist_json(target, "compact-summary", fork, acct=acct).get("summary")
        finally:
            run_hist(target, "delete", fork, acct=acct)  # 分叉出来的副本不留
        if not summ:
            raise RuntimeError("the compacted fork has no summary")
        return re.sub(r"(?s)<system-reminder>.*?</system-reminder>\s*", "", summ).strip(), "claude: fork + /compact"
    if engine == "codex":
        srv = CodexServer.get(target, acct)
        f = srv.request("thread/fork", {"threadId": hid, "ephemeral": True, "excludeTurns": True, "approvalPolicy": "never",
                                        "sandbox": "read-only", **({"model": model} if model else {})}, timeout=90)
        fid = (f.get("thread") or {}).get("id")
        if not fid:
            raise RuntimeError("codex could not fork the chat")
        sink = _BtwSink()
        srv.threads[fid] = sink
        try:  # Codex 的压缩结果是加密的（远程压缩），读不出文字：压缩后在副本上再请它写摘要
            srv.request("thread/compact/start", {"threadId": fid}, timeout=60)
            sink.done.wait(600)
        finally:
            srv.threads.pop(fid, None)
        return _codex_turn(srv, fid, spec + "\n\nSummarize the whole conversation so far. Do not run tools.", 900), \
            "codex: ephemeral thread/fork + thread/compact/start + summary turn"
    if engine == "opencode":
        f = (oc_req("POST", f"/api/session/{hid}/fork", {}).get("data") or {}).get("id")
        if not f:
            raise RuntimeError("opencode could not fork the chat")
        try:
            oc_req("POST", f"/api/session/{f}/compact", {})
            end = time.time() + 900
            while time.time() < end:
                time.sleep(2)
                msgs = oc_req("GET", f"/api/session/{f}/message?order=desc&limit=50", timeout=60).get("data") or []
                c = next((m for m in msgs if m.get("type") == "compaction"), None)
                if c and c.get("status") == "completed" and c.get("summary"):
                    return c["summary"].strip(), "opencode: fork + compact"
                if c and c.get("status") in ("failed", "error"):
                    raise RuntimeError("opencode compaction failed")
            raise RuntimeError("opencode compaction timed out")
        finally:
            try:
                oc_req("POST", f"/api/session/{f}/interrupt", {})
            except Exception:
                pass
            try:
                oc_req("DELETE", f"/api/session/{f}")
            except Exception:
                pass
    if engine == "antigravity":  # ACP 的 /compact 不返回摘要文字：在分叉副本上请它写摘要（同 /btw）
        c = AcpConn(target, cwd or "~", acct)
        sid = None
        try:
            parts = []
            c.on_notify = lambda m: parts.append(((m.get("params") or {}).get("update") or {}))
            home = acct_target_home(target) or HOME
            r = c.request("session/fork", {"sessionId": hid, "cwd": home + cwd[1:] if (cwd or "~").startswith("~") else cwd,
                                           "mcpServers": []}, timeout=180)
            sid = r.get("sessionId")
            o = acp_options(r)
            if any(m["id"] == "plan" for m in o["modes"]):
                c.request("session/set_mode", {"sessionId": sid, "modeId": "plan"}, timeout=30)
            parts.clear()
            c.request("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": spec + "\n\nDo not run tools."}]}, timeout=900)
            txt = "".join(((u.get("content") or {}).get("text") or "") for u in parts if u.get("sessionUpdate") == "agent_message_chunk").strip()
            if not txt or "quota" in txt.lower()[:200]:
                raise RuntimeError(txt[:200] or "no summary")
            return txt, "antigravity: session/fork + summary prompt"
        finally:
            c.close()
            if sid:
                try:
                    acct_cli(target, "antigravity", acct, ["conversations", "clean", "--yes", sid])
                except Exception:
                    pass
    raise ValueError("unknown engine")


def text_summary(target, worker, turns, title, cwd, check=lambda: None, spec=SUMMARY_SPEC):
    """导出的文字交给工作助手摘要；长对话分段摘要后再合并。"""
    text = render_turns(turns)
    if not text.strip():
        return "(empty conversation)"
    parts = chunk_text(text)
    sums = []
    for i, part in enumerate(parts):
        check()
        head = f"Conversation title: {title}\n" + (f"(part {i + 1} of {len(parts)})\n" if len(parts) > 1 else "")
        sums.append(llm_once(target, worker["engine"], worker["acct"], cwd, worker.get("model"),
                             f"{spec}\nAnswer with the summary only.\n\n{head}\n<transcript>\n{part}\n</transcript>"))
    if len(sums) == 1:
        return sums[0]
    check()
    return llm_once(target, worker["engine"], worker["acct"], cwd, worker.get("model"),
                    f"These are summaries of consecutive parts of one long conversation titled {title!r}. Combine them into one summary. "
                    f"{spec}\nAnswer with the summary only.\n\n" + "\n\n---\n\n".join(sums))


# ---- 拆分合并（Split & Merge）：逐个压缩（官方方式优先）-> 每个对话按话题拆成段落（轮次范围）-> 筛掉与项目无关的段落
#      -> 每个段落提取两份笔记（给助手的细节 / 给人看的论文式内容）-> 按话题聚类（数量可控）-> 自检（对照用户要求和数量，必要时修正）
#      -> 每个话题写两份：助手上下文（项目里的 .spark/context/<名字>.md + 新对话里隐藏的开场消息）和报告章节（新对话里可见的文档卡片）
#      -> 每个话题建一个对话 -> PROJECT_REPORT.md / CHATS.md -> 原对话归档（可恢复）。单个对话的"拆分"走同一条流水线（不跨对话、不写报告）。

REPORT_TAG = "<!-- spark-report"
REPORT_FILE = "PROJECT_REPORT.md"
CONTEXT_DIR = ".spark/context"
PROMPT_BUDGET = 110000   # 每次请工作助手时放进去的材料最多这么多字符（多的分批）
SEED_MAX = 60000         # 新对话开场消息里的助手上下文最多这么多字符（完整的在文件里）
POOL = 3                 # 同时进行的压缩 / 拆分 / 提取请求数
MAX_TOPICS = 20
HUMAN_OPEN, HUMAN_CLOSE = "<!-- spark:human -->", "<!-- /spark:human -->"
AGENT_OPEN, AGENT_CLOSE = "<!-- spark:agent", "<!-- /spark:agent -->"
NOTES_AGENT, NOTES_HUMAN = "=== AGENT NOTES ===", "=== REPORT NOTES ==="
LANG_NAME = {"zh": "Simplified Chinese (简体中文)", "en": "English"}
CATEGORIES = ("method", "experiment", "data", "analysis", "writing", "environment", "deployment", "tooling", "cleanup", "qa", "other")
TOPIC_KINDS = ("method", "experiments", "data", "analysis", "other")
MERGE_SPEC = ("Write a complete, detailed summary of this conversation in Markdown, organised by TOPIC in the order the topics came up "
              "(### per topic). For every topic give both (a) the reasoning: the problem and motivation, approaches considered, the design "
              "that was settled and why (equations in LaTeX), results with exact numbers and what they mean; and (b) the technical record: "
              "exact file paths, scripts and commands, parameters and hyper-parameters with values, data locations, run / experiment IDs. "
              "End with ## Dead ends and ## Open questions. Keep exact names and numbers. Do not invent anything.")
HEADS = {
    "en": {"intro": "Introduction", "conclusion": "Conclusion", "future": "Open questions and next steps", "abstract": "Abstract",
           "appendix": "Appendix: chat index", "topics": "Topic chats", "originals": "Original chats", "excluded": "Left out (not about the project)",
           "topic": "Topic", "chat": "Chat", "agent": "Agent", "date": "Date", "reason": "Reason", "in": "Merged into", "n": "Parts",
           "context": "Agent context", "part": "Part",
           "meta": "{date} · {n} chat(s) merged into {t} topic(s) · {x} part(s) left out · generated by Spark Agents", "other_topic": "Other project work", "left": "left out",
           "none": "_None recorded._", "failed": "could not be read",
           "note": "Numbers come from the chats. Anything marked uncertain should be checked in the original chats (restorable from the Archive). "
                   "The detailed working context of each topic (paths, commands, parameters) is in .spark/context/."},
    "zh": {"intro": "引言", "conclusion": "结论", "future": "开放问题与下一步", "abstract": "摘要",
           "appendix": "附录：对话索引", "topics": "话题对话", "originals": "原对话", "excluded": "未纳入（与项目无关）",
           "topic": "话题", "chat": "对话", "agent": "助手", "date": "日期", "reason": "原因", "in": "归入", "n": "段落数",
           "context": "助手上下文", "part": "段落",
           "meta": "{date} · {n} 个对话合并为 {t} 个话题 · {x} 个段落未纳入 · 由 Spark Agents 生成", "other_topic": "其他项目工作", "left": "未纳入",
           "none": "_没有记录。_", "failed": "无法读取",
           "note": "数字来自原对话；标为不确定的内容请以原对话为准（可从归档恢复）。每个话题的详细工作上下文（路径、命令、参数）在 .spark/context/ 里。"},
}


def req_block(extra):
    """用户在合并整理里写的要求：放在每个提示的最前面，优先级最高。"""
    extra = (extra or "").strip()
    return f"{REQ_TITLE}\n{extra}\n\n---\n\n" if extra else ""

def dominant_lang(texts):
    """对话主要用的语言：中文字符明显多就是 zh，否则 en。"""
    cjk = sum(len(re.findall(r"[㐀-鿿]", t or "")) for t in texts)
    words = sum(len(re.findall(r"[A-Za-z]{2,}", t or "")) for t in texts)
    return "zh" if cjk > words * 0.5 else "en"

def pack(items, budget=PROMPT_BUDGET, cap=None, floor=1500):
    """按字数预算把对话分批：每个最多 cap 个字符（默认 预算/个数，不少于 floor）。返回 [[(对话, 字数)]]。"""
    if not items:
        return []
    per = cap or max(floor, budget // len(items))
    batches, cur, size = [], [], 0
    for it in items:
        n = min(len(it["summary"] or ""), per)
        if cur and size + n + 300 > budget:
            batches.append(cur)
            cur, size = [], 0
        cur.append((it, n))
        size += n + 300
    if cur:
        batches.append(cur)
    return batches

def strip_fence(t):
    """回答整个包在 ```markdown … ``` 里时去掉外层。"""
    m = re.fullmatch(r"\s*```(?:markdown|md)?\s*\n(.*)\n```\s*", t or "", re.S)
    return (m.group(1) if m else t or "").strip()

def ask_json(target, worker, cwd, prompt, validate, check, what):
    """请工作助手回答 JSON 并检查；坏的重试一次。"""
    err = None
    for _ in range(2):
        check()
        reply = llm_once(target, worker["engine"], worker["acct"], cwd, worker.get("model"),
                         prompt if not err else prompt + f"\n\nYour previous answer was invalid ({err}). Answer with the JSON object only.")
        try:
            return validate(parse_json_reply(reply))
        except (ValueError, TypeError) as e:
            err = str(e)[:200]
    raise ValueError(f"the agent did not return valid JSON for {what} ({err})")

def parse_json_reply(text):
    """从模型回答里取出 JSON 对象（容忍代码块包裹和前后多余文字）。"""
    t = (text or "").strip()
    m = re.search(r"```(?:json)?\s*(\{.*\})\s*```", t, re.S)
    if m:
        t = m.group(1)
    a, b = t.find("{"), t.rfind("}")
    if a < 0 or b <= a:
        raise ValueError("no JSON object in the reply")
    return json.loads(t[a:b + 1])

def _bool(v):
    if isinstance(v, bool):
        return v
    s = str(v).strip().lower()
    if s in ("true", "yes", "1", "relevant"):
        return True
    if s in ("false", "no", "0", "unrelated", "irrelevant"):
        return False
    raise ValueError("relevant must be true or false")

def md_cell(s):
    return " ".join(str(s or "").split()).replace("|", "\\|")

def shift_headings(md, by):
    """代码块之外的标题降 by 级（最多 ######）。"""
    out, fence = [], None
    for line in (md or "").splitlines():
        m = re.match(r"\s*(```+|~~~+)", line)
        if fence:
            out.append(line)
            if m and line.strip().startswith(fence):
                fence = None
            continue
        if m:
            fence = m.group(1)
            out.append(line)
            continue
        h = re.match(r"(#{1,6})(\s+.*)$", line)
        out.append("#" * min(6, len(h.group(1)) + by) + h.group(2) if h else line)
    return "\n".join(out)

def drop_heading(md):
    return re.sub(r"^\s*#{1,6}\s+[^\n]*\n?", "", md or "", count=1).strip()

def chat_link(engine, hid, title):
    return f"[{md_cell(title) or hid}](/agents/#c={engine}:{hid})"

def _bullets(items):
    return ["- " + x.replace("\n", "\n  ") for x in items]



def _one_line(s, n):
    s = " ".join(str(s or "").split())
    return s if len(s) <= n else s[:max(1, n - 1)] + "…"


def lang_name(lang):
    return LANG_NAME.get(lang, "English")


# -- 数量要求（自动 / 范围 / 精确）

def count_spec(raw):
    """请求里的数量要求 -> {"mode": "auto"} / {"mode": "range", "min", "max"} / {"mode": "exact", "n"}。"""
    raw = raw if isinstance(raw, dict) else {}
    m = raw.get("mode") or "auto"
    try:
        if m == "auto":
            return {"mode": "auto"}
        if m == "exact":
            n = int(raw.get("n"))
            if 1 <= n <= MAX_TOPICS:
                return {"mode": "exact", "n": n}
        elif m == "range":
            lo, hi = int(raw.get("min")), int(raw.get("max"))
            if 1 <= lo <= hi <= MAX_TOPICS:
                return {"mode": "range", "min": lo, "max": hi}
    except (TypeError, ValueError):
        pass
    raise ValueError(f"the number of chats must be Auto, a range or an exact number between 1 and {MAX_TOPICS}")


def count_bounds(spec, n_items):
    """-> (最少, 最多)：用户的要求，但不能多于段落数（一个段落不会再分）。"""
    if spec["mode"] == "exact":
        lo = hi = spec["n"]
    elif spec["mode"] == "range":
        lo, hi = spec["min"], spec["max"]
    else:
        lo, hi = 1, MAX_TOPICS
    hi = max(1, min(hi, n_items))
    return max(1, min(lo, hi)), hi


def count_text(spec, n_items):
    lo, hi = count_bounds(spec, n_items)
    if spec["mode"] == "auto":
        return f"Choose the number of topics yourself (at most {hi}): one per genuinely distinct topic, and no more."
    if lo == hi:
        return f"Produce EXACTLY {lo} topic{'s' if lo != 1 else ''}. This is a hard requirement from the user."
    return f"Produce between {lo} and {hi} topics (inclusive). This is a hard requirement from the user."


def count_label(spec):
    if spec["mode"] == "exact":
        return str(spec["n"])
    if spec["mode"] == "range":
        return f"{spec['min']}–{spec['max']}"
    return "auto"


# -- 第 2 步：按话题拆分（轮次范围）

def turn_outline(turns, budget=50000):
    """编号的轮次提纲：每轮用户消息的开头 + 助手最后一段文字的开头 + 工具调用数；轮次多时每轮更短。"""
    per = max(160, min(1200, budget // max(1, len(turns))))
    out = []
    for i, t in enumerate(turns, 1):
        tk = t.get("tk") or []
        texts = [x for j, x in enumerate(t.get("a") or []) if not (j < len(tk) and tk[j])]
        tools = sum(1 for x in tk if x)
        who = f" ({ENGINE_NAME.get(t['who'], t['who'])})" if t.get("who") else ""
        out.append(f"[{i}] User: {_one_line(t.get('u'), per * 2 // 3)}\n    Assistant{who}{f' [{tools} tool calls]' if tools else ''}: "
                   f"{_one_line(texts[-1] if texts else '', per // 3)}")
    return "\n".join(out)


SPLIT_PROMPT = """{req}You are splitting one chat of the project "{project}" into TOPIC SEGMENTS. A segment is a run of consecutive turns about one topic (one method component, one line of experiments, one dataset, one analysis, one bug, one piece of writing, one environment or tooling chore, …).
- Split only where the topic really changes; a short chat about one thing is ONE segment. Small talk and acknowledgements belong to the neighbouring segment.
- The segments are consecutive turn ranges that together cover turns 1 to {n} exactly once, in order.
- If a topic comes back later in the chat, give the later segment the same title (segments with the same topic are joined later).{limit}
Answer with STRICT JSON only (no prose, no code fence), exactly this shape:
{{"segments": [{{"title": "short topic title", "turns": [1, 7], "summary": "3-6 sentences: what was worked on, what was decided and why, results with exact numbers"}}]}}
Write titles and summaries in {lang} unless the user requirements say otherwise.

Chat title: {title}
Agent: {agents}

<summary of the whole chat>
{summary}
</summary>

<turns>
{outline}
</turns>"""


def split_prompt(chat, turns, project, extra="", lang="en", limit=""):
    return SPLIT_PROMPT.format(req=req_block(extra), project=project, n=len(turns), limit=limit, lang=lang_name(lang),
                               title=chat.get("title") or "", agents=" + ".join(ENGINE_NAME.get(e, e) for e in chat_engines(chat)),
                               summary=_clip_text(chat.get("summary") or "", 12000), outline=turn_outline(turns))


def chat_engines(c):
    out = []
    for e in [m["engine"] for m in c.get("members") or []] or [c["engine"]]:
        if e not in out:
            out.append(e)
    return out


def normalize_segments(raw, n):
    """助手给的段落 -> 按顺序、连续、不重叠、正好覆盖第 1..n 轮的段落（空隙并进前一段，重叠的从后一段去掉）。"""
    segs = []
    for x in raw if isinstance(raw, list) else []:
        if not isinstance(x, dict):
            continue
        r = x.get("turns") or x.get("range")
        try:
            a, b = (int(r[0]), int(r[-1])) if isinstance(r, list) and r else (int(r), int(r))
        except (TypeError, ValueError):
            continue
        a, b = sorted((max(1, min(a, n)), max(1, min(b, n))))
        segs.append({"title": _one_line(x.get("title"), 120), "a": a, "b": b, "summary": str(x.get("summary") or "").strip()[:3000]})
    if not segs or n < 1:
        raise ValueError("no valid segments")
    segs.sort(key=lambda s: (s["a"], -s["b"]))
    out = []
    for s in segs:
        if out and s["b"] <= out[-1]["b"]:
            continue  # 整个包含在上一段里
        if out and s["a"] <= out[-1]["b"]:
            s["a"] = out[-1]["b"] + 1
        if out and s["a"] > out[-1]["b"] + 1:
            out[-1]["b"] = s["a"] - 1
        out.append(s)
    out[0]["a"], out[-1]["b"] = 1, n
    return [{"title": s["title"] or f"Turns {s['a']}–{s['b']}", "turns": [s["a"], s["b"]], "summary": s["summary"]} for s in out]


def validate_split(obj, n):
    if not isinstance(obj, dict) or not isinstance(obj.get("segments"), list):
        raise ValueError("missing segments")
    return normalize_segments(obj["segments"], n)


# -- 第 3 步：相关性筛选（按段落）

FILTER_PROMPT = """{req}You are preparing the technical report of the project "{project}". Below are {n} topic segments taken from the project's chats.
Decide for each segment whether it is PROJECT CONTENT (the project's research question, method, models under study, data, code, experiments, results, analysis or writing) or UNRELATED to the project itself.
By default these are UNRELATED: setting up machines or environments; deploying, serving or switching LLMs and coding agents that are used as tools (not studied by the project); installing or upgrading software; editor, IDE or agent configuration; sign-in, API key, proxy or quota fixes; disk cleanup and storage housekeeping; generic questions that are not about this project. A segment that mixes real project work with such chores counts as project content.
The user requirements above, if any, take priority over these defaults.

Answer with STRICT JSON only (no prose, no code fence), exactly this shape:
{{"chats": [{{"id": "s1", "relevant": true, "category": "experiment", "reason": "one short sentence"}}]}}
category is one of: {cats}. Include every id exactly once and use only these ids: {ids}. Write the reasons in {lang}.

{items}"""


def _seg_block(s, n):
    return (f"<segment id=\"{s['id']}\" chat={json.dumps(s.get('chat_title') or '', ensure_ascii=False)} "
            f"title={json.dumps(s.get('title') or '', ensure_ascii=False)} agent=\"{s.get('agent', '')}\" date=\"{s.get('date', '')}\">\n"
            f"{_clip_text(s.get('summary') or '', n)}\n</segment>")


def filter_prompt(items, project, extra="", lang="en", cap=2500):
    return FILTER_PROMPT.format(req=req_block(extra), project=project, n=len(items), cats=", ".join(CATEGORIES),
                                ids=", ".join(s["id"] for s in items), lang=lang_name(lang), items="\n\n".join(_seg_block(s, cap) for s in items))


def validate_filter(obj, ids):
    """-> ({id: {relevant, category, reason}}, 漏掉的 id)。不认识的 id 忽略；一个有效的都没有算无效。"""
    if not isinstance(obj, dict) or not isinstance(obj.get("chats") or obj.get("segments"), list):
        raise ValueError("missing chats")
    ids, out = list(ids), {}
    for x in obj.get("chats") or obj.get("segments"):
        if not isinstance(x, dict) or x.get("id") not in ids or x["id"] in out:
            continue
        cat = str(x.get("category") or "").strip().lower()
        out[x["id"]] = {"relevant": _bool(x.get("relevant")), "category": cat if cat in CATEGORIES else "other",
                        "reason": _one_line(x.get("reason"), 300)}
    if not out:
        raise ValueError("no valid ids")
    return out, [i for i in ids if i not in out]


def filter_segments(target, worker, cwd, project, items, check=lambda: None, extra="", lang="en"):
    """items: [{id, title, chat_title, agent, date, summary}] -> {id: {relevant, category, reason}}；助手漏掉的算相关（保守）。"""
    out = {}
    for batch in pack(items, PROMPT_BUDGET, cap=2500):
        its = [it for it, _ in batch]
        res, missing = ask_json(target, worker, cwd, filter_prompt(its, project, extra, lang),
                                lambda o, its=its: validate_filter(o, [s["id"] for s in its]), check, "the relevance filter")
        out.update(res)
        for m in missing:
            out[m] = {"relevant": True, "category": "other", "reason": "not classified by the agent (kept)"}
    return out


# -- 第 4 步：每个段落提取两份笔记

EXTRACT_PROMPT = """{req}Below is {what} of a chat from the project "{project}" (turns {a}–{b} of the chat "{title}"), on the topic "{seg}". Extract its content into TWO separate documents. Use only what is in the transcript excerpt: the summary of the whole chat is there only to help you understand the excerpt, so do NOT copy into the documents anything that the excerpt itself does not cover (other parts of the chat are extracted separately). Copy numbers, names and values exactly; never invent anything; mark anything uncertain.

{agent_mark}
For an AI agent that will continue this work. Be exhaustive and concrete: the goal and current state; exact file paths, scripts and commands (commands in code blocks); parameters and hyper-parameters with their values; data locations and formats; run / experiment / job IDs; environment details that matter; results with exact numbers and where they are stored; decisions and why; failed attempts; open issues and next steps.

{human_mark}
For a human reader, as material for a technical report or paper. Explain the reasoning: motivation and problem; the method as settled (formulation, model or algorithm, objective; equations in LaTeX); design choices with their rationale, and the alternatives that were rejected and why; experiments described at the level of a paper (task and data, compared methods and baselines, metrics, protocol); results with exact numbers (Markdown tables); analysis, ablations and conclusions; what did not work and the lesson learned. Do NOT include file paths, file names, commands, CLI flags, code identifiers, run IDs or low-level implementation parameters (keep only the hyper-parameters a paper would report, described in words or symbols).

Write both in {lang} unless the user requirements say otherwise. Answer with the two documents only, each starting with its marker line exactly as above. If the transcript has nothing for a document, write "(none)" under its marker.

<context: summary of the whole chat>
{summary}
</context>

<transcript>
{transcript}
</transcript>"""


def extract_prompt(seg, chat, transcript, project, extra="", lang="en", part=None):
    a, b = seg["turns"]
    what = "an excerpt" if not part else f"part {part[0]} of {part[1]} of an excerpt"
    return EXTRACT_PROMPT.format(req=req_block(extra), what=what, project=project, a=a, b=b, title=chat.get("title") or "", seg=seg["title"],
                                 agent_mark=NOTES_AGENT, human_mark=NOTES_HUMAN, lang=lang_name(lang),
                                 summary=_clip_text(chat.get("summary") or "", 8000), transcript=transcript)


def parse_notes(text):
    """回答 -> (给助手的笔记, 给人看的笔记)。缺标记时整段两边都用（宁可多不可丢）。"""
    t = strip_fence(text or "")
    ia, ih = t.find(NOTES_AGENT), t.find(NOTES_HUMAN)
    if ia < 0 or ih < 0:
        return t.strip(), t.strip()
    if ia < ih:
        ag, hu = t[ia + len(NOTES_AGENT):ih], t[ih + len(NOTES_HUMAN):]
    else:
        hu, ag = t[ih + len(NOTES_HUMAN):ia], t[ia + len(NOTES_AGENT):]
    clean = lambda x: "" if x.strip().lower() in ("(none)", "none", "（无）", "无") else x.strip()
    return clean(ag), clean(hu)


# -- 第 5 步：按话题聚类（数量可控）

CLUSTER_PROMPT = """{req}You are organising the work of the project "{project}" into TOPICS. Below are {n} topic segments {src}.
Group segments that are about the same topic — the same method component, the same line of experiments, the same dataset, the same analysis — into one topic, even when they come from different chats or agents. Each topic becomes ONE continuing chat (with the full context of its segments) and ONE section of the project report.
- Every segment id must appear in exactly one topic. Group by subject, not by chat.
- {count}
- Order the topics as a technical report would: problem and data, then method components, then experiments, then analysis.
- kind is one of: method, experiments, data, analysis, other.
Answer with STRICT JSON only (no prose, no code fence), exactly this shape:
{{"title": "project report title", "overview": "one paragraph: what the project studies, the approach and where it stands",
 "topics": [{{"title": "topic title", "kind": "method", "segment_ids": ["s1", "s4"], "scope": "what this topic covers"}}]}}
Use only these ids: {ids}. Write titles and text in {lang} unless the user requirements say otherwise.

{segments}"""


def cluster_prompt(items, project, spec, extra="", lang="en", n_chats=1, split=False, cap=1800):
    src = ("from ONE chat that the user wants split into separate topic chats (do not invent topics that are not in it)" if split
           else f"taken from {n_chats} chat{'s' if n_chats != 1 else ''}")
    return CLUSTER_PROMPT.format(req=req_block(extra), project=project, n=len(items), src=src, count=count_text(spec, len(items)),
                                 ids=", ".join(s["id"] for s in items), lang=lang_name(lang),
                                 segments="\n\n".join(_seg_block(s, cap) for s in items))


def validate_topics(obj, ids):
    """-> (大纲 {title, overview, topics: [{title, kind, segments, scope}]}, 漏掉的 id)。不认识的 id 报错（让助手重答）；重复的只留第一次。"""
    if not isinstance(obj, dict) or not isinstance(obj.get("topics"), list) or not obj["topics"]:
        raise ValueError("missing topics")
    ids, used, topics = list(ids), set(), []
    for x in obj["topics"]:
        if not isinstance(x, dict):
            raise ValueError("topic is not an object")
        sids = x.get("segment_ids") if isinstance(x.get("segment_ids"), list) else x.get("segments")
        if not isinstance(sids, list):
            raise ValueError("topic without segment_ids")
        bad = [s for s in sids if s not in ids]
        if bad:
            raise ValueError(f"unknown segment ids {bad[:3]}")
        sids = [s for s in dict.fromkeys(sids) if s not in used]
        used.update(sids)
        if not sids:
            continue
        kind = str(x.get("kind") or "").strip().lower()
        kind = kind if kind in TOPIC_KINDS else "experiments" if kind.startswith("experiment") else "other"
        topics.append({"title": _one_line(x.get("title"), 120) or "Topic", "kind": kind, "segments": sids, "scope": _one_line(x.get("scope"), 600)})
    if not topics:
        raise ValueError("no topic has segments")
    ov = obj.get("overview")
    return {"title": _one_line(obj.get("title"), 160), "overview": ov.strip()[:4000] if isinstance(ov, str) else "", "topics": topics}, \
        [i for i in ids if i not in used]


def assign_missing(topics, missing, order):
    """漏掉的段落放进它前面最近的段落所在的话题（同一个对话里通常是同一件事）；前面没有就放进第一个话题。order：段落 id 的自然顺序。"""
    where = {s: i for i, t in enumerate(topics) for s in t["segments"]}
    for m in missing:
        k = order.index(m) if m in order else 0
        prev = next((where[x] for x in reversed(order[:k]) if x in where), None)
        i = prev if prev is not None else 0
        topics[i]["segments"].append(m)
        where[m] = i
    for t in topics:
        t["segments"].sort(key=lambda s: order.index(s) if s in order else 1 << 30)
    return topics


def fit_count(topics, lo, hi, order=None):
    """确定性地满足数量要求（自检修不好时兜底）：多了就把最小的话题并进同类（否则相邻）的话题，少了就把最大的话题对半拆开。
    返回 (话题, 说明)。段落顺序按 order。"""
    topics = [dict(t, segments=list(t["segments"])) for t in topics]
    notes = []
    while len(topics) > hi:
        i = min(range(len(topics)), key=lambda k: (len(topics[k]["segments"]), -k))
        small = topics.pop(i)
        same = [k for k in range(len(topics)) if topics[k]["kind"] == small["kind"]]
        cand = same or list(range(len(topics)))
        j = min(cand, key=lambda k: abs(k - i))
        topics[j]["segments"] += small["segments"]
        if order:
            topics[j]["segments"].sort(key=lambda s: order.index(s) if s in order else 1 << 30)
        notes.append(f"merged “{small['title']}” into “{topics[j]['title']}”")
    while len(topics) < lo:
        i = max(range(len(topics)), key=lambda k: len(topics[k]["segments"]))
        t = topics[i]
        if len(t["segments"]) < 2:
            notes.append(f"only {len(topics)} topic(s) possible: there are not enough separate parts")
            break
        h = (len(t["segments"]) + 1) // 2
        topics[i:i + 1] = [dict(t, segments=t["segments"][:h]), dict(t, title=f"{t['title']} (2)", segments=t["segments"][h:])]
        notes.append(f"split “{t['title']}” in two")
    return topics, notes


def rule_checks(topics, ids, lo, hi, spec, seg_chat=None, split=False):
    """确定性检查：数量、每个段落正好在一个话题里、没有空话题、（拆分时）都来自同一个对话。-> [{label, ok, detail}]。"""
    n = len(topics)
    want = count_label(spec)
    rlo, rhi = (spec["n"], spec["n"]) if spec["mode"] == "exact" else (spec["min"], spec["max"]) if spec["mode"] == "range" else (1, MAX_TOPICS)
    short = lo <= n <= hi and not rlo <= n <= rhi   # 段落不够分：能做到的已经做到，但没有满足用户的要求，如实报告
    cnt = [s for t in topics for s in t["segments"]]
    dup = sorted({s for s in cnt if cnt.count(s) > 1})
    miss = [s for s in ids if s not in cnt]
    out = [{"key": "count", "label": f"Number of chats: {n}" + ("" if spec["mode"] == "auto" else f" (asked: {want})"),
            "label_zh": f"对话数：{n}" + ("" if spec["mode"] == "auto" else f"（要求：{want}）"),
            "ok": lo <= n <= hi and not short,
            "detail": f"only {len(ids)} separate part(s) to work with, so {n} is the most possible" if short
            else "" if lo <= n <= hi else f"needs {lo}–{hi}" if lo != hi else f"needs exactly {lo}",
            "detail_zh": f"只有 {len(ids)} 个可以分开的部分，最多只能做到 {n} 个" if short
            else "" if lo <= n <= hi else f"需要 {lo}–{hi} 个" if lo != hi else f"需要正好 {lo} 个", **({"short": True} if short else {})},
           {"key": "coverage", "label": "Every kept part is in exactly one chat", "label_zh": "每个保留的部分正好归入一个对话", "ok": not dup and not miss,
            "detail": "; ".join(x for x in (f"missing {', '.join(miss[:5])}" if miss else "", f"repeated {', '.join(dup[:5])}" if dup else "") if x),
            "detail_zh": "；".join(x for x in (f"缺少 {', '.join(miss[:5])}" if miss else "", f"重复 {', '.join(dup[:5])}" if dup else "") if x)},
           {"key": "empty", "label": "No empty chats", "label_zh": "没有空对话", "ok": all(t["segments"] for t in topics), "detail": ""}]
    if split and seg_chat:
        src = {seg_chat.get(s) for s in cnt}
        out.append({"key": "source", "label": "Only parts of the chat being split", "label_zh": "只包含被拆分对话的内容", "ok": len(src) <= 1, "detail": ""})
    return out


CHECK_PROMPT = """You are checking a plan before it is carried out. The user gave these requirements for {what} the chats of the project "{project}":
<requirements>
{extra}
</requirements>
Count rule: {count}

The plan groups topic segments (parts of the chats) into topics; each topic becomes one chat and one report section:
<plan>
{plan}
</plan>

<segments>
{segments}
</segments>

Check the plan strictly against EVERY requirement (one check per requirement; split compound requirements into separate checks) and against the count rule. Requirements about the writing itself (language, style, sections, tables, length) cannot be checked on the plan: list them with "ok": true, "writing": true and "note": "checked after writing". They are verified later against the written text.
If any check fails, repair the plan so that every requirement and the count rule hold, changing as little as possible.
Answer with STRICT JSON only (no prose, no code fence), exactly this shape:
{{"checks": [{{"requirement": "short restatement", "ok": true, "note": "why, or what was wrong"}}], "ok": true, "plan": null}}
When "ok" is false, "plan" must be the full repaired plan in the same shape as the plan above ({{"title", "overview", "topics": [{{"title", "kind", "segment_ids", "scope"}}]}}), using only these segment ids: {ids}.
Write the notes in {lang}."""


def plan_json(plan):
    return json.dumps({"title": plan.get("title"), "overview": _one_line(plan.get("overview"), 600),
                       "topics": [{"title": t["title"], "kind": t["kind"], "segment_ids": t["segments"], "scope": t.get("scope", "")}
                                  for t in plan["topics"]]}, ensure_ascii=False, indent=1)


def check_prompt(plan, items, project, spec, extra, lang="en", split=False, cap=500):
    return CHECK_PROMPT.format(what="splitting" if split else "splitting and merging", project=project, extra=extra.strip(),
                               count=count_text(spec, len(items)), plan=plan_json(plan), ids=", ".join(s["id"] for s in items),
                               lang=lang_name(lang), segments="\n".join(f"- {s['id']} [{_one_line(s.get('chat_title'), 60)}] {s['title']}: "
                                                                         f"{_one_line(s.get('summary'), cap)}" for s in items))


WRITE_CHECK_PROMPT = """The user gave these requirements for a written report. Check each one strictly against the text below.
<requirements>
{reqs}
</requirements>

<text>
{text}
</text>

For every requirement answer "ok": true only when the text clearly meets it, false when it clearly does not, and null when it cannot be judged from the text.
Answer with STRICT JSON only (no prose, no code fence): {{"checks": [{{"n": 1, "ok": true, "note": "short reason"}}]}}, one entry per requirement, in order.
Write the notes in {lang}."""


def L_en_zh(en, zh):
    return en + " / " + zh


def validate_write_check(obj, n):
    xs = obj.get("checks") if isinstance(obj, dict) else None
    if not isinstance(xs, list) or len(xs) < n:
        raise ValueError("missing checks")
    out = []
    for x in xs[:n]:
        v = x.get("ok") if isinstance(x, dict) else None
        out.append({"ok": None if v is None else _bool(v), "note": _one_line((x or {}).get("note"), 300)})
    return out


def validate_check(obj, ids):
    if not isinstance(obj, dict) or not isinstance(obj.get("checks"), list):
        raise ValueError("missing checks")
    checks = [{"label": _one_line(x.get("requirement"), 200), "ok": _bool(x.get("ok", True)), "detail": _one_line(x.get("note"), 300),
               **({"pending": True} if _bool(x.get("writing", False)) else {})}
              for x in obj["checks"] if isinstance(x, dict) and x.get("requirement")]
    ok = _bool(obj.get("ok", all(c["ok"] for c in checks))) and all(c["ok"] for c in checks)
    plan = None
    if not ok and isinstance(obj.get("plan"), dict):
        plan = validate_topics(obj["plan"], ids)
    return {"checks": checks, "ok": ok, "plan": plan}


# -- 第 6 步：每个话题写两份

AGENT_MERGE_PROMPT = """{req}Merge the agent notes below into ONE agent context document for continuing the work on the topic "{topic}" of the project "{project}". The notes come from {n} parts of earlier chats, oldest first.{others}
Keep EVERY file path, command, parameter and hyper-parameter value, data location, run / experiment ID and exact number. Remove only true duplicates. When a value or decision changed over time, give the latest one and list the earlier ones as superseded, with the reason. Do not invent anything.
Structure: ## Goal and current state, ## Files, data and scripts, ## How to run (commands in code blocks), ## Parameters, ## Results (exact numbers and where they are stored), ## Decisions and conclusions, ## Dead ends, ## Open issues and next steps. Leave out empty sections.
Write in {lang} unless the user requirements say otherwise. Answer with the document only.

{notes}"""

KIND_RULES = {
    "method": ("Cover: the motivation and the problem it solves; the problem formulation (notation, objective); the design (architecture or algorithm, "
               "with equations); the design choices and their rationale, including the alternatives that were considered and why they were rejected; "
               "how the design evolved (what replaced what, and why)."),
    "experiments": ("Give every experiment its own ### subsection with: the goal or hypothesis; the setup (task and data, compared methods and "
                    "baselines, metrics, protocol, and the hyper-parameters a paper would report); the results as a Markdown table with the exact "
                    "numbers; an analysis of what the results show; ablations if any; a short conclusion. Merge repeated runs of the same "
                    "experiment, keep the final or most reliable numbers and say which ones were superseded."),
    "data": ("Describe the data as a paper would: source, collection or construction, size and splits, preprocessing and filtering, statistics, "
             "known issues and how they were handled."),
    "analysis": "Explain the question, the analysis performed, the findings with exact numbers, and their interpretation.",
    "other": "Organise by sub-topic with ### subsections; explain the reasoning behind every decision.",
}

HUMAN_PROMPT = """{req}You are writing the section "{topic}" of the technical report of the project "{project}" (kind: {kind}).{scope}{others}
Write it like a section of a research paper: a coherent narrative that explains the reasoning and connects the parts, not a list of summaries. Never mention chats, conversations, agents, the user or the assistant.
{rules}
Use ONLY facts from the notes below; copy numbers exactly; never invent results, settings or citations; say explicitly when something is uncertain or when results disagree.
Do NOT include file paths, file names, commands, CLI flags, code identifiers, run IDs or low-level implementation parameters.
Format: Markdown. {head} Use ### for subsections. Equations in LaTeX ($...$ inline, $$...$$ on their own lines). Tables as Markdown tables.
Write in {lang} unless the user requirements say otherwise. Answer with the section only.{batch}

{notes}"""

FIX_PROMPT = """Rewrite the report section below so that it contains no file paths, file names, commands, CLI flags, code identifiers or run IDs (found: {found}). Where such a thing matters, describe it in words (for example "the evaluation script" becomes "the evaluation procedure"). Keep everything else exactly as it is, including the headings, numbers, tables and equations. Answer with the section only.

{md}"""

SYNTH_PROMPT = """{req}Below are the sections of the technical report of the project "{project}". Write the framing parts so that the report reads as one coherent paper. Use only facts from the sections; never invent numbers. Write in {lang} unless the user requirements say otherwise.
Answer with STRICT JSON only (no prose, no code fence), exactly this shape:
{{"title": "report title", "abstract": "one paragraph", "introduction": "2-4 paragraphs: context and motivation, the problem, the approach and how the sections connect, the main results with numbers",
 "conclusion": "1-2 paragraphs: what was achieved, with the key numbers, and the main lessons", "future_work": ["open question or next step"]}}

<sections>
{sections}
</sections>"""


def notes_block(segs, key, cap):
    return "\n\n".join(f"<notes part=\"{i}\" chat={json.dumps(s.get('chat_title') or '', ensure_ascii=False)} topic={json.dumps(s['title'], ensure_ascii=False)} "
                       f"date=\"{s.get('date', '')}\">\n{_clip_text(s.get(key) or '', cap)}\n</notes>" for i, s in enumerate(segs, 1))


def agent_merge_prompt(topic, segs, project, extra="", lang="en", cap=40000, all_titles=None):
    rest = [t for t in all_titles or [] if t != topic["title"]]
    others = (f"\nOther topics have their own chats and context documents ({'; '.join(rest)}): keep only what this topic needs, plus at most a short "
              "pointer to those topics where this work depends on them.") if rest else ""
    return AGENT_MERGE_PROMPT.format(req=req_block(extra), topic=topic["title"], project=project, n=len(segs), lang=lang_name(lang), others=others,
                                     notes=notes_block(segs, "agent", cap))


def others_note(topic, all_titles):
    rest = [t for t in all_titles or [] if t != topic["title"]]
    return (f"\nThe report has separate sections for: {'; '.join(rest)}. Do not write about those topics here (at most a one-line cross-reference); "
            "if the notes mention them, leave that out.") if rest else ""


def human_prompt(topic, segs, project, extra="", lang="en", cap=40000, batch=None, all_titles=None):
    first = not batch or batch[0] == 1
    note = ""
    if batch:
        k, n, done = batch
        note = (f"\nThis is batch {k} of {n} of the notes for this section: write only the part for the notes below."
                + (f" Subsections already written from earlier batches (do not repeat them): {'; '.join(done)}." if done else ""))
    return HUMAN_PROMPT.format(req=req_block(extra), topic=topic["title"], project=project, kind=topic["kind"],
                               scope=f" It must cover: {topic['scope']}" if topic.get("scope") else "", others=others_note(topic, all_titles),
                               rules=KIND_RULES.get(topic["kind"], KIND_RULES["other"]),
                               head=f'Start with the heading "## {topic["title"]}".' if first else "Do NOT write the ## section heading.",
                               lang=lang_name(lang), batch=note, notes=notes_block(segs, "human", cap))


_LEAK_RES = (
    re.compile(r"(?<![\w$\\/:.])(?:~|\.{1,2})?/(?:[\w.@+-]+/)+[\w.@+-]*"),  # /abs/path, ~/x/y, ./x/y
    re.compile(r"(?<![\w$\\])[\w-]+\.(?:py|sh|ipynb|ya?ml|json|jsonl|toml|cfg|ini|ckpt|pt|pth|safetensors|bin|npy|npz|csv|tsv|parquet|h5|pkl|log|txt|sbatch|slurm)\b"),
    re.compile(r"(?<![\w-])--[a-z][\w-]{2,}"),
)


def _strip_math_code(md):
    md = re.sub(r"```.*?```", " ", md or "", flags=re.S)
    md = re.sub(r"\$\$.*?\$\$", " ", md, flags=re.S)
    md = re.sub(r"\$[^$\n]+\$", " ", md)
    return re.sub(r"\]\([^)]*\)", "]", md)  # 链接地址不算


def human_leaks(md):
    """给人看的文字里漏出来的路径 / 文件名 / 命令行参数（公式、代码块、链接地址除外）。-> 去重后的列表（最多 20 个）。"""
    t, out = _strip_math_code(md), []
    for rx in _LEAK_RES:
        for m in rx.findall(t):
            m = m.strip()
            if len(m) > 2 and m not in out and not re.fullmatch(r"/?[\d./]+", m) and "://" not in m:
                out.append(m)
    return out[:20]


def validate_synth(obj):
    if not isinstance(obj, dict):
        raise ValueError("not an object")
    out = {}
    for k in ("title", "abstract", "introduction", "conclusion"):
        v = obj.get(k)
        if v is not None and not isinstance(v, str):
            raise ValueError(f"{k} must be a string")
        out[k] = (v or "").strip()
    v = obj.get("future_work") or []
    out["future_work"] = [str(x).strip() for x in ([v] if isinstance(v, str) else v if isinstance(v, list) else []) if str(x).strip()][:30]
    if not out["abstract"] and not out["introduction"]:
        raise ValueError("empty answer")
    return out


def number_section(md, num):
    """话题章节的第一个 ## 标题前加上编号。"""
    return re.sub(r"^\s*##\s+(?!\d+\.\s)(.+)$", lambda m: f"## {num}. {m.group(1)}", md.strip(), count=1, flags=re.M)


def assemble_report(r):
    """r: {job, date, lang, title, synth: {abstract, introduction, conclusion, future_work}, topics: [{title, human, chat, segments: [seg]}],
    chats: [{key, engine, id, title, date, failed, topics: [title]}], left: [{chat, title, reason}], n_chats} -> Markdown。
    结构：标题、摘要；1 引言；2..k 各话题（论文式章节）；结论与下一步；附录：对话索引。"""
    H = HEADS.get(r.get("lang"), HEADS["en"])
    s = r.get("synth") or {}
    topics, chats, left = r.get("topics") or [], r.get("chats") or [], r.get("left") or []
    out = [f"{REPORT_TAG} generated by Spark Agents (split & merge job {r.get('job', '')}). Re-running Split & Merge rewrites this file; "
           f"the previous version is kept in .spark/reports/ -->", "", f"# {r.get('title') or 'Project report'}", "",
           "> " + H["meta"].format(date=r.get("date", ""), n=r.get("n_chats", len(chats)), t=len(topics), x=len(left)), ""]
    if s.get("abstract"):
        out += [f"**{H['abstract']}.** {s['abstract'].strip()}", ""]
    num = 0
    if s.get("introduction"):
        num += 1
        out += [f"## {num}. {H['intro']}", "", s["introduction"].strip(), ""]
    for t in topics:
        if (t.get("human") or "").strip():
            num += 1
            out += [number_section(shift_headings(t["human"], 0), num), ""]
    if s.get("conclusion") or s.get("future_work"):
        num += 1
        out += [f"## {num}. {H['conclusion']}", ""] + ([s["conclusion"].strip(), ""] if s.get("conclusion") else [])
        if s.get("future_work"):
            out += [f"### {H['future']}", ""] + _bullets(s["future_work"]) + [""]
    out += [f"## {H['appendix']}", "", f"### {H['topics']}", "", f"| {H['topic']} | {H['chat']} | {H['agent']} | {H['n']} | {H['context']} |", "|---|---|---|---|---|"]
    for t in topics:
        ch = t.get("chat") or {}
        out.append(f"| {md_cell(t['title'])} | {chat_link(ch['engine'], ch['id'], t['title']) if ch.get('id') else '—'} | "
                   f"{ENGINE_NAME.get(ch.get('engine'), '—')} | {len(t.get('segments') or [])} | {md_cell(t.get('context') or '—')} |")
    out += ["", f"### {H['originals']}", "", f"| {H['chat']} | {H['agent']} | {H['date']} | {H['in']} |", "|---|---|---|---|"]
    out += [f"| {md_cell(c.get('title') or c['id'])} | {md_cell(' + '.join(ENGINE_NAME.get(e, e) for e in c.get('engines') or [c['engine']]))} | "
            f"{c.get('date', '')} | {md_cell(H['failed'] if c.get('failed') else '; '.join(c.get('topics') or []) or H['left'])} |" for c in chats]
    if left:
        out += ["", f"### {H['excluded']}", "", f"| {H['chat']} | {H['part']} | {H['reason']} |", "|---|---|---|"]
        out += [f"| {md_cell(x.get('chat'))} | {md_cell(x.get('title'))} | {md_cell(x.get('reason'))} |" for x in left]
    out += ["", f"_{H['note']}_", ""]
    return "\n".join(out)


def context_doc(topic, project, date, sources, agent_md):
    """.spark/context/<名字>.md：给助手的完整上下文 + 来源。"""
    src = "\n".join(f"- {x['title']} ({x['agent']}, {x['date']}), turns {x['turns'][0]}–{x['turns'][1]}: {x['part']}" for x in sources)
    return (f"# Agent context: {topic}\n\n_Project: {project} · written by Spark Agents on {date} from {len(sources)} part(s) of earlier chats. "
            f"This is the detailed working context (paths, commands, parameters, results) for continuing this topic._\n\n"
            f"{agent_md.strip()}\n\n## Sources\n\n{src}\n")


def seed_text(topic, human, agent, ctx_path, sources, mode="merge", source_title=""):
    """新对话的第一条消息：可见的报告章节（文档卡片）+ 隐藏的助手上下文（页面上只有一个"助手上下文"的小链接）。"""
    n = len({x["key"] for x in sources})
    head = (f"{SEED_MARK} Context split from the chat “{source_title}” (topic: {topic})." if mode == "split"
            else f"{SEED_MARK} Context merged from {n} earlier chat{'s' if n != 1 else ''} in this project (topic: {topic}).")
    lst = "\n".join(f"- {x['title']} ({x['agent']}, {x['date']}), turns {x['turns'][0]}–{x['turns'][1]}" for x in sources)
    return (f"{head}\n\nThis chat continues the topic “{topic}”. Below are the report section for people and, after it, the detailed working "
            f"context for you (also saved in the project folder as {ctx_path}).\n\n{HUMAN_OPEN}\n{human.strip()}\n{HUMAN_CLOSE}\n\n"
            f"{AGENT_OPEN} path={json.dumps(ctx_path)} -->\n{_clip_text(agent, SEED_MAX)}\n\n## Original chats\n{lst}\n{AGENT_CLOSE}\n\n---\n"
            "This is the starting context for this chat. Acknowledge briefly in one or two sentences and wait for my next message. "
            "Do not run any tools.")


# ---------------------------------------------------------------- 后台任务追踪
#
# 全自动、不询问：服务器在事件流里看到助手启动了后台任务（见 trk_observe），等 TRK_GRACE 秒，还在跑的才建卡片
# （几秒就结束的、只是"等某件事完成"的循环不算）。同一个请求里启动的、或和正在跑的任务有关联的，都进同一张卡片；
# 完全不相干的才另开一张。每张卡片只有一个主进度，按固定的几种模板显示（trk_view 的 tpl）：
#   train 训练（第几轮 + 一个指标）、batch 批量（m / n 项）、percent 百分比（下载 / 构建）、steps 分阶段、
#   service 常驻服务（在不在跑）、group 多个任务（完成了几个）、run 通用（跑了多久 + 最后一行输出，认不出进度时用它）。
# 进度由 agent_hist.py 按常见写法直接认（不用模型、不花额度）；只有用户自己说"想看什么"时才请助手写规则（trk_design）。
TRK_FILE = os.path.join(STATE, "trackers.json")
TRK_POLL = 15
TRK_GRACE = float(os.environ.get("SPARK_TRK_GRACE") or 20)
TRK_KINDS = ("fraction", "percent", "counter", "metric", "stages", "alive")
TRK_LIVE = ("running", "stalled", "waiting", "designing")
TRK_OVER = ("done", "failed", "ended")
TRK_SRC = ("log", "out", "tmux", "pid", "match", "slurm", "unit", "docker")
trk_lock = threading.RLock()
trk_file_lock = threading.Lock()
trk_poll_lock = threading.Lock()
trackers = {}
trk_pending = []      # 刚启动、还在观察期的：{"due", "card": 卡片的公共字段, "jobs": [...]}
trk_muted = set()     # 用户停止追踪的请求：同一个请求里再启动的任务不再自动冒出来


def trk_save():
    with trk_file_lock:
        with trk_lock:
            data = json.loads(json.dumps(list(trackers.values())))
        write_json(TRK_FILE, data)


def trk_migrate(t):
    """旧格式（一条命令一张卡片、最多 10 个进度条）换成新格式：一张卡片一个任务，只留主进度和一个指标。"""
    if "jobs" in t:
        return t
    bars = t.get("bars") or []
    main = next((b for b in bars if b["kind"] in ("fraction", "percent")), None) or next((b for b in bars if b["kind"] in ("counter", "stages")), None)
    keep = [b for b in (main, next((b for b in bars if b["kind"] == "metric"), None)) if b]
    state = t.get("state") if t.get("state") in TRK_LIVE + TRK_OVER else "ended"
    job = {"id": "j0", "tool": t.get("tool"), "title": t.get("title"), "command": t.get("command") or "", "output": t.get("output") or "", "cwd": t.get("cwd"),
           **(t.get("source") or {}), "bars": keep, "values": t.get("values") or {}, "done": t.get("done"), "fail": t.get("fail"),
           "cursor": t.get("cursor"), "lines": t.get("lines") or [], "state": "ended" if state == "designing" else state,
           "started": t.get("started") or t.get("created"), "finished": t.get("finished"), "mtime": t.get("log_mtime"), "err": t.get("fail_line")}
    return {**{k: t.get(k) for k in ("id", "target", "engine", "acct", "chat", "sid", "cwd", "title", "created", "updated", "lang", "started", "finished", "_model")},
            "state": job["state"], "jobs": [job]}


def trk_restore():
    old = read_json(TRK_FILE, [])
    if any("jobs" not in t for t in old):
        write_json(TRK_FILE + ".v1", old)   # 换格式前留一份
    for t in old:
        if t.get("id"):
            t = trk_migrate(t)
            t.pop("redesigning", None)
            if t.get("state") == "designing":
                t["state"], t["error"] = "failed", "Spark restarted before it found the job"
            trackers[t["id"]] = t
    threading.Thread(target=trk_poller, daemon=True).start()


# ---- 卡片怎么显示：页面和 app 都只画这里算好的东西

def trk_job_view(j):
    """一个任务的模板和主进度：{tpl, label, cur, total, pct (0–1), metric, eta, stage}。"""
    v = {"tpl": "service" if j.get("service") else "run"}
    live = j.get("state") in TRK_LIVE
    if j.get("bars"):
        for b in j["bars"]:
            x = (j.get("values") or {}).get(b["id"]) or {}
            k = b["kind"]
            if k == "metric":
                if x.get("value") is not None:
                    v["metric"] = {"label": b["label"], "value": x["value"]}
            elif k == "percent" and x.get("pct") is not None:
                v.update(tpl="percent", label=b["label"], pct=x["pct"] / 100)
            elif k in ("fraction", "counter"):
                cur, tot = x.get("cur") if k == "fraction" else x.get("count"), x.get("total") or b.get("total")
                if cur is not None:
                    v.update(tpl="batch", label=b["label"], cur=cur, total=tot, pct=cur / tot if tot else None)
            elif k == "stages" and b.get("stages"):
                seen = (x.get("seen") or []) + [False] * len(b["stages"])
                n = max([i + 1 for i in range(len(b["stages"])) if seen[i]] or [0])
                fin = j.get("state") == "done"
                v.update(tpl="steps", cur=n, total=len(b["stages"]), stage=b["stages"][max(0, n - 1)]["label"],
                         pct=1 if fin else max(0, n - 1) / len(b["stages"]))
        if v["tpl"] == "batch" and v.get("metric"):
            v["tpl"] = "train"
    elif not j.get("service"):
        p = j.get("prog") or {}
        if p.get("kind"):
            v.update(tpl=p["kind"], **{k: p[k] for k in ("label", "cur", "total", "pct") if p.get(k) is not None})
        if p.get("metric"):
            v["metric"] = p["metric"]
    if v.get("pct") is not None:
        v["pct"] = round(max(0, min(1, v["pct"])), 4)
        h = j.get("hist") or []
        if live and len(h) >= 2 and h[-1][0] - h[0][0] >= 30 and h[-1][1] > h[0][1]:
            v["eta"] = round((1 - v["pct"]) * (h[-1][0] - h[0][0]) / (h[-1][1] - h[0][1]))
    if j.get("state") == "done" and v["tpl"] != "service":
        v["pct"] = 1
    return v


def trk_view(t):
    jobs = t.get("jobs") or []
    work = [j for j in jobs if not j.get("service")] or jobs
    vs = {j["id"]: trk_job_view(j) for j in jobs}
    pin = next((j for j in jobs if j["id"] == t.get("pin")), None)
    one = pin or (work[0] if len(work) == 1 else None)
    last = one or next((j for j in reversed(work) if j.get("state") in TRK_LIVE), work[-1] if work else {})
    if one:
        v = dict(vs[one["id"]])
    else:
        over = [j for j in work if j.get("state") in ("done", "ended")]   # 失败的不算完成，单独说
        parts = [1 if j in over else 0 if j.get("state") == "failed" else vs[j["id"]].get("pct") or 0 for j in work]
        v = {"tpl": "group", "cur": len(over), "total": len(work), "pct": round(sum(parts) / len(parts), 4) if parts else None}
        svc = work and all(j.get("service") for j in work)
        if svc:   # 几个服务：没有进度可言，只说几个在跑
            v = {"tpl": "service", "cur": sum(j.get("state") in TRK_LIVE for j in work), "total": len(work)}
    bad = next((j for j in work if j.get("state") == "failed"), None)
    v["line"] = ((bad or last).get("err") if bad else None) or ((last.get("lines") or [""])[-1])
    v["failed"] = sum(j.get("state") == "failed" for j in work)
    if len(jobs) > 1:
        order = {"failed": 0, "running": 1, "stalled": 1, "waiting": 1}
        v["rows"] = [{"id": j["id"], "title": j.get("title"), "state": j.get("state"), "started": j.get("started"), "finished": j.get("finished"), **vs[j["id"]]}
                     for j in sorted(jobs, key=lambda j: (order.get(j.get("state"), 2), j.get("started") or 0))]
    return v


def trk_public(t):
    """给页面 / app：公共字段 + view；另外带上旧版 app 认得的 bars / values / source（还没更新的 app 也能显示）。"""
    with trk_lock:
        v = trk_view(t)
        j = next((x for x in reversed(t.get("jobs") or []) if x.get("state") in TRK_LIVE), (t.get("jobs") or [{}])[-1])
        lines = [x for x in j.get("lines") or []]
        out = {k: x for k, x in t.items() if not k.startswith("_") and k not in ("jobs", "words", "turn")}
        out.update(view=v, tools=[x.get("tool") for x in t.get("jobs") or [] if x.get("tool")], tool=j.get("tool") or "", command=j.get("command") or "",
                   commands=[x.get("command") or "" for x in t.get("jobs") or []][:12],
                   source={k: j[k] for k in TRK_SRC if j.get(k)}, lines=lines, log_mtime=j.get("mtime"), fail_line=next((x.get("err") for x in t.get("jobs") or [] if x.get("state") == "failed" and x.get("err")), None))
        name = {"train": v.get("label") or "progress", "group": f"{v.get('cur')} of {v.get('total')} finished"}.get(v["tpl"], v.get("label") or "progress")
        out["bars"] = [{"id": "b0", "kind": "percent", "label": name.capitalize()} if v.get("pct") is not None else {"id": "b0", "kind": "alive", "label": "Running"}]
        out["values"] = {"b0": {"pct": round(v["pct"] * 100, 1)}} if v.get("pct") is not None else {}
        return json.loads(json.dumps(out))


# ---- 从一条命令里找出它启动的后台任务

def trk_unwrap(cmd):
    """Codex 的命令常是 bash -lc '…'：取出里面真正的脚本。"""
    if isinstance(cmd, list):
        cmd = shlex.join(str(x) for x in cmd)
    cmd = str(cmd or "")
    if re.match(r"\s*\S*\b(?:ba|z|da)?sh\s+-\w*c\s", cmd):
        try:
            a = shlex.split(cmd)
            if len(a) >= 3 and re.fullmatch(r"-\w*c", a[1]):
                return a[2]
        except ValueError:
            pass
    return cmd


def trk_mask(cmd):
    """把 heredoc 正文、引号里的字符串和注释换成等长的占位符：里面的 & 不算后台运行，位置仍和原文对得上。"""
    fill = lambda m: re.sub(r"[^\n]", "_", m.group(0))
    s = re.sub(r"(<<-?\s*(['\"]?)(\w+)\2[^\n]*\n)([\s\S]*?\n\s*\3)(?=\s*(?:\n|$))",
               lambda m: m.group(1) + re.sub(r"[^\n]", "_", m.group(4)).replace("\n", "_"), cmd)
    s = re.sub(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"", fill, s)
    return re.sub(r"(?m)(^|\s)#[^\n]*", lambda m: m.group(1) + "_" * (len(m.group(0)) - len(m.group(1))), s)


TRK_SERVICE = re.compile(r"\bhttp\.server\b|\b[\w-]*serve(?:r)?(?:\.(?:py|js|ts|mjs|sh))?(?=\s|$)|\buvicorn\b|\bgunicorn\b|\bflask\s+run\b|\brunserver\b|\bnpm\s+(?:run\s+)?(?:dev|start)\b|"
                         r"\b(?:pnpm|yarn|bun)\s+(?:run\s+)?(?:dev|start)\b|\bvite\b(?!\s+build)|\bnext\s+(?:dev|start)\b|\bjupyter(?:-lab)?\b|\bstreamlit\b|\btensorboard\b|\bgradio\b|"
                         r"\bssh\s[^|;&]*-\w*[NLRD]|\bcaddy\b|\bnginx\b|\bcloudflared\b|\bngrok\b|\bredis-server\b|\bpostgres\b|\bXvfb\b|\blaunch_server\b|--restart\b|--remote-debugging-port", re.I)
TRK_WAIT = re.compile(r"^\s*(?:until\b[\s\S]*\bsleep\b|while\s+(?:!|\[+\s*!|true|:|kill\s+-0|pgrep|squeue|systemctl|docker|ps)[\s\S]*\bsleep\b|for\s[\s\S]*\bsleep\b[\s\S]*\b(?:break|exit)\b|"
                      r"for\s[\s\S]*\b(?:break|exit)\b[\s\S]*\bsleep\b|docker\s+wait\b|docker\s+logs\b[^|;]*\s(?:-f|--follow)|tail\s[^|;]*(?:-\w*[fF]|--follow|--pid)|sleep\s+\S+\s*(?:$|[;&]|\n)|journalctl\b[^|;]*\s(?:-f|--follow)|"
                      r"gh\s+run\s+watch\b|inotifywait\b|wait\b)")
TRK_WAIT_DESC = re.compile(r"^\s*(?:wait|watch|monitor|poll|tail|follow|check)\b|^\s*(?:等待|等|监控|查看)", re.I)
TRK_STOP = set("""bash python python3 nohup sleep echo done then else local home user null true false export source with from this that into after
 before file files output outputs logs text json http https localhost curl grep head tail cat mkdir started background running command start run
 test tests build make install setsid systemd systemctl docker tmux exec main script scripts projects project data usr bin env lib tmp opt var log txt out err
 for and the while until wait check print""".split())


def trk_words(*texts):
    """判断两个任务有没有关系用的关键词：命令 / 路径 / 描述里有辨识度的词。"""
    out = set()
    for x in texts:
        for w in re.findall(r"[A-Za-z][A-Za-z0-9]{2,}(?:[._-][A-Za-z0-9]+)*|[一-鿿]{2,}", str(x or "")):
            w = w.lower()
            for y in {w, *re.split(r"[._-]", w)}:
                if len(y) >= (2 if y > "一" else 4) and y not in TRK_STOP and not re.fullmatch(r"[0-9a-f]{8,}", y):
                    out.add(y)
    return out


def trk_title(seg):
    """没有描述时给任务起个名字：脚本名 / 程序名 + 第一个有意义的参数。"""
    s = re.sub(r"\d?&?>>?\s*\S+|<\s*\S+|\\\n", " ", seg).strip(" \n(){};&")
    s = re.split(r"\n|;|&&|\|\|?", s)[-1 if re.match(r"\s*(?:cd|export|source|mkdir|\.)\b", s) else 0]
    try:
        a = shlex.split(s)
    except ValueError:
        a = s.split()
    skip = {"nohup", "setsid", "env", "exec", "sudo", "time", "stdbuf", "nice", "do", "then", "uv", "run", "python", "python3", "bash", "sh", "node", "npx", "poetry", "torchrun", "accelerate", "launch", "-m"}
    while a and (a[0] in skip or a[0].startswith("-") or re.match(r"\w+=", a[0]) or os.path.basename(a[0]) in skip):
        a.pop(0)
    if not a:
        return ""
    name = os.path.basename(a[0].rstrip("/")) or a[0]
    if name in ("for", "while", "until", "if", "{", "("):
        return "Background command"
    arg = next((os.path.basename(x.rstrip("/")) for x in a[1:] if not x.startswith("-") and "$" not in x and len(x) < 60 and re.search(r"[^\W\d]{3}", x)), "")
    return f"{name} {arg}".strip()[:60]


def trk_expand(text, env):
    return re.sub(r"\$(?:\{(\w+)\}|(\w+))", lambda m: env.get(m.group(1) or m.group(2), m.group(0)), text)


def trk_log(seg, cwd, env):
    """这段命令把输出写到哪个文件（> / >> / tee），写成绝对路径；认不出返回 None。"""
    for m in reversed(list(re.finditer(r"(?:(?<![<\d-])1?&?>>?(?!&)|\btee(?:\s+-a)?)\s*(\"[^\"\n]+\"|'[^'\n]+'|[^\s;&|()<>]+)", seg))):
        p = trk_expand(m.group(1).strip("'\""), env)
        if p.startswith(("/dev/", "&")) or "$" in p or "`" in p:
            continue
        return p if p.startswith(("/", "~")) else os.path.join(cwd, p)
    return None


def trk_segments(cmd, mask):
    """每个「… &」前面的那段命令：[(开始, 结束)]。括号 / 花括号 / 循环整体放后台时取整个括号 / 循环。"""
    out = []
    for m in re.finditer(r"(?<![&>|<\\])&(?![&>])", mask):
        e, i, depth = m.start(), m.start() - 1, 0
        while i >= 0:
            c = mask[i]
            if c in ")}" and not (c == "}" and re.search(r"\$\{\w*$", mask[:i])):
                depth += 1
            elif c in "({" and not (c == "{" and i and mask[i - 1] == "$"):
                if depth == 0:
                    break
                depth -= 1
            elif depth == 0 and re.match(r"done\b", mask[i:]) and (i == 0 or not mask[i - 1].isalnum()):
                k = [x.start() for x in re.finditer(r"(?:^|(?<=[\s;]))(?:for|while|until)\b", mask[:i])]
                i = k[-1] if k else i
                break
            elif depth == 0 and (c in ";\n&|" and not (c == "\n" and i and mask[i - 1] == "\\") and not (c == "&" and i and mask[i - 1] == ">") and not (c == "&" and mask[i + 1:i + 2] == ">")
                                 and not (c == "|" and mask[i - 1:i] != "|" and mask[i + 1:i + 2] != "|")):
                i += 1
                break
            i -= 1
        b = max(i, 0)
        if mask[b:b + 1] in "({" and depth == 0 and not mask[b + 1:e].rstrip().endswith((")", "}")):
            b += 1
        b += len(re.match(r"\s*(?:(?:do|then|else)\b\s*)*", mask[b:e]).group(0))
        if mask[b:e].strip():
            out.append((b, e))
    return out


def trk_find(cmd, out, cwd, desc="", bg=False):
    """这条命令启动了哪些后台任务：[{title, log / out / pid / unit / docker / tmux / slurm / match, service, wait}]。没有就是空列表。"""
    cmd, out = trk_unwrap(cmd), str(out or "")
    mask = trk_mask(cmd)
    desc = " ".join(str(desc or "").split())[:80]
    env = {"HOME": "~"}
    for m in re.finditer(r"(?:^|[;\n&(]|\bexport)\s*(\w+)=(\"[^\"$`]*\"|'[^']*'|[^\s;&$`()]+)", cmd):
        env.setdefault(m.group(1), m.group(2).strip("'\""))

    def at(pos):   # 走到这里时的当前目录（只认写死的 cd）
        d = cwd
        for m in re.finditer(r"(?:^|[;\n&({])\s*cd\s+(\"[^\"]+\"|'[^']+'|[^\s;&|)]+)", cmd[:pos]):
            p = trk_expand(m.group(1).strip("'\""), env)
            if "$" not in p and p != "-":
                d = p if p.startswith(("/", "~")) else os.path.normpath(os.path.join(d, p))
        return d
    strip = lambda s: re.sub(r"^\s*(?:(?:cd\s+\S+|export\s[^;\n&]*|source\s+\S+|set\s+\S+|\w+=\S*|sleep\s+\d+(?=\s*(?:;|&&)))\s*(?:;|&&|\n)\s*)+", "", s)

    def job(seg, m, **kw):
        s = strip(m).lstrip(" ({")
        d = kw.pop("desc", "")
        return {"command": cmd[:4000], "output": out[-6000:], "cwd": kw.pop("cwd", cwd), "title": (d or trk_title(seg) or " ".join(seg.split())[:60] or "Background job"),
                **{k: v for k, v in kw.items() if v}, **({"service": True} if TRK_SERVICE.search(seg if len(seg) < 400 else m) else {}),
                **({"wait": True} if TRK_WAIT.search(s) or (d and TRK_WAIT_DESC.search(d) and re.search(r"\bsleep\b|\bwait\b|\btail\b", m)) else {})}
    of = re.search(r"Output is being written to:?\s*(\S+)", out)
    if (bg or re.search(r"running in (?:the )?background with ID", out, re.I)) and of:   # 助手自己的后台命令：它会告诉我们输出在哪、什么时候结束
        return [job(cmd, mask, desc=desc, cwd=at(len(cmd)), out=of.group(1).rstrip(".,"), log=trk_log(strip(cmd), at(len(cmd)), env), bg=True)]
    jobs = []
    units = [] if not re.search(r"\bsystemd-run\b", mask) else \
        list(dict.fromkeys(re.findall(r"Running (?:as unit|scope as unit|as scope)[: ]+(\S+?)[;,]?(?:\s|$)", out)))
    if re.search(r"\bsystemd-run\b", mask) and not units and not re.search(r"--on-\w+|--wait\b|--pipe\b|--pty\b|\s-[tP]\b|Will run service", mask + out):
        units = [u for u in (trk_expand(x.strip("'\""), env) for x in re.findall(r"--unit[= ](\S+)", cmd)) if "$" not in u]
    user = bool(re.search(r"\bsystemd-run\b[^;\n]*--user\b", mask))
    for u in units[:12]:
        n = re.sub(r"\.(?:service|scope)$", "", u)
        m = re.search(r"\bsystemd-run\b(?:[^;\n&|]|\\\n|>&)*", mask)
        seg = cmd[m.start():m.end()]
        j = job(seg, m.group(0), desc=desc if len(units) == 1 else n, unit=u if "." in u else u + ".service", log=trk_log(seg, at(len(cmd)), env) if len(units) == 1 else None)
        jobs.append({**j, "user": user, "title": desc if desc and len(units) == 1 else n})
    for m in re.finditer(r"\bdocker\s+(?:container\s+)?run\b((?:[^;\n&|]|\\\n)*)", mask):
        seg = cmd[m.start():m.end()]
        if re.search(r"\s(?:-[a-ce-z]*d[a-z]*|--detach)(?=\s)", mask[m.start():m.end()]):
            n = re.search(r"--name[= ]+['\"]?([\w.-]+)", trk_expand(seg, env))
            ids = re.findall(r"(?m)^([0-9a-f]{12,64})$", out)
            if n or ids:
                name = n.group(1) if n else ids[0]
                jobs.append({**job(seg, mask[m.start():m.end()], desc=desc, docker=name), "title": desc or (name if n else "docker container"),
                             **({"service": True} if re.search(r"\s-p\s?\S+:\d|--publish|--network[= ]host", seg) else {})})
    if re.search(r"\bdocker[ -]compose\b[^;\n]*\sup\b[^;\n]*\s(?:-d|--detach)", mask):
        for n in list(dict.fromkeys(re.findall(r"Container\s+(\S+)\s+(?:Started|Running|Healthy)", out)))[:8]:
            jobs.append({**job(n, mask, docker=n), "title": n, "service": True})
    for n in list(dict.fromkeys(re.findall(r"tmux\s+(?:-\S+\s+\S+\s+)?new(?:-session)?\b[^|;&\n]*?\s-\w*s\s*['\"]?([\w.-]+)", trk_expand(cmd, env))))[:8]:
        if re.search(r"\btmux\b", mask):
            jobs.append({**job(cmd, mask, tmux=n, log=None), "title": desc or n})
    for n in re.findall(r"Submitted batch job (\d+)", out)[:12]:
        jobs.append({**job(cmd, mask, slurm=n), "title": desc or f"Slurm {n}", "log": None})
    if jobs or re.search(r"(?:^|[\s;])wait\b", mask):   # 有 wait：命令返回时它们已经跑完了
        return jobs
    segs = []
    for b, e in trk_segments(cmd, mask):
        seg, loop = cmd[b:e], None
        for f in re.finditer(r"\bfor\s+(\w+)\s+in\s+([^;\n]+?)\s*(?:;|\n)\s*do\b", mask[:b]):   # for x in a b c; do … & done：每项一个任务
            if not re.search(r"\bdone\b", mask[f.end():b]):
                ws = cmd[f.start(2):f.end(2)].split()
                loop = (f.group(1), ws) if not re.search(r"[$`*({]", " ".join(ws)) else None
        for w in (loop[1][:12] if loop else [None]):
            en = {**env, **({loop[0]: w} if w else {})}
            segs.append((trk_expand(seg, en), mask[b:e], trk_log(seg, at(b), en), at(b), w))
    pids = []
    if re.search(r"\becho\b[^;\n>]*\$!(?![^;\n&]*>)", cmd):   # 打印出来的才算（写进 pid 文件的不在输出里）
        pids = re.findall(r"(?im)(?:^|pid\W{0,3}|\s)(\d{3,8})(?=\s|$|[,;.])", out)
        pids = [int(x) for x in pids] if len(pids) == len(segs) else []
    for i, (seg, m, log, d, w) in enumerate(segs):
        x = job(seg, m, desc=desc if len(segs) == 1 else "", log=log, pid=pids[i] if pids else None, cwd=d)
        if len(segs) > 1:
            x["title"] = f"{trk_title(seg)} · {w}"[:70] if w and w not in trk_title(seg) else trk_title(seg) or x["title"]
        if not log and "nohup" in m and ">" not in m:
            x["log"] = os.path.join(d, "nohup.out")
        if not x.get("log") and not x.get("pid"):   # 没有日志也没有 pid：按命令行找进程
            s = re.sub(r"^\W*(?:(?:nohup|setsid|exec|sudo|env|\w+=\S*)\s+(?:-\S+\s+)?)*", "", strip(seg))
            s = re.split(r"['\"$<>|;&()`\\\n]|\s\d>", s)[0].strip()
            if len(s) >= 6:
                x["match"] = s[:200]
        jobs.append(x)
    return jobs


# ---- 事件流里发现后台任务（四种助手的工具事件写法不同，这里统一成 命令 / 输出 / 描述）

def trk_observe(s, ev):
    if ev.get("spark_history") or s.ephemeral:
        return
    ty, me = ev.get("type"), ev.get("method")
    calls = s.__dict__.setdefault("_trk_calls", {})
    if ty == "spark_user":
        s._trk_turn, s._trk_ask = uuid.uuid4().hex[:10], " ".join(str(ev.get("text") or "").split())[:300]
        return
    if me == "item/completed":
        it = (ev.get("params") or {}).get("item") or {}
        if it.get("type") == "userMessage":
            s._trk_turn = uuid.uuid4().hex[:10]
            s._trk_ask = " ".join(" ".join(str(x.get("text") or "") for x in it.get("content") or [] if isinstance(x, dict)).split())[:300]
        elif it.get("type") == "commandExecution" and it.get("status") == "completed" and not it.get("exitCode"):
            trk_seen(s, it.get("id"), it.get("command"), it.get("aggregatedOutput"), cwd=it.get("cwd"))
    elif ty == "assistant":
        for b in (ev.get("message") or {}).get("content") or []:
            if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") == "Bash":
                calls[b.get("id")] = b.get("input") or {}
    elif ty == "user":
        c = (ev.get("message") or {}).get("content")
        for b in c if isinstance(c, list) else []:
            i = calls.pop(b.get("tool_use_id"), None) if isinstance(b, dict) and b.get("type") == "tool_result" else None
            if i and not b.get("is_error"):
                o = b.get("content")
                o = o if isinstance(o, str) else "\n".join(str(x.get("text") or "") for x in o or [] if isinstance(x, dict))
                trk_seen(s, b["tool_use_id"], i.get("command"), o, i.get("description"), bool(i.get("run_in_background")))
    elif ty == "system" and ev.get("subtype") == "task_notification" and ev.get("tool_use_id"):
        st = {"completed": "done", "failed": "failed"}.get(ev.get("status"), "ended")
        threading.Thread(target=trk_task_over, args=(ev["tool_use_id"], st), daemon=True).start()
    elif ty in ("session.tool.called", "session.tool.input.started"):
        d = ev.get("data") or {}
        x = calls.setdefault(d.get("id"), {})
        x.update({k: v for k, v in (("name", d.get("name")), ("input", d.get("input"))) if v})
    elif ty in ("session.tool.success", "session.tool.failed"):
        d = ev.get("data") or {}
        x = calls.pop(d.get("id"), None) or {}
        i = x.get("input") or {}
        if ty.endswith("success") and x.get("name") in ("bash", "shell") and isinstance(i, dict):
            o = "\n".join(str(y.get("text") or "") for y in d.get("content") or [] if isinstance(y, dict)) if isinstance(d.get("content"), list) else d.get("content")
            trk_seen(s, d.get("id"), i.get("command"), o, i.get("description"))
    elif ty == "acp":
        u = ev.get("update") or {}
        if u.get("sessionUpdate") in ("tool_call", "tool_call_update"):
            x = calls.setdefault(u.get("toolCallId"), {})
            x.update({k: v for k, v in u.items() if v is not None})
            if x.get("status") in ("completed", "failed"):
                calls.pop(u.get("toolCallId"), None)
                r = x.get("rawInput") if isinstance(x.get("rawInput"), dict) else {}
                if x["status"] == "completed" and x.get("kind") == "execute":
                    o = x.get("rawOutput")
                    o = o if isinstance(o, str) else json.dumps(o, ensure_ascii=False).replace("\\n", "\n") if o else \
                        "\n".join(str((y.get("content") or {}).get("text") or "") for y in x.get("content") or [] if isinstance(y, dict) and isinstance(y.get("content"), dict))
                    trk_seen(s, u.get("toolCallId"), r.get("CommandLine") or r.get("command") or r.get("cmd") or x.get("title"), o, r.get("toolSummary"), cwd=r.get("Cwd"))
    while len(calls) > 200:
        calls.pop(next(iter(calls)))


def trk_card(s):
    ask = getattr(s, "_trk_ask", "") or ""
    return {"target": s.target, "engine": s.engine, "acct": s.acct, "chat": s.native_id, "sid": s.id, "cwd": s.cwd, "_model": s.model,
            "turn": getattr(s, "_trk_turn", None) or s.id, "ask": ask, "lang": "zh" if re.search(r"[一-鿿]", ask) else "en"}


def trk_seen(s, tool, cmd, out, desc="", bg=False, cwd=None):
    """一条命令跑完（或转到后台）：里面启动了后台任务就先记下，观察期过后还在跑的才建卡片。"""
    cmd = trk_unwrap(cmd)
    if not cmd.strip() or not (bg or "&" in cmd or re.search(r"tmux|sbatch|docker|systemd-run", cmd) or "in background with ID" in str(out or "")[:300]):
        return
    jobs = trk_find(cmd, str(out or "")[-20000:], cwd or s.cwd or "~", desc, bg)
    if not jobs:
        return
    now = time.time()
    for j in jobs:
        j.update(id="j" + uuid.uuid4().hex[:7], tool=str(tool or "")[:80], state="running", started=now)
    card = trk_card(s)
    if card["turn"] in trk_muted:
        return
    with trk_lock:
        trk_pending.append({"due": now + TRK_GRACE, "card": card, "jobs": jobs})


def trk_task_over(tool, state):
    hit = None
    with trk_lock:
        for j in [j for p in trk_pending for j in p["jobs"]]:
            if j.get("tool") == tool and j.get("bg"):
                j["state"] = state
        for t in trackers.values():
            for j in t.get("jobs") or []:
                if j.get("tool") == tool and j.get("bg") and (j.get("state") in TRK_LIVE or j.get("state") == "ended"):
                    hit = t
    if hit:
        trk_poll([hit])   # 先把最后几行输出读回来，再记结果
        with trk_lock:
            for j in hit["jobs"]:
                if j.get("tool") == tool and j.get("bg"):
                    j["state"], j["finished"] = state, j.get("finished") or time.time()
            trk_settle(hit)
        trk_save()


def trk_same(a, b):
    """同一个任务又启动了一次（同一个日志 / 单元 / 容器…，或同名而且上一次已经结束）：替换，不另加一行。"""
    if any(a.get(k) and a.get(k) == b.get(k) for k in ("log", "unit", "docker", "tmux", "slurm", "pid")):
        return True
    return a.get("title") == b.get("title") and a.get("state") in TRK_OVER


def trk_join(card, jobs):
    """放进哪张卡片：同一个请求 → 同一张；和正在跑的有共同的关键词 → 同一张；完全不相干 → 新卡片。返回卡片。"""
    words = trk_words(*[x for j in jobs for x in (j.get("title"), j["command"])]) - trk_words(card["cwd"], HOME)
    now = time.time()
    with trk_lock:
        mine = sorted((t for t in trackers.values() if t.get("sid") == card["sid"] or (card["chat"] and t.get("chat") == card["chat"])),
                      key=lambda t: -(t.get("updated") or 0))
        live = [t for t in mine if t.get("state") in TRK_LIVE]
        real = [j for j in jobs if not j.get("wait")]
        t = next((t for t in mine if t.get("turn") == card["turn"]), None) or next((t for t in live if words & set(t.get("words") or ())), None)
        if not real:   # 只是在等别的任务：已经有卡片在跑就不用再显示
            if live:
                return None
            real = jobs[:1]
        if not t:
            t = {"id": uuid.uuid4().hex[:10], **card, "title": "", "state": "running", "created": now, "started": min(j["started"] for j in real), "jobs": [], "words": [], "auto": True}
            trackers[t["id"]] = t
        for j in real:
            t["jobs"] = [x for x in t["jobs"] if not trk_same(x, j) and not (x.get("wait") and not j.get("wait"))] + [j]
        while len(t["jobs"]) > 12:   # 太多了：先去掉最早结束的
            t["jobs"].remove(next((x for x in t["jobs"] if x.get("state") in TRK_OVER), t["jobs"][0]))
        t["words"] = sorted(set(t.get("words") or ()) | words)[:300]
        t["turn"], t["chat"], t["updated"] = card["turn"], card["chat"] or t.get("chat"), now
        if not t.get("named"):
            ask = t.get("ask") or ""   # 一个任务用它自己的名字；几个任务合在一起用当时的请求
            t["title"] = t["jobs"][0]["title"] if len(t["jobs"]) == 1 or len(ask) < 4 or ask.startswith("/") else ask[:60] + ("…" if len(ask) > 60 else "")
        trk_settle(t)
        return t


def trk_admit():
    """观察期到了：还在跑的进卡片；已经结束的（几秒就完的小命令）不显示。"""
    now = time.time()
    with trk_lock:
        due = [p for p in trk_pending if p["due"] <= now]
        trk_pending[:] = [p for p in trk_pending if p["due"] > now]
    by = {}
    for p in due:
        by.setdefault(p["card"]["target"], []).append(p)
    for target, ps in by.items():
        try:
            res = trk_read(target, [j for p in ps for j in p["jobs"]])
        except Exception:
            res = None   # 机器一时连不上：先放进卡片，之后再读
        for p in ps:
            if res is not None:
                for j in p["jobs"]:
                    if j["state"] not in TRK_OVER:
                        trk_apply(j, res.get(j["id"]) or {}, now)
            jobs = [j for j in p["jobs"] if j["state"] not in TRK_OVER]
            if jobs and p["card"]["turn"] not in trk_muted:
                trk_join(p["card"], jobs)
    if due:
        trk_save()


# ---------------------------------------------------------------- 对话里的网页自动转发
#
# 助手常把临时网页开在会话所在的机器上（http://127.0.0.1:12432/、http://10.x.x.x:12432/），别的设备打不开。
# 回复里出现这种网址时，请面板（spark_ports.py）转发成 https://<这台 Spark>.ts.net:端口/，页面再把链接换过去。
DASH = os.environ.get("SPARK_DASHBOARD_URL") or "http://127.0.0.1:11010"
LINK_RX = re.compile(r"http://(?:localhost|[\w.-]+|\[::1?\]):\d{2,5}(?=[/\s?#)\]\"'`*<>，。；、）]|$)")


def link_observe(s, ev):
    if ev.get("spark_history") or s.ephemeral:
        return
    ty, text = ev.get("type"), ""
    if ty == "assistant":
        text = "\n".join(str(b.get("text") or "") for b in (ev.get("message") or {}).get("content") or [] if isinstance(b, dict) and b.get("type") == "text")
    elif ev.get("method") == "item/completed":
        it = (ev.get("params") or {}).get("item") or {}
        text = it.get("text") or "" if it.get("type") == "agentMessage" else ""
    elif ty == "session.text.ended":
        text = (ev.get("data") or {}).get("text") or ""
    elif ty == "acp" and (ev.get("update") or {}).get("sessionUpdate") == "agent_message_chunk":
        s._link_buf = (getattr(s, "_link_buf", "") + str(((ev["update"].get("content") or {}).get("text")) or ""))[-60000:]
    elif ty == "spark_acp_done":
        text, s._link_buf = getattr(s, "_link_buf", ""), ""
    urls = list(dict.fromkeys(LINK_RX.findall(text)))[:8] if "http://" in text else []
    if urls:
        threading.Thread(target=link_forward, args=(s, urls), daemon=True).start()


def link_forward(s, urls):
    for u in urls:
        for wait in (0, 4):   # 刚启动的网页可能还没开始监听：过几秒再试一次
            time.sleep(wait)
            try:
                rq = urllib.request.Request(DASH + "/api/ports/open", json.dumps({"target": s.target, "url": u + "/", "auto": True}).encode(), {"X-Spark": "1", "Content-Type": "application/json"})
                with urllib.request.urlopen(rq, timeout=60) as r:
                    d = json.load(r)
            except (OSError, ValueError):
                continue
            if d.get("forwarded"):
                s.emit({"type": "spark_forward", "from": u, "url": d["base"]})
                break


# ---- 读进度

def trk_read(target, jobs):
    keys = TRK_SRC + ("cwd", "bars", "done", "fail", "cursor", "pstart", "user")
    req = {"items": [{"id": j["id"], **{k: j[k] for k in keys if j.get(k) is not None}, "watch": ("soft" if re.search(r"\bsudo\b", j.get("command") or "") else True) if not j.get("bars") or j.get("out") else False, "auto": not j.get("bars")} for j in jobs]}
    return hist_json(target, "track-read", input=json.dumps(req), timeout=60).get("items") or {}


def trk_apply(j, r, now):
    j["lines"], j["missing"] = r.get("lines") or j.get("lines") or [], bool(r.get("missing"))
    for a, b in (("mtime", "mtime"), ("cursor", "cursor"), ("pstart", "pstart")):
        if r.get(a) is not None:
            j[b] = r[a]
    if r.get("reset"):   # 日志被重写：新的一轮，旧的进度不算数
        j["values"], j["prog"], j["hist"] = {}, {}, []
    vals = j.setdefault("values", {})
    for b in j.get("bars") or []:
        v = (r.get("bars") or {}).get(b["id"])
        if v and any(x is not None for x in v.values()):
            v.pop("series", None)
            vals[b["id"]] = v
    if r.get("prog"):
        j["prog"] = {**({"metric": j["prog"]["metric"]} if (j.get("prog") or {}).get("metric") else {}), **r["prog"]}
    alive, sl, end = r.get("alive"), (r.get("slurm") or "").upper(), r.get("exit")
    quiet = now - max(j.get("mtime") or 0, j.get("started") or now)
    pct = trk_job_view({**j, "state": "running"}).get("pct")
    if r.get("done"):
        st = "done"
    elif sl:
        st = "running" if sl in ("RUNNING", "PENDING", "CONFIGURING", "COMPLETING") else "done" if sl.startswith("COMPLETED") else "failed"
    elif alive is True:
        st = "running"
    elif alive is False:   # 退出了：有退出码按退出码；没有就看最后几行有没有报错、进度走没走满；都看不出来只说"已结束"
        full = pct is not None and ((j.get("prog") or {}).get("cur") or 0) >= ((j.get("prog") or {}).get("total") or 1e18) or (pct or 0) >= .999
        st = end or ("failed" if r.get("fail") or r.get("err") else "done" if full else "ended")
    elif r.get("fail"):
        st = "failed"
    elif r.get("missing"):
        st = "waiting" if quiet < 1800 else "ended"
    else:
        st = "running" if quiet < 900 else "stalled" if quiet < 6 * 3600 else "ended"
    j["err"] = (r.get("fail") or r.get("err")) if st == "failed" else None
    if st in TRK_OVER and j.get("state") not in TRK_OVER:
        j["finished"] = now
    elif st in TRK_LIVE:
        j.pop("finished", None)
    j["state"] = st
    if pct is not None and st in TRK_LIVE:
        h = j.get("hist") or []
        if h and pct < h[-1][1]:
            h = []
        j["hist"] = [x for x in h + [[now, pct]] if now - x[0] < 1800][-40:]


def trk_settle(t):
    """卡片的状态由任务决定；常驻服务只有在没有别的任务时才算数。"""
    jobs = t.get("jobs") or []
    work = [j for j in jobs if not j.get("service")] or jobs
    if not work:
        return
    sts = [j.get("state") for j in work]
    live = [x for x in sts if x in TRK_LIVE]
    st = ("running" if "running" in live else live[0]) if live else "failed" if "failed" in sts else "done" if all(x == "done" for x in sts) else "ended"
    if st in TRK_OVER:
        if t.get("state") not in TRK_OVER or not t.get("finished"):
            t["finished"] = max([j.get("finished") or 0 for j in work]) or time.time()
    else:
        t.pop("finished", None)
    t["state"] = st


def trk_poll(cards, force=False):
    with trk_poll_lock:
        by = {}
        for t in cards:
            by.setdefault(t["target"], []).append(t)
        for target, ts in by.items():
            with trk_lock:
                jobs = [(t, j) for t in ts for j in t.get("jobs") or [] if (force or j.get("state") in TRK_LIVE) and any(j.get(k) for k in TRK_SRC)]
            if not jobs:
                continue
            try:
                res = trk_read(target, [j for _, j in jobs])
            except Exception as e:
                for t in ts:
                    t["poll_error"] = str(e)[:200]
                continue
            now = time.time()
            with trk_lock:
                for t, j in jobs:
                    if j["id"] in res and (force or j.get("state") in TRK_LIVE):
                        was = j.get("state")
                        trk_apply(j, res[j["id"]], now)
                        if force and was in ("done", "failed") and j["state"] == "ended":
                            j["state"] = was   # 已经知道的结果不要被"看不出来"盖掉
                for t in ts:
                    t.pop("poll_error", None)
                    t["polled"] = t["updated"] = now
                    trk_settle(t)
    trk_save()


def trk_poller():
    last = 0
    while True:
        time.sleep(min(TRK_GRACE, 5))
        try:
            if trk_pending:
                trk_admit()
            now = time.time()
            if now - last < TRK_POLL:
                continue
            last = now
            live = [t for t in list(trackers.values()) if any(j.get("state") in TRK_LIVE for j in t.get("jobs") or []) and now - t.get("created", now) < 14 * 86400]
            if live:
                trk_poll(live)
            with trk_lock:   # 自动建的卡片结束 7 天后自己清掉
                old = [i for i, t in trackers.items() if t.get("auto") and t.get("state") in TRK_OVER and now - (t.get("finished") or now) > 7 * 86400
                       and not any(j.get("state") in TRK_LIVE for j in t.get("jobs") or [])]
                for i in old:
                    trackers.pop(i)
            if old:
                trk_save()
        except Exception as e:
            print("trackers:", repr(e)[:300], file=sys.stderr, flush=True)


# ---- 用户自己说想看什么：请助手挑一个模板、填规则

TRK_PROMPT = """You set up a minimal progress display for a background job. Spark polls it every 15 s (read-only: it tails a log file or a
tmux pane and applies your regular expressions). The display shows ONE main progress and at most ONE number. Keep it that simple.

Pick the main progress from these templates (or null if the output has no progress; then Spark shows "running" and the last line):
- "fraction": "regex" with 2 groups (current, total), or 1 group plus a fixed "total". Overall progress, e.g. epochs "Epoch 3/10".
- "percent": "regex" with 1 group = a percentage 0-100.
- "counter": counts how many lines match "regex" toward a known "total".
- "stages": ordered phases, "stages": [{{"label": "...", "regex": "..."}}]; a phase is reached once its regex appears in the log.
The optional number is a "metric" (loss, accuracy, throughput): "regex" with 1 group.
Regexes are Python `re`, applied to the log with ANSI codes removed and carriage returns turned into newlines; the LAST match wins.
Do not invent formats that cannot appear in the log.

Answer with ONE JSON object only:
{{"job": number of the job below this is about (1 if there is only one or none),
  "title": "short plain name of the job (in {lang})",
  "source": {{"log": "absolute path of the log file, or null", "tmux": "tmux session name, or null", "pid": process id or null,
             "match": "a distinctive substring of the job's command line to find its process, or null", "slurm": "job id or null"}},
  "main": {{"kind": "...", "label": "one or two plain words (in {lang})", "regex": "...", "total": null, "stages": null}} or null,
  "metric": {{"label": "...", "regex": "..."}} or null,
  "done": "regex of a line that means the job finished successfully, or null",
  "fail": "regex of a line that means the job failed, or null"}}

{hint}Working directory: {cwd}
{jobs}
{ctx}Files and tmux panes Spark could read now (tails):
{probe}
"""


def trk_candidates(jobs):
    paths, tmux = [], []
    for j in jobs:
        paths += [j[k] for k in ("log", "out") if j.get(k)]
        tmux += [j["tmux"]] if j.get("tmux") else []
        for rx in (r"(?:\d?>>?|\btee(?:\s+-a)?)\s*([~\w./+@-]+)", r"((?:~|/)[\w./+@-]+\.(?:log|out|txt|output|err))\b"):
            paths += [m.group(1).rstrip(".,;:)'\"") for m in re.finditer(rx, f"{j.get('command')}\n{j.get('output')}")]
    return [p for p in dict.fromkeys(paths) if p and not p.startswith(("/dev/", "&"))][:8], list(dict.fromkeys(tmux))[:4]


def trk_validate(d):
    if not isinstance(d, dict):
        raise ValueError("not an object")
    src = d.get("source") if isinstance(d.get("source"), dict) else {}
    s = {k: str(src[k])[:300] for k in ("log", "tmux", "match", "slurm") if src.get(k) not in (None, "", "null")}
    try:
        s["pid"] = int(src["pid"])
    except (KeyError, TypeError, ValueError):
        pass
    bars = []
    for b in (d.get("main"), {**d["metric"], "kind": "metric"} if isinstance(d.get("metric"), dict) else None):
        if not isinstance(b, dict) or b.get("kind") in (None, "alive"):
            continue
        k = b["kind"]
        if k not in TRK_KINDS:
            raise ValueError(f"unknown kind {k}")
        x = {"id": f"b{len(bars)}", "kind": k, "label": str(b.get("label") or k)[:24]}
        if b.get("total") not in (None, "", "null"):
            x["total"] = float(b["total"])
        if k == "stages":
            x["stages"] = [{"label": str(y.get("label") or "")[:40], "regex": str(y.get("regex") or "(?!)")} for y in (b.get("stages") or [])[:12] if isinstance(y, dict)]
            for y in x["stages"]:
                re.compile(y["regex"])
            if not x["stages"]:
                raise ValueError("stages needs stages")
        else:
            if not b.get("regex"):
                raise ValueError(f"{x['label']} needs a regex")
            need = 2 if k == "fraction" and not x.get("total") else 0 if k == "counter" else 1
            if re.compile(b["regex"]).groups < need:
                raise ValueError(f"regex for {x['label']} needs {need} group(s)")
            x["regex"] = b["regex"]
        bars.append(x)
    out = {"title": str(d.get("title") or "")[:80], "source": s, "bars": bars, "job": d.get("job")}
    for k in ("done", "fail"):
        if d.get(k) not in (None, "", "null"):
            re.compile(d[k])
            out[k] = str(d[k])
    return out


def trk_design(t, hint, ctx=""):
    """按用户说的重新设置。一直保留现在的显示，新规则可用才替换；失败只提示。"""
    try:
        jobs = t.get("jobs") or []
        paths, tmux = trk_candidates(jobs + [{"command": hint}])
        try:
            probe = hist_json(t["target"], "track-read", input=json.dumps({"probe": {"paths": paths, "tmux": tmux, "cwd": t["cwd"]}}), timeout=60)
        except Exception:
            probe = {}
        pv = [f"--- file {p}: " + ("(does not exist)" if v is None else f"{v['size']} bytes, modified {int(time.time() - v['mtime'])} s ago\n{v['tail']}") for p, v in (probe.get("files") or {}).items()]
        pv += [f"--- tmux session {n}: " + ("(not found)" if v is None else "\n" + v) for n, v in (probe.get("tmux") or {}).items()]
        prompt = TRK_PROMPT.format(lang="Simplified Chinese" if t.get("lang") == "zh" else "English", cwd=t["cwd"], hint=f"What the user wants to see: {hint}\n" if hint else "",
                                   jobs="\n".join(f"Job {i + 1} ({j.get('title')}):\n```\n{j.get('command')}\n```\nTool output:\n```\n{(j.get('output') or '(none)')[-2000:]}\n```" for i, j in enumerate(jobs)),
                                   ctx=f"What the agent said about it:\n{ctx}\n" if ctx else "", probe="\n".join(pv) or "(none found)")
        spec = err = None
        for _ in range(2):
            reply = llm_once(t["target"], t["engine"], t["acct"], t["cwd"], t.get("_model"),
                             prompt if not err else prompt + f"\n\nYour previous answer was invalid ({err}). Answer with the JSON object only.", timeout=300)
            try:
                spec = trk_validate(parse_json_reply(reply))
                break
            except (ValueError, TypeError, KeyError, re.error) as e:
                err = str(e)[:200]
        if not spec:
            raise ValueError(f"the agent's answer could not be used ({err})")
        with trk_lock:
            if not jobs:
                if not spec["source"]:
                    raise ValueError("could not tell which log or process to follow")
                jobs = t["jobs"] = [{"id": "j" + uuid.uuid4().hex[:7], "title": spec["title"], "command": "", "cwd": t["cwd"], "state": "running", "started": time.time()}]
            n = spec["job"] if isinstance(spec["job"], int) and 1 <= spec["job"] <= len(jobs) else 1
            j = jobs[n - 1]
            src = spec["source"]
            if any(j.get(k) for k in ("out", "unit", "docker", "pid", "slurm", "tmux")):   # 已经有可靠的办法知道它在不在跑：只换日志
                src = {k: v for k, v in src.items() if k == "log"}
            j.update(**src, bars=spec["bars"], done=spec.get("done"), fail=spec.get("fail"), values={}, hist=[], cursor=None, prog={})
            j.pop("service", None) if spec["bars"] else None
            t["pin"] = j["id"]
            if spec["title"]:
                t["title"], t["named"] = spec["title"], True
            t.pop("redesign_error", None)
            t.pop("error", None)
            if t["state"] == "designing":
                t["state"] = "running"
        trk_poll([t], force=True)
    except Exception as e:
        if t.get("jobs"):
            t["redesign_error"] = str(e)[:300]
        else:
            t["state"], t["error"], t["finished"] = "failed", str(e)[:300], time.time()
    finally:
        t.pop("redesigning", None)
        t["updated"] = time.time()
        trk_save()


def track_start(body):
    """手动追踪（/track，或还没更新的 app）：已经在追踪的直接返回那张卡片。"""
    s = sessions.get(body.get("sid") or "")
    if not s:
        raise ValueError("open this chat first")
    cmd, out, tool = str(body.get("command") or "")[:4000], str(body.get("output") or "")[-6000:], str(body.get("tool") or "")[:80]
    hint = " ".join(str(body.get("hint") or "").split())[:1000]
    if not cmd.strip() and not hint:
        raise ValueError("nothing to track")
    card, now = {**trk_card(s), "lang": "zh" if body.get("lang") == "zh" else "en"}, time.time()
    trk_muted.discard(card["turn"])
    with trk_lock:
        t = next((t for t in trackers.values() if tool and any(j.get("tool") == tool for j in t.get("jobs") or [])), None)
        if not t and cmd.strip():
            jobs = next((p["jobs"] for p in trk_pending if tool and any(j.get("tool") == tool for j in p["jobs"])), None)
            if jobs:
                trk_pending[:] = [p for p in trk_pending if p["jobs"] is not jobs]
            else:
                jobs = trk_find(cmd, out, s.cwd or "~", "", "Output is being written to" in out) or \
                    [{"command": cmd, "output": out, "cwd": s.cwd, "title": trk_title(cmd) or "Background job", "log": trk_log(cmd, s.cwd or "~", {"HOME": "~"})}]
                for j in jobs:
                    j.update(id="j" + uuid.uuid4().hex[:7], tool=tool, state="running", started=now)
            for j in jobs:
                j.pop("wait", None)   # 用户点名要看的：是等待循环也照样显示
            t = trk_join(card, jobs)
        elif not t:
            t = {"id": uuid.uuid4().hex[:10], **card, "title": hint[:60], "state": "designing", "created": now, "started": now, "updated": now, "jobs": [], "words": []}
            trackers[t["id"]] = t
        if hint and not t.get("redesigning"):
            t["redesigning"] = True
            threading.Thread(target=trk_design, args=(t, hint, str(body.get("context") or "")[-3000:]), daemon=True).start()
        elif not hint:
            threading.Thread(target=trk_poll, args=([t],), daemon=True).start()
    trk_save()
    return trk_public(t)


def track_edit(tid, action, body=None):
    t = trackers.get(tid)
    if not t:
        raise ValueError("no such tracker")
    if action == "redesign":
        if t.get("redesigning"):
            raise ValueError("already working on it")
        t["redesigning"] = True
        t.pop("redesign_error", None)
        threading.Thread(target=trk_design, args=(t, str((body or {}).get("hint") or "")[:1000]), daemon=True).start()
        return trk_public(t)
    if action == "remove":
        with trk_lock:
            trackers.pop(tid, None)
            if t.get("state") in TRK_LIVE and t.get("turn"):
                trk_muted.add(t["turn"])
        trk_save()
        return {"ok": True}
    if action == "refresh":
        trk_poll([t], force=True)
    return trk_public(t)


def ctx_slug(title, i):
    """文件名：保留字母数字与中日韩文字（去掉冒号后的副标题），带序号防重名。"""
    t = re.split(r"[:：]", title or "", maxsplit=1)[0]
    s = re.sub(r"[^a-z0-9\u3040-\u30ff\u4e00-\u9fff\uac00-\ud7af]+", "-", t.lower()).strip("-")[:40].strip("-")
    return f"{i:02d}-{s}" if len(s) >= 2 else f"topic-{i}"


def wait_session(s, timeout=900, need_turn=True):
    """等新建的会话拿到原生 id，并（need_turn 时）等第一轮结束。"""
    end, seen_run = time.time() + timeout, False
    while time.time() < end:
        if s.status in ("running", "waiting"):
            seen_run = True
        if s.status == "waiting" and need_turn:  # 不该有工具确认：拒掉
            for rid in list(s.pending):
                try:
                    s.control({"action": "permission", "request_id": rid, "decision": "deny", "message": "No tools for this message."})
                except Exception:
                    pass
        if s.native_id and (not need_turn or (seen_run and s.status == "idle")):
            return True
        if s.status in ("error", "disconnected"):
            raise RuntimeError(s.error or "the new chat stopped")
        time.sleep(0.5 if not need_turn else 1)
    return bool(s.native_id)

# ---- 临时提问：在项目里随手问几句，不进对话列表；关掉（或页面关了 20 分钟没人看）后连引擎自己的记录一起删
EPH_FILE = os.path.join(STATE, "ephemeral.json")   # 等着删的：[{target, engine, acct, id}]（删失败 / 服务重启时下次再删）
EPH_IDLE = 20 * 60
eph_lock = threading.Lock()


def ephemeral_ids(target, engine):
    out = {x.native_id for x in live_sessions() if x.ephemeral and x.native_id and x.target == target and x.engine == engine}
    with eph_lock:
        out |= {d["id"] for d in read_json(EPH_FILE, []) if d.get("target") == target and d.get("engine") == engine}
    return out


def _eph_edit(d, add):
    with eph_lock:
        lst = [x for x in read_json(EPH_FILE, []) if not (x.get("id") == d["id"] and x.get("engine") == d["engine"] and x.get("target") == d["target"])]
        write_json(EPH_FILE, lst + ([d] if add else []))


def _eph_delete(d):
    try:
        delete_history(d["target"], d["engine"], d["id"], d.get("acct") or "")
    except ValueError as e:
        if "not found" not in str(e):
            return False
    except Exception:
        return False
    _eph_edit(d, False)
    return True


def ephemeral_drop(s):
    """关掉临时提问：先记下要删（列表里马上消失），结束进程后删掉引擎的记录。"""
    d = {"target": s.target, "engine": s.engine, "acct": s.acct, "id": s.native_id} if s.native_id else None
    if d:
        _eph_edit(d, True)
    save_index()

    def go():
        try:
            s.close()
        except Exception:
            pass
        if d:
            for wait in (1, 5, 30):  # Claude 进程退出 / Codex 退订后记录才放开
                time.sleep(wait)
                if _eph_delete(d):
                    break
    threading.Thread(target=go, daemon=True).start()


def ephemeral_reaper():
    while True:
        time.sleep(60)
        try:
            for x in read_json(EPH_FILE, []):   # 之前没删掉的
                if x.get("id") and not any(y.native_id == x["id"] for y in live_sessions()):
                    _eph_delete(x)
            now = time.time()
            for s in [x for x in live_sessions() if x.ephemeral]:
                # 没人看：空闲 / 等授权 20 分钟后删（等授权没人能批，留着没用）；还在跑的，最后一个人离开 1 小时后中断并删除
                idle = now - (s.seen if s.status == "running" else max(s.seen, s.updated))
                if s.watch <= 0 and idle > (3 * EPH_IDLE if s.status == "running" else EPH_IDLE):
                    unregister(s)
                    ephemeral_drop(s)
        except Exception:
            pass


def close_session(s):
    try:
        s.close()
    finally:
        unregister(s)
        save_index()

def start_chat(target, engine, acct_dir, cwd, model, title, text, keep_open=False, timeout=900, mode=None, effort=None, need_turn=True):
    """新建一个真实的对话并发第一条消息（need_turn 时等它回答完）。返回 (会话, 原生 id)；keep_open=False 时随后在 Spark 里关掉（记录保留）。"""
    ok = ENGINE_MODES[engine]
    if not mode or (ok is not None and mode not in ok) or not re.fullmatch(r"[\w-]{1,40}", mode):
        mode = DEFAULT_MODE[engine]
    s = ENGINES[engine](engine, target, cwd, model, mode, title, effort if effort_ok(effort) else None)
    s.acct = acct_dir
    with slock:
        sessions[s.id] = s
    try:
        s.start(None)
        s.send(text)
        wait_session(s, timeout, need_turn)
        if not s.native_id:
            raise RuntimeError("the new chat did not start")
        s.title = title
        s.rename(title)
    except Exception:
        close_session(s)
        raise
    if not keep_open:
        close_session(s)
    return s, s.native_id



def chats_md_block(project, topics, date, report):
    """CHATS.md 受管理段落：话题对话 + 各自的助手上下文文件；完整的索引在报告附录里。"""
    out = [f"## {project}: chat index", "", f"_Generated by Spark Agents on {date}. The write-up is in [{report}]({report}); each topic chat "
           f"below starts with its report section and the detailed agent context (also in {CONTEXT_DIR}/). The original chats are in the "
           f"Archive (reason: merged)._", ""]
    for t in topics:
        nc = t.get("chat") or {}
        out.append(f"- {chat_link(nc['engine'], nc['id'], t['title']) if nc.get('id') else md_cell(t['title'])}"
                   f" · {ENGINE_NAME.get(nc.get('engine'), '')} · {len(t.get('segments') or [])} part(s)"
                   + (f" · context: [{t['context']}]({t['context']})" if t.get("context") else ""))
    return "\n".join(out).rstrip() + "\n"


def project_chats(target, path, fresh=True):
    """一个项目（文件夹）里这台机器上所有助手 / 账户的对话（合并整理的选择列表）。
    返回 (没归档的对话, 以前合并时归档的原对话 reason=merged, 错误)。"""
    if target != "local":
        server(target)
    home = target_home(target)
    path = norm_path(path, home)
    meta = read_json(META_FILE, {}).get(target) or {}
    scope = archive_scope(target)
    res, errors = {}, []

    def one(ea):
        try:
            res[ea] = history(target, ea[0], fresh, ea[1])  # 选择列表要准：重新取；开始合并时用缓存（点了马上有反应）
        except Exception as e:
            errors.append({"engine": ea[0], "error": str(e)[-200:]})
    ts = [threading.Thread(target=one, args=(ea,), daemon=True) for ea in scope]
    [t.start() for t in ts]
    [t.join(120) for t in ts]
    rows, origs, seen = [], [], set()
    allc = [(ea, c) for ea in scope for c in chats_for(target, ea[0], ea[1], res.get(ea, []), home, meta)]
    rep_, _, gmap = project_group_of(target, path, [c["cwd"] for _, c in allc if c["cwd"]])  # 同一个项目的其他写法（软链接 / 共享的同名项目）
    for ea, c in allc:
        if gmap.get(c["cwd"], c["cwd"]) != rep_ or not c["id"] or (c["engine"], c["id"]) in seen:
            continue
        if c["archived"] and c.get("reason") != "merged":
            continue
        seen.add((c["engine"], c["id"]))
        (origs if c["archived"] else rows).append(c)
    rows.sort(key=lambda c: -c["mtime"])
    origs.sort(key=lambda c: -c["mtime"])
    return rows, origs, errors

def last_excluded(target, path):
    """这个项目上一次完成的合并里被判为无关的对话：{key: {reason, category}}（选择界面里提示，可以选择"仍然合并"）。"""
    js = [j for j in Job.jobs.values() if j.data.get("kind") == "merge" and j.data.get("target") == target
          and (j.data.get("params") or {}).get("path") == path and j.data.get("state") == "done"]
    if not js:
        return {}
    j = max(js, key=lambda j: j.data.get("created") or 0)
    return {k: {"reason": c.get("reason") or "", "category": c.get("category") or "", "job": j.id}
            for c in j.data.get("chats") or [] if c.get("relevant") is False for k in [c["key"]] + [m["key"] for m in c.get("members") or []]}



def thread_groups(picks):
    """选中的对话里同一个共享话题（thread）的成员合成一个输入（按加入先后，起点在前）。-> [[对话]]。"""
    by, out = {}, []
    for c in picks:
        tid = c.get("thread")
        if tid and tid in by:
            by[tid].append(c)
            continue
        g = [c]
        if tid:
            by[tid] = g
        out.append(g)
    for g in out:
        g.sort(key=lambda c: c.get("joined") or 0)
    return out


def _job_chat(g):
    c = g[0]
    ent = {"key": chat_key(c["engine"], c["account"], c["id"]), "engine": c["engine"], "account": c["account"], "acct": c["_acct"],
           "id": c["id"], "title": c["title"], "mtime": max(x["mtime"] for x in g), "cwd": c["cwd"], "status": "pending",
           "was_archived": bool(c["archived"]), "native_archived": bool(c.get("native_archived"))}
    if len(g) > 1:
        ent["key"] = "thread:" + c["thread"]
        ent["members"] = [{"key": chat_key(x["engine"], x["account"], x["id"]), "engine": x["engine"], "account": x["account"], "acct": x["_acct"],
                           "id": x["id"], "title": x["title"], "native_archived": bool(x.get("native_archived")), "was_archived": bool(x["archived"])}
                          for x in g]
        ent["title"] = max(g, key=lambda x: x["mtime"])["title"] or c["title"]
    return ent


def merge_start(body):
    target = body.get("target") or "local"
    if target != "local":
        server(target)
    home = target_home(target)
    mode = "split" if body.get("mode") == "split" else "merge"
    path = norm_path((body.get("path") or "").strip(), home)
    if not re.fullmatch(r"/[\w./ +@-]{1,300}", path) or (mode == "merge" and is_unfiled(path, home)):
        raise ValueError("pick a project folder")
    redo = bool(body.get("redo")) and mode == "merge"
    count = count_spec(body.get("count"))
    rows, origs, _ = project_chats(target, path, fresh=False)
    cand = rows + (origs if redo else [])
    if mode == "split":
        src = body.get("chat") or {}
        first = next((c for c in rows if c["engine"] == src.get("engine") and c["id"] == src.get("id")), None)
        if not first:
            raise ValueError("chat not found in this folder")
        pick = [first] + ([c for c in rows if c is not first and first.get("thread") and c.get("thread") == first["thread"]])
        # 正在运行的对话也能拆：读的是它的记录；完成后原对话不归档（还开着），由用户决定
    else:
        want = {(i.get("engine"), i.get("id")) for i in body.get("chats") or [] if isinstance(i, dict)}
        pick = [c for c in cand if (c["engine"], c["id"]) in want and not c["active"]]
        if not pick:
            raise ValueError("select at least one chat that is not open in Spark")
    w = body.get("worker") or {}
    we = w.get("engine")
    if we not in ENGINES or (we == "opencode" and target != "local"):
        raise ValueError("pick an agent for the work")
    wacct = acct_of(we, target, w.get("account"))
    model = (w.get("model") or "").strip() or None
    if model and not re.fullmatch(r"[\w.:\[\]/-]{1,80}", model):
        raise ValueError("invalid model")
    for j in Job.jobs.values():
        if j.data["kind"] == "merge" and j.data["target"] == target and j.data["params"].get("path") == path and j.data["state"] in ("running", "cancelling"):
            raise ValueError("a split or merge is already running for this folder")
    extra = str(body.get("instructions") or "").strip()
    if len(extra) > 4000:
        raise ValueError("requirements are too long (4000 characters max)")
    include = [k for k in body.get("include") or [] if isinstance(k, str) and len(k) < 200][:500]
    # 重新合并：上一次合并出来的对话（没被选作输入的）在成功后归档为 superseded（可恢复）
    want_k = {(c["engine"], c["id"]) for c in pick}
    sup = [c for c in rows if c.get("merged_from") and (c["engine"], c["id"]) not in want_k and not c["active"]] if redo else []
    dest = None
    if mode == "split" and isinstance(body.get("dest"), dict) and (body["dest"].get("path") or "").strip():
        # 拆出来的话题对话放到别的项目（可以是新建的项目 / 文件夹）
        dp = norm_path(body["dest"]["path"].strip(), home)
        if not re.fullmatch(r"/[\w./ +@-]{1,300}", dp):
            raise ValueError("invalid destination folder")
        if dp != path:
            if is_unfiled(dp, home):
                raise ValueError("pick a project folder as the destination")
            project_edit({"target": target, "path": dp, "name": body["dest"].get("name") or "", "create": bool(body["dest"].get("create"))}, "add")
            dest = dp
    proj = (read_json(PROJ_FILE, {}).get(target) or {}).get(path) or {}
    dproj = (read_json(PROJ_FILE, {}).get(target) or {}).get(dest) or {} if dest else {}
    j = Job("merge", target, {"path": path, "name": (dproj.get("name") or short_path(dest, home)) if dest else (proj.get("name") or short_path(path, home)),
                              "dest": dest, "instructions": extra, "redo": redo, "mode": mode,
                              "count": count, "include": include, "source": pick[0]["title"] if mode == "split" else "",
                              "worker": {"engine": we, "acct": wacct, "account": acct_id(we, target, wacct), "model": model}})
    pick.sort(key=lambda c: c["mtime"])  # 最早的在前：段落编号和笔记都按时间顺序
    j.data["chats"] = [_job_chat(g) for g in thread_groups(pick)]
    j.data["supersede"] = [{"key": chat_key(c["engine"], c["account"], c["id"]), "engine": c["engine"], "account": c["account"],
                            "acct": c["_acct"], "id": c["id"], "title": c["title"]} for c in sup]
    for k in (SPLIT_STEPS if mode == "split" else MERGE_STEPS):
        j.step(k, "pending")
    return j.run(run_merge).public()


MERGE_STEPS = ("compact", "split", "filter", "extract", "cluster", "check", "write", "create", "index", "archive")
SPLIT_STEPS = ("compact", "split", "filter", "extract", "cluster", "check", "write", "create", "archive")


def _native_rearchive(target, c, job):
    try:
        CodexServer.get(target, c["acct"]).request("thread/archive", {"threadId": c["id"]}, timeout=60)
        c.pop("native_unarchived", None)
        job.save()
    except Exception as e:
        job.log(f"codex thread/archive {c['id']}: {e}")
    _hist_cache.pop((target, c["engine"], c["acct"]), None)



def with_native_access(target, c, job, fn):
    """Codex 自己归档了的原对话（上一次合并时）：先临时取消归档才能读 / 分叉，读完再归档回去（话题的每个成员都这样处理）。"""
    mem = [m for m in (c.get("members") or [c]) if m["engine"] == "codex" and m.get("native_archived")]
    for m in mem:
        CodexServer.get(target, m["acct"]).request("thread/unarchive", {"threadId": m["id"]}, timeout=60)
        m["native_unarchived"] = True
    if mem:
        job.save()
    try:
        return fn()
    finally:
        for m in mem:
            _native_rearchive(target, m, job)


def input_turns(target, c, job):
    """一个输入（单个对话，或共享话题的几个成员按时间线合在一起）的轮次；同一个任务里只导出一次（不存盘，继续时重新导出）。"""
    hit = job.turns.get(c["key"])
    if hit is not None:
        return hit
    if c.get("members"):
        meta = read_json(META_FILE, {}).get(target) or {}

        def load():
            mem, errs = thread_load(target, None, meta, include=[m["key"] for m in c["members"]])
            if not mem or errs:  # 有成员读不出来：整个话题这次不整理（原件都不归档），可以稍后继续重试
                raise RuntimeError("could not read every agent's part of this topic; nothing from it was used or archived. "
                                   "Continue the job to retry. " + "; ".join(f"{k.split(':', 1)[0]}: {v}" for k, v in errs.items())[:300]
                                   if mem else "; ".join(errs.values()) or "could not read the chats")
            owns = {m["key"]: m["own"] for m in mem}
            return [{**owns[k][i], "who": k.split(":", 1)[0]} for k, i in thread_order(mem)]
        turns = with_native_access(target, c, job, load)
    else:
        turns = with_native_access(target, c, job, lambda: export_turns(target, c["engine"], c["acct"], c["id"], skip_sync=True))
    job.turns[c["key"]] = turns
    return turns


def summarize_input(target, c, worker, job, extra=""):
    """压缩：单个对话且和工作助手同一个助手时先试官方 fork + 压缩；共享话题 / 其他助手的对话：导出文字再让工作助手摘要。"""
    spec = with_extra(MERGE_SPEC, extra)
    err = None
    if not c.get("members") and c["engine"] == worker["engine"]:
        try:
            return with_native_access(target, c, job, lambda: official_summary(target, c["engine"], c["acct"], c["id"], c.get("cwd"),
                                                                               worker.get("model"), spec))
        except JobCancelled:
            raise
        except Exception as e:
            err = str(e)[-200:]
    job.check()
    turns = input_turns(target, c, job)
    s = text_summary(target, worker, turns, c.get("title") or "", c.get("cwd"), job.check, spec)
    return s, ("shared thread export + summary" if c.get("members") else "transcript export + summary") + (f" (official failed: {err})" if err else "")


def par_each(job, items, fn, workers=POOL):
    """并行对每一项做 fn（每项都可重复执行，做完的会自己跳过）；取消时停下。返回 {下标: 异常}。"""
    errs = {}
    if not items:
        return errs
    with ThreadPoolExecutor(max_workers=max(1, min(workers, len(items)))) as ex:
        futs = {ex.submit(fn, it): i for i, it in enumerate(items)}
        for f, i in futs.items():
            try:
                f.result()
            except JobCancelled:
                job.cancelled = True
            except Exception as e:
                errs[i] = e
    job.check()
    return errs


def run_merge(job):
    d, target = job.data, job.data["target"]
    p = d["params"]
    path, worker, extra = p["path"], p["worker"], p.get("instructions") or ""
    out_dir = p.get("dest") or path   # 拆分到别的项目时，新对话和助手上下文放在那里
    mode = p.get("mode") or "merge"
    split = mode == "split"
    spec = p.get("count") or {"mode": "auto"}
    name = p.get("name") or base_name(path)
    chats = d["chats"]
    if not hasattr(job, "turns"):
        job.turns = {}
    date = lambda t: time.strftime("%Y-%m-%d", time.localtime(t or 0))
    llm = lambda prompt: llm_once(target, worker["engine"], worker["acct"], path, worker.get("model"), prompt)
    for c in chats:  # 上次中断时临时取消归档的 Codex 对话：先归档回去
        for m in c.get("members") or [c]:
            if m.get("native_unarchived"):
                _native_rearchive(target, m, job)

    # A：逐个压缩（不改原对话；官方方式优先），并行
    prog = lambda key: f"{sum(1 for x in chats if x.get(key))}/{len(chats)}"
    job.step("compact", "running", prog("summary"))

    def compact(c):
        if c.get("summary"):
            return
        job.check()
        c["status"] = "running"
        c.pop("error", None)
        job.save()
        try:
            c["started"] = time.time()
            c["summary"], c["method"] = summarize_input(target, c, worker, job, extra)
            c["status"] = "done"
        except JobCancelled:
            c["status"] = "pending"
            raise
        except Exception as e:
            c.update(status="error", error=str(e)[-300:])
        job.step("compact", "running", prog("summary"))
    par_each(job, chats, compact)
    ok = [c for c in chats if c.get("summary")]
    job.step("compact", "done" if len(ok) == len(chats) else "partial", f"{len(ok)}/{len(chats)}")
    if not ok:
        raise RuntimeError("no chat could be read and compacted")
    lang = d.get("lang") or dominant_lang([c["title"] for c in ok] + [c["summary"][:4000] for c in ok])
    d["lang"] = lang

    # B：每个对话按话题拆成段落（轮次范围）；很短的对话就是一段
    job.step("split", "running", prog("segments"))
    lim = ""
    if split and spec["mode"] != "auto":
        lo, _ = count_bounds(spec, MAX_TOPICS)
        lim = f"\n- The user wants this chat turned into {count_label(spec)} topic chats in the end: make the segments fine-grained enough for at least {lo}, where the content allows it."

    def segment(c):
        if c.get("segments"):
            return
        job.check()
        try:
            turns = input_turns(target, c, job)
        except JobCancelled:
            raise
        except Exception as e:
            c.update(status="error", error=f"could not read the chat: {str(e)[-250:]}")
            return
        n = len(turns)
        if n == 0:
            c.update(status="error", error="the chat has no turns")
            return
        if n <= 2 and not (split and spec["mode"] != "auto" and n > 1):
            segs = [{"title": c["title"] or "Chat", "turns": [1, n], "summary": _clip_text(c["summary"], 3000)}]
        else:
            try:
                segs = ask_json(target, worker, path, split_prompt(c, turns, name, extra, lang, lim), lambda o: validate_split(o, n),
                                job.check, f"splitting “{c['title']}”")
            except ValueError as e:  # 拆不出来：整个对话算一段（不丢内容）
                job.log(f"split {c['title']}: {e}")
                segs = [{"title": c["title"] or "Chat", "turns": [1, n], "summary": _clip_text(c["summary"], 3000)}]
        c["n_turns"] = n
        c["segments"] = segs
        job.step("split", "running", prog("segments"))
    par_each(job, ok, segment)
    ok = [c for c in ok if c.get("segments")]
    if not ok:
        raise RuntimeError("no chat could be read")
    k = 0
    for c in ok:  # 段落的全局编号（按对话顺序；继续时不变）
        for s in c["segments"]:
            if not s.get("id"):
                k = max([int(x["id"][1:]) for cc in ok for x in cc["segments"] if x.get("id")] + [k]) + 1
                s["id"] = f"s{k}"
    job.save()
    segs = [s for c in ok for s in c["segments"]]
    owner = {s["id"]: c for c in ok for s in c["segments"]}
    job.step("split", "done", f"{len(segs)}")

    def seg_item(s):
        c = owner[s["id"]]
        return {"id": s["id"], "title": s["title"], "chat_title": c["title"], "agent": " + ".join(ENGINE_NAME.get(e, e) for e in chat_engines(c)),
                "date": date(c["mtime"]), "summary": s.get("summary") or "", "turns": s["turns"], "key": c["key"],
                "agent_notes": s.get("agent"), "human_notes": s.get("human")}

    # C：相关性筛选（环境 / 部署 / 工具 / 清理等不进报告；用户的要求优先；"仍然合并"的对话整个保留）
    if not d.get("filtered"):
        job.step("filter", "running")
        inc = set(p.get("include") or [])
        forced = {c["key"] for c in ok if c["key"] in inc or any(m["key"] in inc for m in c.get("members") or [])}
        items = [seg_item(s) for s in segs if owner[s["id"]]["key"] not in forced]
        if split and not extra.strip():  # 拆分单个对话：默认全部保留（话题本身就是用户要的），只有要求里说了才筛
            res = {}
        else:
            fx = extra + ("\n- Keep every part unless the requirements above explicitly ask to drop it." if split else "")
            res = filter_segments(target, worker, path, name, items, job.check, fx, lang) if items else {}
        for s in segs:
            if owner[s["id"]]["key"] in forced:
                s.update(relevant=True, category="forced", reason="")
            else:
                s.update(res.get(s["id"]) or {"relevant": True, "category": "other", "reason": ""})
        for c in ok:  # 对话层面：有一段相关就算相关（会被归档）；全不相关的留在原处
            c["relevant"] = any(s.get("relevant", True) for s in c["segments"])
            bad = [s for s in c["segments"] if s.get("relevant") is False]
            c["category"] = "forced" if c["key"] in forced else (bad[0].get("category") if not c["relevant"] and bad else "")
            c["reason"] = "" if c["relevant"] else "; ".join(dict.fromkeys(s.get("reason") or "" for s in bad))[:300]
        d["filtered"] = True
        job.save()
    rel = [s for s in segs if s.get("relevant", True)]
    job.step("filter", "done", f"{len(rel)}/{len(segs)}")
    if not rel:
        raise RuntimeError("none of these chats is about the project itself; include some of them and run again")

    # D：每个相关段落提取两份笔记（给助手的细节 / 给人看的内容），并行；长段落分块
    prog_x = lambda: f"{sum(1 for s in rel if s.get('extracted'))}/{len(rel)}"
    job.step("extract", "running", prog_x())

    def extract(s):
        if s.get("extracted"):
            return
        job.check()
        c = owner[s["id"]]
        a, b = s["turns"]
        turns = input_turns(target, c, job)[a - 1:b]
        parts = chunk_text(render_turns(turns))
        ags, hus = [], []
        for i, part in enumerate(parts, 1):
            job.check()
            ag, hu = parse_notes(llm(extract_prompt(s, c, part, name, extra, lang, (i, len(parts)) if len(parts) > 1 else None)))
            ags.append(ag)
            hus.append(hu)
        s["agent"] = "\n\n".join(x for x in ags if x) or s.get("summary") or ""
        s["human"] = "\n\n".join(x for x in hus if x) or s.get("summary") or ""
        s["extracted"] = True
        job.step("extract", "running", prog_x())
    errs = par_each(job, rel, extract)
    for i, e in errs.items():  # 提取失败：用段落摘要代替（不丢这一段）
        s = rel[i]
        job.log(f"extract {s['id']}: {e}")
        s.update(agent=s.get("summary") or "", human=s.get("summary") or "", extracted=True, extract_error=str(e)[-200:])
    job.save()
    job.step("extract", "done" if not errs else "partial", prog_x())

    # E：按话题聚类（数量可控）
    order = [s["id"] for s in rel]
    items = [seg_item(s) for s in rel]
    lo, hi = count_bounds(spec, len(rel))
    if not d.get("plan"):
        job.step("cluster", "running")
        if len(rel) == 1:
            s = rel[0]
            pl = {"title": name, "overview": "", "topics": [{"title": s["title"], "kind": "other", "segments": [s["id"]], "scope": ""}]}
        else:
            cap = max(300, min(1800, PROMPT_BUDGET // max(1, len(items))))
            for it in items:  # 给聚类多一点内容：段落摘要 + 给人看的笔记开头
                it["summary"] = (it["summary"] + "\n" + _one_line(it.get("human_notes"), 900)).strip()
            pl, missing = ask_json(target, worker, path, cluster_prompt(items, name, spec, extra, lang, len(ok), split, cap),
                                   lambda o: validate_topics(o, order), job.check, "the topic plan")
            pl["topics"] = assign_missing(pl["topics"], missing, order)
        d["plan"] = {"title": pl["title"] or name, "overview": pl["overview"], "topics": pl["topics"]}
        d.pop("check", None)
        job.save()
    job.step("cluster", "done", f"{len(d['plan']['topics'])}")

    # F：自检：对照用户的要求（有的话请助手逐条核对并修正）和数量 / 覆盖规则（确定性检查，不满足就兜底修正）
    if not d.get("check"):
        job.step("check", "running")
        chk = {"items": [], "repaired": False}
        plan = d["plan"]
        if extra:
            items_c = [seg_item(s) for s in rel]
            try:
                r = ask_json(target, worker, path, check_prompt(plan, items_c, name, spec, extra, lang, split), lambda o: validate_check(o, order),
                             job.check, "the requirement check")
                chk["items"] += [{**x, "source": "agent", "fixed": not x["ok"] and bool(r["plan"])} for x in r["checks"]]
                if r["plan"]:
                    fixed, missing = r["plan"]
                    plan = {"title": fixed["title"] or plan["title"], "overview": fixed["overview"] or plan["overview"],
                            "topics": assign_missing(fixed["topics"], missing, order)}
                    chk["repaired"] = True
            except ValueError as e:
                job.log(f"requirement check: {e}")
                chk["items"].append({"label": "Requirement check", "ok": False, "detail": str(e)[:200], "source": "agent", "fixed": False})
        rules = rule_checks(plan["topics"], order, lo, hi, spec, {s["id"]: owner[s["id"]]["key"] for s in rel}, split)
        if not all(x["ok"] for x in rules):
            topics = assign_missing([dict(t, segments=[x for x in t["segments"] if x in order]) for t in plan["topics"]],
                                    [x for x in order if x not in {y for t in plan["topics"] for y in t["segments"]}], order)
            seen = set()
            for t in topics:  # 重复的段落只留第一次
                t["segments"] = [x for x in t["segments"] if not (x in seen or seen.add(x))]
            topics = [t for t in topics if t["segments"]]
            topics, notes = fit_count(topics, lo, hi, order)
            plan = dict(plan, topics=topics)
            after = rule_checks(topics, order, lo, hi, spec, None, False)
            for x in rules:
                y = next((z for z in after if z["key"] == x["key"]), x)
                x["fixed"] = not x["ok"] and y["ok"]
                if x["fixed"]:
                    x["detail"] = (x["detail"] + " → " if x["detail"] else "") + ("; ".join(notes) or "fixed")
                    x["label"] = y["label"]
                elif not x["ok"]:
                    x["detail"] = (x["detail"] + " · " if x["detail"] else "") + "; ".join(notes)
            chk["repaired"] = chk["repaired"] or any(x.get("fixed") for x in rules)
        chk["items"] += [{**x, "source": "rule"} for x in rules]
        d["plan"] = plan
        d["check"] = chk
        job.save()
    topics = d["plan"]["topics"]
    for i, t in enumerate(topics, 1):
        t.setdefault("key", f"t{i}")
    nbad = sum(1 for x in d["check"]["items"] if not x["ok"] and not x.get("fixed"))
    npend = sum(1 for x in d["check"]["items"] if x.get("pending"))
    job.step("check", "done" if not nbad else "partial", f"{len(d['check']['items']) - nbad - npend}/{len(d['check']['items'])}" + (f" · {npend} after writing" if npend else ""))

    # G：每个话题写两份（并行）：给助手的上下文 / 给人看的报告章节（再检查有没有漏出路径、文件名、命令行参数）
    byid = {s["id"]: s for s in rel}
    prog_w = lambda: f"{sum(1 for t in topics if t.get('human'))}/{len(topics)}"
    job.step("write", "running", prog_w())

    def write(t):
        if t.get("human") and t.get("agent"):
            return
        job.check()
        ss = [dict(seg_item(byid[x]), agent=byid[x].get("agent"), human=byid[x].get("human")) for x in t["segments"] if x in byid]
        if not t.get("agent"):
            size = sum(len(s["agent"] or "") for s in ss)
            if len(ss) == 1:
                t["agent"] = ss[0]["agent"] or ""
            elif size > PROMPT_BUDGET:  # 太长：按时间顺序拼起来（不丢任何细节）
                t["agent"] = "\n\n".join(f"## {s['title']} ({s['chat_title']}, {s['date']})\n\n{s['agent']}" for s in ss)
            else:
                try:
                    t["agent"] = strip_fence(llm(agent_merge_prompt(t, ss, name, extra, lang, all_titles=[x["title"] for x in topics])))
                except JobCancelled:
                    raise
                except Exception as e:
                    job.log(f"agent context {t['title']}: {e}")
                    t["agent"] = "\n\n".join(f"## {s['title']} ({s['chat_title']}, {s['date']})\n\n{s['agent']}" for s in ss)
            job.save()
        if not t.get("human"):
            batches = pack([dict(s, summary=s["human"] or "") for s in ss], PROMPT_BUDGET, cap=40000)
            out, done = [], []
            for k, b in enumerate(batches, 1):
                job.check()
                its = [it for it, _ in b]
                txt = strip_fence(llm(human_prompt(t, its, name, extra, lang, max(n for _, n in b), (k, len(batches), done) if len(batches) > 1 else None,
                                                   [x["title"] for x in topics])))
                if k == 1 and not re.match(r"\s*##\s", txt):
                    txt = f"## {t['title']}\n\n{txt}"
                out.append(txt.strip())
                done += re.findall(r"(?m)^###\s+(.+?)\s*$", txt)
            md = "\n\n".join(out)
            leaks = human_leaks(md)
            if leaks:  # 报告里不该有路径 / 文件名 / 命令行参数：请助手改写一次
                try:
                    fixed = strip_fence(llm(FIX_PROMPT.format(found=", ".join(leaks[:12]), md=md)))
                    if fixed and len(fixed) > len(md) * 0.6:
                        md = fixed
                except JobCancelled:
                    raise
                except Exception as e:
                    job.log(f"leak fix {t['title']}: {e}")
            t["leaks"] = human_leaks(md)
            t["human"] = md
        job.step("write", "running", prog_w())
    errs = par_each(job, topics, write)
    if errs:
        raise RuntimeError("; ".join(f"{topics[i]['title']}: {str(e)[-200:]}" for i, e in errs.items()))
    if not split and not d.get("synth"):
        job.check()
        try:
            d["synth"] = ask_json(target, worker, path, SYNTH_PROMPT.format(req=req_block(extra), project=name, lang=lang_name(lang),
                                                                             sections=_clip_text("\n\n".join(t["human"] for t in topics), 90000)),
                                  validate_synth, job.check, "the report framing")
        except ValueError as e:
            job.log(f"report framing: {e}")
            d["synth"] = {"title": "", "abstract": d["plan"].get("overview") or "", "introduction": "", "conclusion": "", "future_work": []}
        job.save()
    pend = [x for x in d["check"]["items"] if x.get("pending")]
    if pend:  # 写作方面的要求：对照写出来的正文逐条验收（不能判断的标"需复核"，不算通过）
        job.check()
        body = _clip_text("\n\n".join(t.get("human") or "" for t in topics), 90000)
        try:
            r = ask_json(target, worker, path, WRITE_CHECK_PROMPT.format(reqs="\n".join(f"{i + 1}. {x['label']}" for i, x in enumerate(pend)),
                                                                      lang=lang_name(lang), text=body),
                         lambda o: validate_write_check(o, len(pend)), job.check, "the writing check")
            for x, y in zip(pend, r):
                x.pop("pending", None)
                x.update(ok=y["ok"] is True, detail=y["note"] or x.get("detail", ""), **({"review": True} if y["ok"] is None else {}))
        except ValueError as e:
            job.log(f"writing check: {e}")
            for x in pend:
                x.pop("pending", None)
                x.update(ok=False, review=True, detail=L_en_zh("Couldn't be checked automatically; please review", "无法自动核对，请自己复核"))
        job.save()
    leaks = sum(1 for t in topics if t.get("leaks"))
    d["check"]["items"] = [x for x in d["check"]["items"] if x.get("key") != "leaks"] + [{
        "key": "leaks", "label": "Report free of paths, file names and commands", "label_zh": "报告里没有路径、文件名和命令", "ok": not leaks, "source": "rule", "fixed": False,
        "detail": "; ".join(f"{t['title']}: {', '.join(t['leaks'][:3])}" for t in topics if t.get("leaks"))[:300]}]
    job.step("write", "done", f"{len(topics)}/{len(topics)}")

    # H：每个话题建一个真实的对话（工作助手）：助手上下文写进 .spark/context/，开场消息 = 报告章节（可见）+ 助手上下文（隐藏）
    if not d.get("report_name") and not split:
        d["report_name"] = posixpath.basename(hist_json(target, "report-where", path).get("path") or REPORT_FILE)
    prog_c = lambda: f"{sum(1 for t in topics if t.get('chat'))}/{len(topics)}"
    job.step("create", "running", prog_c())
    for i, t in enumerate(topics, 1):
        job.check()
        if t.get("chat"):
            continue
        srcs = [{"key": owner[x]["key"], "title": owner[x]["title"], "agent": " + ".join(ENGINE_NAME.get(e, e) for e in chat_engines(owner[x])),
                 "date": date(owner[x]["mtime"]), "turns": byid[x]["turns"], "part": byid[x]["title"]} for x in t["segments"] if x in byid]
        if not t.get("context"):
            r = hist_json(target, "context-write", out_dir, ctx_slug(t["title"], i),
                          input=context_doc(t["title"], name, date(time.time()), srcs, t["agent"]))
            t["context"] = posixpath.relpath(r["path"], out_dir) if r.get("path", "").startswith(out_dir.rstrip("/") + "/") else r.get("path")
            job.save()
        seed = seed_text(t["title"], t["human"], t["agent"], t["context"], srcs, mode, p.get("source") or "")
        s, nid = start_chat(target, worker["engine"], worker["acct"], out_dir, worker.get("model"), t["title"], seed)
        key = chat_key(worker["engine"], worker["account"], nid)
        t["chat"] = {"engine": worker["engine"], "account": worker["account"], "id": nid, "key": key}
        store_edit(META_FILE, target, key, {"title": t["title"], "merged_from": list(dict.fromkeys(x["key"] for x in srcs)),
                                            "merge_job": job.id, "context": t["context"]})
        job.step("create", "running", prog_c())
    _hist_cache.pop((target, worker["engine"], worker["acct"]), None)
    job.step("create", "done", f"{len(topics)}/{len(topics)}")

    # I：项目根目录的报告 + CHATS.md（拆分单个对话时不改项目报告）
    tops = {}
    for t in topics:
        for x in t["segments"]:
            tops.setdefault(owner[x]["key"], []).append(t["title"])
    d["result"] = d.get("result") or {}
    if not split:
        job.check()
        job.step("index", "running")
        sy = d.get("synth") or {}
        left = [{"chat": owner[s["id"]]["title"], "title": s["title"], "reason": s.get("reason") or s.get("category") or ""}
                for s in segs if s.get("relevant") is False]
        md = assemble_report({"job": job.id, "date": date(time.time()), "lang": lang, "title": sy.get("title") or d["plan"]["title"],
                              "synth": sy, "topics": topics, "left": left, "n_chats": sum(1 for c in ok if c.get("relevant", True)),
                              "chats": [{**c, "date": date(c["mtime"]), "failed": not c.get("segments"), "engines": chat_engines(c),
                                         "topics": list(dict.fromkeys(tops.get(c["key"], [])))} for c in chats]})
        r = hist_json(target, "report-write", path, input=md)
        store_edit(PROJ_FILE, target, path, {"report": r["path"]})
        rn = posixpath.basename(r["path"])
        cm = hist_json(target, "chats-md", path, "Chats", input=chats_md_block(name, topics, date(time.time()), rn))
        d["result"].update(report=r["path"], backup=r.get("backup"), chats_md=cm.get("path"))
        job.step("index", "done", rn)

    # J：原对话归档（reason=merged；Codex 也用官方的 thread/archive，恢复时 unarchive）；全部无关的对话留在原处
    job.step("archive", "running")
    into = {}
    for t in topics:
        for x in t["segments"]:
            into.setdefault(owner[x]["key"], [])
            if t["chat"]["key"] not in into[owner[x]["key"]]:
                into[owner[x]["key"]].append(t["chat"]["key"])
    n = 0
    for c in ok:
        if not c.get("relevant", True) or c["key"] not in into:
            continue
        for m in c.get("members") or [c]:
            if m.get("archived_done"):
                continue
            if any(x.native_id == m["id"] and x.target == target and x.status in LIVE for x in live_sessions()):
                # 还开着的原对话（例如拆分正在用的这个对话）：不归档，只记下拆到了哪里
                store_edit(META_FILE, target, m["key"], {"merged_into": into[c["key"]]})
                d.setdefault("kept_open", []).append(m["key"])
                m["archived_done"] = True
                job.save()
                continue
            f = {"archived": True, "at": time.time(), "reason": "merged", "merged_into": into[c["key"]]}
            if m["engine"] == "codex" and not m.get("native_archived"):
                try:
                    CodexServer.get(target, m["acct"]).request("thread/archive", {"threadId": m["id"]}, timeout=60)
                    f["codex_archived"] = True
                except Exception as e:
                    job.log(f"codex thread/archive {m['id']}: {e}")
            store_edit(META_FILE, target, m["key"], f)
            m["archived_done"] = True
            job.save()
            _hist_cache.pop((target, m["engine"], m["acct"]), None)
        c["archived_done"] = True
        n += 1
    for c in ok:  # 重新合并时整个被判为无关的原对话：放回项目里（不再算"已合并"）
        if c.get("relevant") is False and not c.get("restored"):
            for m in c.get("members") or [c]:
                if not m.get("was_archived"):
                    continue
                if m["engine"] == "codex" and m.get("native_archived"):
                    try:
                        CodexServer.get(target, m["acct"]).request("thread/unarchive", {"threadId": m["id"]}, timeout=60)
                    except Exception as e:
                        job.log(f"codex thread/unarchive {m['id']}: {e}")
                store_edit(META_FILE, target, m["key"], {"archived": False, "at": time.time(), "reason": None, "merged_into": None, "codex_archived": None})
                _hist_cache.pop((target, m["engine"], m["acct"]), None)
            c["restored"] = True
            job.save()
    for x in d.get("supersede") or []:  # 上一次合并出来的对话：归档为 superseded（可恢复）
        if x.get("done"):
            continue
        f = {"archived": True, "at": time.time(), "reason": "superseded"}
        if x["engine"] == "codex":
            try:
                CodexServer.get(target, x["acct"]).request("thread/archive", {"threadId": x["id"]}, timeout=60)
                f["codex_archived"] = True
            except Exception as e:
                job.log(f"codex thread/archive {x['id']}: {e}")
        store_edit(META_FILE, target, x["key"], f)
        x["done"] = True
        job.save()
        _hist_cache.pop((target, x["engine"], x["acct"]), None)
    job.step("archive", "done", f"{n}")
    d["result"].update(topics=len(topics), merged=n, excluded=sum(1 for s in segs if s.get("relevant") is False),
                       failed=len(chats) - len(ok), superseded=len(d.get("supersede") or []), contexts=[t.get("context") for t in topics])


def base_name(p):
    return posixpath.basename(p.rstrip("/")) or p


def report_read(target, path):
    if target != "local":
        server(target)
    path = norm_path(path, target_home(target))
    if not re.fullmatch(r"/[\w./ +@-]{1,300}", path):
        raise ValueError("invalid folder")
    return hist_json(target, "report-read", path, timeout=60)


# ---- 共享项目（Feature 2）：一个话题（thread）的所有成员合成一段对话；换助手时无感地接着说
#
# 每个成员是某个助手里的一个真实对话。成员之间靠交接消息（[Spark handoff] 开头）同步：消息里带
# <!-- spark:sync {"upto": {成员: 已看到的轮数}} -->，据此把各成员自己的轮次排成一条时间线（thread_order）。
# 无感切换时交接内容和用户的消息在同一条消息里（[Spark user message] 之后是用户的原话），不多一轮确认。

SYNC_TAG = re.compile(r"<!-- spark:sync (\{.*?\}) -->")
USER_MARK = "[Spark user message]"


def split_sync(u):
    """-> (是否交接消息, 标签 dict 或 None, 附带的用户消息)。"""
    u = u or ""
    if not u.startswith(SYNC_MARK):
        return False, None, u
    tag = None
    m = SYNC_TAG.search(u[:3000])
    if m:
        try:
            tag = json.loads(m.group(1))
        except ValueError:
            tag = None
    i = u.rfind("\n" + USER_MARK + "\n")
    return True, tag if isinstance(tag, dict) else None, (u[i + len(USER_MARK) + 2:].strip() if i >= 0 else "")


def member_turns(turns):
    """一个成员导出的轮次 -> (自己的轮次, 交接点 [(位置, 标签, 原文)])。位置 = 交接之后第一个自己的轮次的序号；
    带用户消息的交接本身就是自己的一轮；没有用户消息的续写轮并进上一轮。"""
    own, syncs = [], []
    for t in turns:
        is_s, tag, user = split_sync(t.get("u") or "")
        if is_s:
            syncs.append((len(own), tag, t.get("u") or ""))
            if user:
                own.append({**t, "u": user})
            continue
        if not t.get("u") and own:
            own[-1] = {**own[-1], "a": own[-1]["a"] + t["a"], "tk": (own[-1].get("tk") or []) + (t.get("tk") or [])}
            continue
        own.append(t)
    return own, syncs


def _norm(s, n=160):
    return " ".join((s or "").split())[:n]


def infer_upto(text, others):
    """旧的交接消息没有标签：按其中出现的用户消息推断看到了其他成员的第几轮。"""
    flat = " ".join((text or "").split())
    out = {}
    for k, own in others.items():
        for j in range(len(own) - 1, -1, -1):
            u = _norm(own[j].get("u"), 120)
            if len(u) >= 12 and u in flat:
                out[k] = j + 1
                break
    return out


def thread_order(members):
    """members: [{key, own: [轮次 {ts?}], syncs: [(位置, {成员: 轮数})]}]（按加入的先后）-> [(成员, 序号)] 全局时间线。
    约束：成员 M 在位置 i 的交接看到了 S 的前 n 轮 => S 的第 n-1 轮在 M 的第 i 轮之前。其余按时间戳（都有时）、
    不换成员、加入先后决定；约束互相矛盾时忽略约束，保证每一轮都出现且只出现一次。"""
    own = {m["key"]: m["own"] for m in members}
    rank = {m["key"]: i for i, m in enumerate(members)}
    need = {}
    for m in members:
        for pos, upto in m.get("syncs") or []:
            if pos >= len(m["own"]):
                continue
            for sk, n in (upto or {}).items():
                if sk in own and sk != m["key"] and n > 0:
                    need.setdefault((m["key"], pos), []).append((sk, min(int(n), len(own[sk])) - 1))
    nxt = {k: 0 for k in own}
    order, last, total = [], None, sum(len(v) for v in own.values())
    while len(order) < total:
        heads = [k for k in own if nxt[k] < len(own[k])]
        ready = [k for k in heads if all(nxt[sk] > j for sk, j in need.get((k, nxt[k]), []))]
        cand = ready or heads
        ts = {k: own[k][nxt[k]].get("ts") for k in cand}
        if len(cand) > 1 and all(ts.values()):
            k = min(cand, key=lambda k: (ts[k], rank[k]))
        elif last in cand:
            k = last
        else:
            k = min(cand, key=lambda k: rank[k])
        order.append((k, nxt[k]))
        nxt[k] += 1
        last = k
    return order


def thread_segments(order, key, n_own):
    """从成员 key 的角度看时间线：其他成员的轮次按它自己的轮次分段。before = 这一段放在它自己的第几轮之前（= n_own 表示最后）。"""
    segs, cur = [], []
    for k, i in order:
        if k == key:
            if cur:
                segs.append({"before": i, "turns": cur})
                cur = []
        else:
            cur.append((k, i))
    if cur:
        segs.append({"before": n_own, "turns": cur})
    return segs


def key_acct(target, key):
    """chats.json 的键 引擎:账户id:对话id -> (引擎, 账户目录 或 None（不认识）, 对话 id)。"""
    engine, aid, hid = key.split(":", 2)
    if engine not in ACCT_ENGINES or aid == acct_id(engine, target, ""):
        return engine, "", hid
    try:
        return engine, acct_lookup(aid, engine, target), hid
    except ValueError:
        return engine, None, hid


def thread_load(target, tid, meta, include=()):
    """导出话题所有成员的轮次（并行）-> ([{key, own, syncs, raw}], 错误)。按加入的先后排好（起点在前）。"""
    keys = list(thread_members(meta, tid)) if tid else []
    keys += [k for k in include if k and k not in keys]
    res, errs = {}, {}

    def one(k):
        e, a, hid = key_acct(target, k)
        if a is None:
            errs[k] = "unknown account"
            return
        try:
            res[k] = export_turns_cached(target, e, a, hid)
        except Exception as ex:
            errs[k] = str(ex)[-200:]
    ts = [threading.Thread(target=one, args=(k,), daemon=True) for k in keys]
    [t.start() for t in ts]
    [t.join(180) for t in ts]
    mem = []
    for k in keys:
        if k in res:
            own, raw = member_turns(res[k])
            mem.append({"key": k, "own": own, "raw": raw})
    owns = {m["key"]: m["own"] for m in mem}
    for m in mem:
        m["syncs"] = []
        for pos, tag, text in m["raw"]:
            upto = (tag or {}).get("upto")
            if not isinstance(upto, dict):
                upto = infer_upto(text, {k: v for k, v in owns.items() if k != m["key"]})
            m["syncs"].append((pos, {k: int(v) for k, v in upto.items() if k in owns and isinstance(v, (int, float))}))
    mem.sort(key=lambda m: (bool(m["raw"] and m["raw"][0][0] == 0), (meta.get(m["key"]) or {}).get("joined") or 0))
    return mem, errs


def turn_public(k, t):
    tk = t.get("tk") or []
    parts = [{"tool" if (i < len(tk) and tk[i]) else "text": _clip_text(x, 600 if (i < len(tk) and tk[i]) else 30000)} for i, x in enumerate(t["a"])]
    return {"engine": k.split(":", 1)[0], "key": k, "u": _clip_text(t.get("u") or "", 30000), "parts": parts, "ts": t.get("ts")}


def thread_view(q):
    """打开的成员看到的整段对话：其他成员的轮次按时间线插在它自己的轮次之间（GET /threads/view）。"""
    target, engine, hid = q.get("target") or "local", q.get("engine"), q.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    acct = acct_of(engine, target, q.get("account"))
    key = chat_key(engine, acct_id(engine, target, acct), hid)
    meta = read_json(META_FILE, {}).get(target) or {}
    tid = (meta.get(key) or {}).get("thread")
    members = [{"key": k, "engine": k.split(":", 1)[0], "account": k.split(":")[1], "id": k.split(":", 2)[2], "title": v.get("title")}
               for k, v in thread_members(meta, tid).items()] if tid else []
    if not tid or len(members) < 2:
        return {"thread": tid, "key": key, "members": members, "segments": [], "behind": 0}
    mem, errs = thread_load(target, tid, meta, include=[key])
    owns = {m["key"]: m["own"] for m in mem}
    if key not in owns:
        return {"thread": tid, "key": key, "members": members, "segments": [], "behind": 0, "errors": errs}
    segs = thread_segments(thread_order(mem), key, len(owns[key]))
    out = [{"before": s["before"], "before_text": _norm(owns[key][s["before"]].get("u"), 120) if s["before"] < len(owns[key]) else "",
            "turns": [turn_public(k, owns[k][i]) for k, i in s["turns"]]} for s in segs]
    behind = len(segs[-1]["turns"]) if segs and segs[-1]["before"] == len(owns[key]) else 0
    return {"thread": tid, "key": key, "own": len(owns[key]), "members": members, "segments": out, "behind": behind, "errors": errs}


def render_thread_turns(pairs, owns, per_turn=4000):
    out = []
    for k, i in pairs:
        t = owns[k][i]
        if t.get("u"):
            out.append(f"### User\n{_clip_text(t['u'], per_turn)}")
        if t.get("a"):
            out.append(f"### Assistant ({ENGINE_NAME.get(k.split(':', 1)[0], '')})\n{_clip_text(chr(10).join(t['a']), per_turn)}")
    return "\n\n".join(out)


def sync_message(upto, intro, body, text):
    """交接消息：标签（看到了每个成员的第几轮）+ 上下文 + 用户这次的原话。"""
    tag = json.dumps({"upto": upto}, separators=(",", ":"))
    return (f"{SYNC_MARK} <!-- spark:sync {tag} -->\n{intro}\n\n{body}\n\n"
            f"Use this only as context: do not reply to it separately and do not mention it. Answer the user's message below.\n\n{USER_MARK}\n{text}")


def thread_send(body):
    """共享项目里发消息：由选中的助手回答（POST /threads/send，后台任务，页面只显示"思考中"）。
    该助手已有这个话题的成员：补上它没看到的轮次；没有：新建一个，带整段对话的压缩摘要和最后几轮原文。"""
    target = body.get("target") or "local"
    src_engine, hid = body.get("engine"), body.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    src_acct = acct_of(src_engine, target, body.get("account"))
    text = (body.get("text") or "").strip()
    if not text:
        raise ValueError("empty message")
    if len(text) > 200000:
        raise ValueError("message is too long")
    to = body.get("to") or {}
    de = to.get("engine")
    if de not in ENGINES or (de == "opencode" and target != "local"):
        raise ValueError("pick an agent")
    dacct = acct_of(de, target, to.get("account"))
    model = (to.get("model") or "").strip() or None
    if model and not re.fullmatch(r"[\w.:\[\]/-]{1,80}", model):
        raise ValueError("invalid model")
    home = target_home(target)
    skey = chat_key(src_engine, acct_id(src_engine, target, src_acct), hid)
    meta = read_json(META_FILE, {}).get(target) or {}
    s = next((x for x in live_sessions() if x.native_id == hid and x.engine == src_engine and x.target == target), None)
    h = None
    if not ((meta.get(skey) or {}).get("cwd") or s):
        h = next((x for x in history(target, src_engine, False, src_acct) if x.get("id") == hid), None)
    cwd = norm_path((meta.get(skey) or {}).get("cwd") or (s.cwd if s else "") or (h or {}).get("cwd") or "", home)
    if not cwd or is_unfiled(cwd, home):
        raise ValueError("this works in shared projects")
    if not is_shared(target, cwd):
        raise ValueError("turn on Share Across Agents for this project first")
    for j in list(Job.jobs.values()):
        if j.data["kind"] == "tsend" and j.data["state"] in ("running", "cancelling") and j.data["params"]["src"]["key"] == skey:
            raise ValueError("still preparing the previous message")
        if j.data["kind"] == "tsend" and j.data["state"] not in ("running", "cancelling") and time.time() - j.data["updated"] > 3600:
            Job.jobs.pop(j.id, None)
    title = (meta.get(skey) or {}).get("title") or (s.title if s else "") or (h or {}).get("title") or ""
    effort = (to.get("effort") or "").strip() or None
    j = Job("tsend", target, {"src": {"engine": src_engine, "acct": src_acct, "id": hid, "key": skey, "title": title},
                              "to": {"engine": de, "acct": dacct, "account": acct_id(de, target, dacct), "model": model,
                                     "mode": to.get("mode"), "effort": effort}, "cwd": cwd, "text": text}, persist=False)
    j.step("prepare", "pending")
    j.step("send", "pending")
    return j.run(run_thread_send).public()


def _wait_idle(s, timeout=120):
    """等会话启动完（状态变化会唤醒 cond，不用轮询）。"""
    end = time.time() + timeout
    with s.cond:
        while s.status == "starting" and time.time() < end:
            s.cond.wait(min(1, max(0.01, end - time.time())))


def run_thread_send(job):
    d, target = job.data, job.data["target"]
    p = d["params"]
    src, to, cwd, text = p["src"], p["to"], p["cwd"], p["text"]
    skey = src["key"]
    with store_lock:  # 话题 id：来源对话还没有就新建
        allm = read_json(META_FILE, {})
        meta = allm.setdefault(target, {})
        tid = (meta.get(skey) or {}).get("thread")
        if not tid:
            tid = uuid.uuid4().hex[:12]
            meta.setdefault(skey, {})["thread"] = tid
            write_json(META_FILE, allm)
    meta = read_json(META_FILE, {}).get(target) or {}
    members = thread_members(meta, tid)
    if to["engine"] == src["engine"] and to["account"] == skey.split(":")[1]:
        dkey = skey
    else:
        # 只认同一助手、同一账户的成员；这个账户还没有成员就在它下面新建（不借用另一个账户的会话）
        dkey = next((k for k in members if k.split(":", 1)[0] == to["engine"] and k.split(":")[1] == to["account"]), None)
    job.step("prepare", "running")
    mem, errs = thread_load(target, tid, meta, include=[skey] + ([dkey] if dkey else []))
    owns = {m["key"]: m["own"] for m in mem}
    order = thread_order(mem) if mem else []
    if dkey:
        if dkey not in owns:
            raise RuntimeError(errs.get(dkey) or "could not read that agent's part of the conversation")
        segs = thread_segments(order, dkey, len(owns[dkey]))
        tail = segs[-1]["turns"] if segs and segs[-1]["before"] == len(owns[dkey]) else []
        msg = text
        if tail:
            who = " and ".join(sorted({ENGINE_NAME.get(k.split(":", 1)[0], "") for k, _ in tail}))
            msg = sync_message({k: len(v) for k, v in owns.items() if k != dkey},
                               f"Spark note: this conversation continued with {who} since you last saw it. These are the turns you missed:",
                               _clip_text(render_thread_turns(tail, owns), 40000), text)
        job.step("prepare", "done", f"{len(tail)}")
        job.check()
        job.step("send", "running")
        e, a, did = key_acct(target, dkey)
        live = next((x for x in live_sessions() if x.native_id == did and x.engine == e and x.target == target
                     and acct_id(e, target, x.acct) == dkey.split(":")[1]), None)
        if live and live.status in ("disconnected", "error"):
            live.revive()
        if not live:
            r = new_session({"engine": e, "target": target, "account": dkey.split(":")[1] if e in ACCT_ENGINES else None, "cwd": cwd,
                             "resume": did, "title": (meta.get(dkey) or {}).get("title") or src["title"],
                             "model": to.get("model") if e == to["engine"] else None, "mode": to.get("mode") if e == to["engine"] else None,
                             "effort": to.get("effort") if e == to["engine"] else None})
            if r.get("locked"):
                raise RuntimeError(r.get("message") or "the chat is in use elsewhere")
            live = sessions.get(r.get("id") or r.get("session"))
        if not live:
            raise RuntimeError("could not open that agent's chat")
        _wait_idle(live)
        if live.status in ("running", "waiting"):
            raise RuntimeError("that agent is still answering; wait for it or stop it first")
        if live.status in ("disconnected", "error"):
            raise RuntimeError(live.error or "that agent's chat could not be started")
        live.send(msg)
        if tail:
            store_edit(META_FILE, target, dkey, {"synced_upto": {k: len(v) for k, v in owns.items() if k != dkey}})
        d["result"] = {"session": live.summary(), "created": False, "synced": len(tail), "thread": tid}
        job.step("send", "done")
        return
    # 新成员：整段对话的压缩摘要（在最近活动的成员上用官方方式压缩，它通过交接看过全部内容）+ 最后几轮原文
    latest = order[-1][0] if order else skey
    e, a, lid = key_acct(target, latest)
    try:
        if a is None:
            raise RuntimeError("unknown account")
        summ, how = official_summary(target, e, a, lid, cwd)
    except Exception as ex:
        job.log(f"official summary failed: {ex}")
        flat = [owns[k][i] for k, i in order]
        summ, how = text_summary(target, {"engine": to["engine"], "acct": to["acct"], "model": to.get("model")}, flat,
                                 src["title"], cwd, job.check), "transcript export + summary"
    d["method"] = how
    tail, size = [], 0
    for pr in reversed(order[-4:]):
        r = render_thread_turns([pr], owns, 3000)
        if size + len(r) > 12000:
            break
        tail.insert(0, r)
        size += len(r)
    job.step("prepare", "done", how)
    job.check()
    job.step("send", "running")
    who = " and ".join(sorted({ENGINE_NAME.get(k.split(":", 1)[0], "") for k in owns})) or ENGINE_NAME.get(src["engine"], "")
    msg = sync_message({k: len(v) for k, v in owns.items()},
                       f"Spark note: you are joining a conversation that so far happened with {who}. Here is a compacted summary of it, "
                       f"followed by the last turns verbatim.", f"## Summary\n{summ}\n\n## Last turns\n" + ("\n\n".join(tail) or "(none)"), text)
    s, nid = start_chat(target, to["engine"], to["acct"], cwd, to.get("model"), src["title"] or "Continued chat", msg, keep_open=True,
                        timeout=180, mode=to.get("mode"), effort=to.get("effort"), need_turn=False)
    dkey = chat_key(to["engine"], to["account"], nid)
    store_edit(META_FILE, target, dkey, {"thread": tid, "title": src["title"] or None, "synced_upto": {k: len(v) for k, v in owns.items()},
                                         "joined": time.time()})
    _hist_cache.pop((target, to["engine"], to["acct"]), None)
    d["result"] = {"session": s.summary(), "created": True, "thread": tid}
    job.step("send", "done")


# ---- 交接（旧接口 /chats/handoff，Mac 版可能还在用）：换助手时先同步，确认后再在新助手里继续

def thread_members(meta, tid):
    return {k: v for k, v in meta.items() if v.get("thread") == tid and not v.get("archived")}


def handoff_start(body):
    target = body.get("target") or "local"
    src_engine, hid = body.get("engine"), body.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    src_acct = acct_of(src_engine, target, body.get("account"))
    to = body.get("to") or {}
    de = to.get("engine")
    if de not in ENGINES or de == src_engine or (de == "opencode" and target != "local"):
        raise ValueError("pick another agent")
    dacct = acct_of(de, target, to.get("account"))
    model = (to.get("model") or "").strip() or None
    if model and not re.fullmatch(r"[\w.:\[\]/-]{1,80}", model):
        raise ValueError("invalid model")
    home = target_home(target)
    h = next((x for x in history(target, src_engine, False, src_acct) if x.get("id") == hid), None)
    s = next((x for x in live_sessions() if x.native_id == hid and x.engine == src_engine and x.target == target), None)
    meta = read_json(META_FILE, {}).get(target) or {}
    skey = chat_key(src_engine, acct_id(src_engine, target, src_acct), hid)
    cwd = norm_path((meta.get(skey) or {}).get("cwd") or (h or {}).get("cwd") or (s.cwd if s else ""), home)
    if not cwd or is_unfiled(cwd, home):
        raise ValueError("hand-off works in shared projects")
    if not is_shared(target, cwd):
        raise ValueError("turn on Share Across Agents for this project first")
    title = (meta.get(skey) or {}).get("title") or (s.title if s else "") or (h or {}).get("title") or ""
    j = Job("handoff", target, {"src": {"engine": src_engine, "acct": src_acct, "id": hid, "key": skey, "title": title},
                                "to": {"engine": de, "acct": dacct, "account": acct_id(de, target, dacct), "model": model,
                                       "mode": to.get("mode"), "effort": to.get("effort")}, "cwd": cwd})
    j.step("prepare", "pending")
    j.step("open", "pending")
    return j.run(run_handoff).public()


def run_handoff(job):
    d, target = job.data, job.data["target"]
    p = d["params"]
    src, to, cwd = p["src"], p["to"], p["cwd"]
    skey = src["key"]
    with store_lock:  # 线程 id：来源对话没有就新建
        allm = read_json(META_FILE, {})
        meta = allm.setdefault(target, {})
        tid = (meta.get(skey) or {}).get("thread")
        if not tid:
            tid = uuid.uuid4().hex[:12]
            meta.setdefault(skey, {})["thread"] = tid
            write_json(META_FILE, allm)
    meta = read_json(META_FILE, {}).get(target) or {}
    dkey = next((k for k in thread_members(meta, tid) if k.split(":", 1)[0] == to["engine"]), None)
    job.step("prepare", "running")
    turns = export_turns(target, src["engine"], src["acct"], src["id"], skip_sync=True)
    note = f"Continuing a conversation started in {ENGINE_NAME[src['engine']]}."
    if dkey:  # 已有这个助手的成员：补上来源新增的轮次
        _, daid, did = dkey.split(":", 2)
        dacct = _acct_dirs.get(daid, (None, None, to["acct"]))[2] if to["engine"] in ACCT_ENGINES else ""
        done = ((meta.get(dkey) or {}).get("synced_upto") or {}).get(skey, 0)
        delta = turns[done:]
        job.step("prepare", "done", f"{len(delta)} new turn(s)")
        job.step("open", "running")
        live = next((x for x in live_sessions() if x.native_id == did and x.engine == to["engine"] and x.target == target), None)
        if live and live.status in ("disconnected", "error"):
            live.revive()
        if not live:
            r = new_session({"engine": to["engine"], "target": target, "account": daid if to["engine"] in ACCT_ENGINES else None,
                             "cwd": cwd, "resume": did, "title": (meta.get(dkey) or {}).get("title") or src["title"],
                             "model": to.get("model"), "mode": to.get("mode"), "effort": to.get("effort")})
            if r.get("locked"):
                raise RuntimeError(r.get("message") or "the chat is in use elsewhere")
            live = sessions.get(r.get("session") or r.get("id"))
        if delta and live and live.status not in ("running", "waiting"):
            live.send(f"{SYNC_MARK} <!-- spark:sync {json.dumps({'upto': {skey: len(turns)}})} --> {note} These turns happened there since you last saw this conversation:\n\n"
                      f"{_clip_text(render_turns(delta, 4000), 40000)}\n\nAcknowledge in one sentence and wait for my next message. Do not run any tools.")
        store_edit(META_FILE, target, dkey, {"synced_upto": {**((meta.get(dkey) or {}).get("synced_upto") or {}), skey: len(turns)}})
        d["result"] = {"session": live.summary() if live else None, "synced": len(delta), "created": False}
        job.step("open", "done")
        return
    # 新建：来源对话的压缩摘要（官方方式优先）+ 最后几轮原文
    worker = {"engine": to["engine"], "acct": to["acct"], "model": to.get("model")}
    try:
        summ, how = official_summary(target, src["engine"], src["acct"], src["id"], cwd)
    except Exception as e:
        job.log(f"official summary failed: {e}")
        summ, how = text_summary(target, worker, turns, src["title"], cwd, job.check), "transcript export + summary"
    d["method"] = how
    tail, size = [], 0
    for t in reversed(turns[-4:]):  # 最后几轮原文（最多约 12k 字符）
        r = render_turns([t], 3000)
        if size + len(r) > 12000:
            break
        tail.insert(0, r)
        size += len(r)
    job.step("prepare", "done", how)
    job.check()
    job.step("open", "running")
    seed = (f"{SYNC_MARK} <!-- spark:sync {json.dumps({'upto': {skey: len(turns)}})} --> {note} Here is a compacted summary of it, followed by the last few turns verbatim.\n\n"
            f"## Summary\n{summ}\n\n## Last turns\n" + ("\n\n".join(tail) or "(none)") +
            "\n\nAcknowledge in one sentence and wait for my next message. Do not run any tools.")
    s, nid = start_chat(target, to["engine"], to["acct"], cwd, to.get("model"), src["title"] or "Continued chat", seed, keep_open=True,
                        mode=to.get("mode"), effort=to.get("effort"))
    dkey = chat_key(to["engine"], to["account"], nid)
    store_edit(META_FILE, target, dkey, {"thread": tid, "title": src["title"] or None, "synced_upto": {skey: len(turns)}, "joined": time.time()})
    _hist_cache.pop((target, to["engine"], to["acct"]), None)
    d["result"] = {"session": s.summary(), "created": True}
    job.step("open", "done")


# ---- 移动对话（拖放 / 移动到…）

def _unfiled_chat_dir(cwd, home):
    """cwd 正好是某个未分类对话自己的目录 ~/.spark/chats/<x> 时返回 <x>。"""
    pre = f"{home}/{UNFILED_REL}/"
    if home and cwd and cwd.startswith(pre) and "/" not in cwd[len(pre):].strip("/") and cwd[len(pre):].strip("/"):
        return cwd[len(pre):].strip("/")
    return None


def chat_move(body):
    target, engine = body.get("target") or "local", body.get("engine")
    hid = body.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    if engine == "antigravity":
        raise ValueError("Antigravity chats can't be moved: agy keeps the folder in its own conversation database and has no way to change it")
    if engine not in ENGINES:
        raise ValueError("unknown engine")
    if target != "local":
        server(target)
    acct = acct_of(engine, target, body.get("account"))
    aid = acct_id(engine, target, acct)
    key = chat_key(engine, aid, hid)
    home = target_home(target)
    meta = read_json(META_FILE, {}).get(target) or {}
    s = next((x for x in live_sessions() if x.native_id == hid and x.engine == engine and x.target == target), None)
    if s and s.status in ("running", "waiting", "starting"):
        raise ValueError("wait for the current turn to finish (or stop it) first")
    h = next((x for x in history(target, engine, True, acct) if x.get("id") == hid), None)
    if not h and not s:
        raise ValueError("chat not found")
    old = norm_path((meta.get(key) or {}).get("cwd") or (h or {}).get("cwd") or (s.cwd if s else ""), home)
    to = (body.get("to") or "").strip()
    moved = None
    if to:
        new = norm_path(to, home)
        if not re.fullmatch(r"/[\w./ +@-]{0,300}", new) or is_unfiled(new, home):
            raise ValueError("pick a project folder")
        ls = list_dirs(target, new)
        if not ls.get("ok"):
            raise ValueError(ls.get("error") or "folder not found")
        new = ls["path"]
        if new == old:
            return {"ok": True, "unchanged": True}
    elif body.get("unfiled_name") and body.get("bring_back"):  # 撤销：把搬进项目的目录原样搬回 ~/.spark/chats/<x>
        name = body["unfiled_name"]
        if not re.fullmatch(r"[\w.-]{1,80}", name):
            raise ValueError("invalid folder")
        new = f"{home}/{UNFILED_REL}/{name}"
    else:
        if is_unfiled(old, home):
            return {"ok": True, "unchanged": True}
        new = None  # 新建的未分类目录（确定要移动后再建）
    reopen = None
    if s:
        reopen = {"mode": s.mode, "model": s.model, "effort": s.effort, "title": s.title, "sid": s.id}
        close_session(s)
    created_dir = None
    try:
        if to:
            x = _unfiled_chat_dir(old, home)
            others = [c for (t, e, a), (_, hl) in list(_hist_cache.items()) if t == target for c in hl
                      if c.get("id") != hid and norm_path(c.get("cwd"), home) == old]
            if x and not others:  # 未分类对话自己的目录：有文件就跟着搬进项目，<项目>/<x>
                moved = hist_json(target, "folder-move", old, new).get("dest")
        elif body.get("unfiled_name") and body.get("bring_back"):
            bb = norm_path(body["bring_back"], home)
            if not re.fullmatch(r"/[\w./ +@-]{1,300}", bb):
                raise ValueError("invalid folder")
            hist_json(target, "dir-move", bb, new)
        else:
            new = norm_path(new_unfiled_dir(target), home)
            created_dir = new
        info = move_native(target, engine, acct, hid, old, new)
    except Exception:
        if moved:  # 搬过的目录搬回去
            try:
                hist_json(target, "dir-move", moved, old)
            except Exception:
                pass
        if reopen:
            try:
                new_session({"engine": engine, "target": target, "account": aid if engine in ACCT_ENGINES else None, "cwd": old,
                             "resume": hid, **{k: reopen[k] for k in ("mode", "model", "effort", "title")}})
            except Exception:
                pass
        raise
    store_edit(META_FILE, target, key, {"cwd": new if info.get("override") else None})
    _hist_cache.pop((target, engine, acct), None)
    out = {"ok": True, "from": old, "to": new, "files": moved, "info": info,
           "undo": {"target": target, "engine": engine, "account": aid, "id": hid, "to": "" if is_unfiled(old, home) else old,
                    **({"unfiled_name": posixpath.basename(old), "bring_back": moved} if moved else {})}}
    if reopen:
        r = new_session({"engine": engine, "target": target, "account": aid if engine in ACCT_ENGINES else None, "cwd": new,
                         "resume": hid, **{k: reopen[k] for k in ("mode", "model", "effort", "title")}})
        out["session"], out["old_sid"] = r, reopen["sid"]
    return out


def move_native(target, engine, acct, hid, old, new):
    """让助手自己在新目录里接着这个对话。"""
    if engine == "claude":  # 没有官方方式：搬记录文件、每行只改 cwd（备份在 move-backups，成功后删除）
        bdir = os.path.join(STATE, "move-backups") if target == "local" else "~/.local/share/spark/agents/move-backups"
        return {"method": "claude transcript moved", **hist_json(target, "move", hid, new, bdir, acct=acct)}
    if engine == "codex":  # 官方：thread/resume 带新 cwd（状态库、thread/read 随之更新）；thread/list 读的 session_meta 再补一下
        srv = CodexServer.get(target, acct)
        r = srv.request("thread/resume", {"threadId": hid, "cwd": new, "excludeTurns": True}, timeout=120)
        path = (r.get("thread") or {}).get("path")
        try:
            srv.request("thread/unsubscribe", {"threadId": hid}, timeout=20)
        except Exception:
            pass
        srv.release_if_idle()  # 放开会话锁，才能改 rollout
        meta = {"patched": False}
        if path:
            time.sleep(0.5)
            try:
                meta = hist_json(target, "codex-meta", path, new, acct=acct, tool="codex")
            except Exception as e:
                meta = {"patched": False, "error": str(e)}
        return {"method": "codex thread/resume(cwd)", "session_meta": meta, "override": not meta.get("patched") and meta.get("reason") != "unchanged"}
    if engine == "opencode":  # 官方：POST /session/{id}/move
        oc_req("POST", f"/api/session/{hid}/move", {"directory": new}, timeout=60)
        return {"method": "opencode session move"}
    raise ValueError("this chat can't be moved")


# ---------------------------------------------------------------- HTTP

DATA_URL = re.compile(r"data:[\w.+-]+/[\w.+-]+(;[\w=.+-]+)*;base64,")
REPLAY_STR_MAX = 16 << 10  # 历史里单个文本（工具输出、diff、文件内容）超过 16 KB 只留首尾；实时推送不受影响
CODEX_DELTAS = {"item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
                "item/reasoning/summaryPartAdded", "item/commandExecution/outputDelta", "item/fileChange/outputDelta"}
DROP_KEYS = {"signature", "base64"}  # 页面不用：思考签名、截图的 base64


# ---------------------------------------------------------------- 改动面板（git）、消息搜索、定时任务

def git_call(target, cwd, op, **kw):
    if not re.fullmatch(r"~?/?[\w./ +@-]{0,300}", cwd or "~"):
        raise ValueError("invalid folder")
    return hist_json(target, "git", input=json.dumps({"op": op, "cwd": cwd or "~", **kw}), timeout=200)


def search_messages(target, q):
    """在这台机器上 Claude（当前账户）和 Codex（当前账户）的对话记录里搜消息内容。"""
    q = " ".join((q or "").split())[:200]
    if len(q) < 2:
        return {"items": []}
    items, errors = [], []
    for eng, tool in (("claude", "claude"), ("codex", "codex")):
        try:
            out = run_hist(target, "search", eng, q, timeout=60, acct=active_acct(eng, target), tool=tool)
            line = next((x for x in reversed(out.splitlines()) if x.startswith("{")), "{}")
            items += json.loads(line).get("items") or []
        except Exception as e:
            errors.append(f"{eng}: {e}")
    home = target_home(target)
    for it in items:
        it["cwd"] = short_path(it.get("cwd") or "", home) if it.get("cwd") else it.get("cwd")
    items.sort(key=lambda x: -(x.get("mtime") or 0))
    return {"items": items[:80], "errors": errors}


LOCAL_CMDS = {"usage"}  # 和对话无关的 Claude Code 命令：另起一个不留记录的进程跑，不占用、也不写进任何对话


def local_cmd(body):
    target, name = body.get("target") or "local", body.get("cmd")
    if name not in LOCAL_CMDS:
        raise ValueError("unknown command")
    if target != "local":
        server(target)
    acct = acct_lookup(body["account"], "claude", target) if body.get("account") else active_acct("claude", target)
    r = subprocess.run(tool_cmd(target, "claude", "~", ["-p", "--no-session-persistence", "--output-format", "text", "/" + name], acct),
                       stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=90,
                       env={**os.environ, "PATH": LOCAL_PATH, "TERM": "dumb"})
    return {"ok": True, "text": local_out(r.returncode, r.stdout, r.stderr)}


def local_out(code, stdout, stderr):
    """命令的输出；失败时抛出真正的原因：启动器报的 spark_error，其次 stderr（去掉 bash -i 没有终端时的固定提示），再次 stdout。"""
    out, err = [], ""
    for l in stdout.splitlines():
        if l.startswith('{"type":"spark_'):
            try:
                m = json.loads(l)
            except ValueError:
                m = {}
            err = m.get("message") or err if m.get("type") == "spark_error" else err
        else:
            out.append(l)
    out = "\n".join(out).strip()
    if code or not out or err:
        noise = "\n".join(l for l in stderr.splitlines() if "job control" not in l and "process group" not in l and l.strip() != "exit").strip()
        raise RuntimeError(err or noise[-400:] or out[-400:] or f"exit {code}")
    return out


def agent_config(target, cwd, path=None, op=None, content=None):
    """说明文件（CLAUDE.md / AGENTS.md / GEMINI.md）、技能、MCP 服务器、钩子；按当前选用的账户目录找。"""
    req = {"cwd": cwd or "~", "claude": active_acct("claude", target), "codex": active_acct("codex", target)}
    if path is None:
        d = hist_json(target, "cfg", input=json.dumps(req), timeout=30)
        home = target_home(target)
        for k in ("files", "skills", "hooks"):
            for x in d.get(k) or []:
                x["short"] = short_path(x.get("path") or x.get("file") or "", home)
        return d
    return hist_json(target, "cfgfile", input=json.dumps({**req, "path": path, "op": op or "read", "content": content}), timeout=30)


SCHED_FILE = os.path.join(STATE, "schedules.json")
sched_lock = threading.Lock()
DAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")


def sched_next(t, after=None):
    """下一次运行时间（本机时区）。every = {"kind": "interval", "minutes"} | {"kind": "daily", "time": "HH:MM", "days": [0-6]} | {"kind": "once", "at"}"""
    now = after or time.time()
    ev = t.get("every") or {}
    k = ev.get("kind")
    if k == "once":
        at = float(ev.get("at") or 0)
        return at if at > (t.get("last_run") or 0) else None
    if k == "interval":
        m = max(5, int(ev.get("minutes") or 60))
        base = t.get("last_run") or t.get("created") or now
        nxt = base + m * 60
        return nxt if nxt > now - 60 else now
    if k == "daily":
        hh, mm = (int(x) for x in (ev.get("time") or "09:00").split(":"))
        days = set(ev.get("days") or range(7))
        lt = time.localtime(now)
        for d in range(0, 8):
            day = time.localtime(time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday + d, hh, mm, 0, 0, 0, -1)))
            ts_ = time.mktime(day)
            if ts_ > now and day.tm_wday in days:
                return ts_
    return None


def sched_load():
    return read_json(SCHED_FILE, [])


def sched_save(items):
    write_json(SCHED_FILE, items)


def sched_public(t):
    return {**t, "next_run": sched_next(t) if t.get("enabled", True) else None}


def sched_edit(body):
    with sched_lock:
        items = sched_load()
        t = next((x for x in items if x["id"] == body.get("id")), None) if body.get("id") else None
        if not t:
            t = {"id": uuid.uuid4().hex[:10], "created": time.time(), "enabled": True, "runs": []}
            items.append(t)
        for k in ("target", "engine", "account", "cwd", "model", "mode", "effort", "prompt", "title", "every", "chat", "enabled"):
            if k in body:
                t[k] = body[k]
        if t.get("engine") not in ENGINES:
            raise ValueError("choose an agent")
        if not (t.get("prompt") or "").strip():
            raise ValueError("write what the agent should do")
        if (t.get("every") or {}).get("kind") not in ("interval", "daily", "once"):
            raise ValueError("choose when it runs")
        t["title"] = " ".join((t.get("title") or t["prompt"]).split())[:80]
        t.setdefault("chat", "new")
        sched_save(items)
        return sched_public(t)


def sched_remove(sid):
    with sched_lock:
        items = [x for x in sched_load() if x["id"] != sid]
        sched_save(items)
    return {"ok": True}


def sched_run(sid, manual=False):
    """运行一次：新开一个对话（或接着上次那个对话）发出提示。"""
    with sched_lock:
        items = sched_load()
        t = next((x for x in items if x["id"] == sid), None)
        if not t:
            raise ValueError("no such scheduled task")
        t["last_run"] = time.time()
        sched_save(items)
    body = {"engine": t["engine"], "target": t.get("target") or "local", "cwd": t.get("cwd") or "", "model": t.get("model"),
            "mode": t.get("mode"), "effort": t.get("effort"), "title": t.get("title"), **({"account": t["account"]} if t.get("account") else {})}
    if t.get("chat") == "same" and t.get("native_id"):
        body["resume"] = t["native_id"]
    rec = {"time": time.time(), "manual": manual}
    try:
        sm = new_session(body)
        s = sessions.get(sm["id"])
        _wait_idle(s, 300)
        if s.status in ("disconnected", "error"):
            raise RuntimeError(s.error or "could not start")
        stamp = time.strftime("%Y-%m-%d %H:%M")
        s.send(f"[Scheduled task · {stamp}] {t['prompt']}")
        rec.update(ok=True, session=s.id)
        for _ in range(240):  # Claude 的 id 在第一条消息之后才有
            if s.native_id:
                break
            time.sleep(0.5)
        if s.native_id:
            rec["native_id"] = s.native_id
    except Exception as e:
        rec.update(ok=False, error=str(e)[-300:])
    with sched_lock:
        items = sched_load()
        t = next((x for x in items if x["id"] == sid), None)
        if t:
            t["runs"] = (t.get("runs") or [])[-19:] + [rec]
            if rec.get("native_id"):
                t["native_id"] = rec["native_id"]
            if (t.get("every") or {}).get("kind") == "once" and not manual:
                t["enabled"] = False
            sched_save(items)
    return rec


def sched_loop():
    """每 20 秒看一次到点的任务；服务停着时错过的，启动后补跑一次。"""
    time.sleep(15)
    while True:
        try:
            now = time.time()
            for t in sched_load():
                if not t.get("enabled", True):
                    continue
                nxt = sched_next(t, after=t.get("last_run") or t.get("created"))
                if nxt and nxt <= now:
                    threading.Thread(target=sched_run, args=(t["id"],), daemon=True).start()
        except Exception:
            pass
        time.sleep(20)


def _img_mime(d):
    """带内嵌 base64 图片的字典（Claude 的 source、ACP / MCP 的图片块）-> mime；不是图片返回 None。"""
    m = d.get("media_type") or d.get("mimeType")
    return m if m in IMG_MIME and isinstance(d.get("data"), str) else None


def _img_key(data):
    return f"{zlib.crc32(data.encode()):08x}{len(data):x}"


def find_image(v, key):
    """在一个事件里按 _img_key 找图片 -> (mime, base64)；没有返回 None。"""
    if isinstance(v, dict):
        m = _img_mime(v)
        if m and _img_key(v["data"]) == key:
            return m, v["data"]
        v = list(v.values())
    if isinstance(v, list):
        return next((r for r in (find_image(x, key) for x in v if isinstance(x, (dict, list))) if r), None)
    return None


def _clip(v, key="", img=""):
    """img：这个事件的取图地址前缀。历史里的图片不内嵌（截图多的对话会有上百 MB），换成 spark_img 地址，页面显示到时再取。"""
    if isinstance(v, str):
        if key in DROP_KEYS and len(v) > 256:
            return ""
        if len(v) > 2048 and DATA_URL.match(v):
            return ""
        if len(v) <= REPLAY_STR_MAX:
            return v
        head, tail = v[:REPLAY_STR_MAX * 2 // 3], v[-REPLAY_STR_MAX // 3:]
        return f"{head}\n\n… [{len(v) - len(head) - len(tail):,} characters omitted when reloading this chat] …\n\n{tail}"
    if isinstance(v, dict):
        blob = isinstance(v.get("media_type") or v.get("mimeType"), str)  # 只有带类型的 data 才是内嵌文件；别的 data（工具参数、curl 输出）是普通文字
        out = {k: "" if blob and k == "data" and isinstance(x, str) and len(x) > 2048 else _clip(x, k, img) for k, x in v.items()}
        if img and _img_mime(v) and len(v["data"]) > 2048:
            out["spark_img"] = img + _img_key(v["data"])
        return out
    if isinstance(v, list):
        return [_clip(x, key, img) for x in v]
    return v


def compact_replay(events, start, engine, sid=""):
    """重放历史时省掉浏览器不需要的部分，返回 [(原序号, 事件)]。
    Claude：已结束且已有完整 assistant 消息的那条消息，其 stream_event 增量全部省略（完整消息能重建同样的块）；
    Codex：已完成条目的增量省略（item/completed 里有全文），turn/diff/updated 只留最后一个（页面只用最新的）。"""
    # 页面收到 spark_reset 会清空重来（重连后整段对话记录会再发一遍）：之前的事件对显示没有用
    cut = max((k for k, e in enumerate(events) if e.get("type") == "spark_reset"), default=0)
    if cut:
        start, events = start + cut, events[cut:]
    drop = set()
    if engine == "claude":
        cur, per, stopped, full = None, {}, set(), set()
        for k, e in enumerate(events):
            ty = e.get("type")
            if ty == "stream_event":
                ev = e.get("event") or {}
                if ev.get("type") == "message_start":
                    cur = (ev.get("message") or {}).get("id")
                per.setdefault(cur, []).append(k)
                if ev.get("type") == "message_stop":
                    stopped.add(cur)
            elif ty == "assistant" and not e.get("spark_history"):
                full.add((e.get("message") or {}).get("id"))
            elif ty == "spark_reset":
                cur = None
        for mid, ks in per.items():
            if mid and mid in stopped and mid in full:
                drop.update(ks)
    elif engine == "opencode":  # 已结束的文本/思考/工具输入：ended 事件里有全文，增量省略
        pending = {}
        for k, e in enumerate(events):
            ty, d = e.get("type"), e.get("data") or {}
            if ty in ("session.text.delta", "session.reasoning.delta"):
                pending.setdefault((ty.split(".")[1], d.get("assistantMessageID"), d.get("ordinal")), []).append(k)
            elif ty in ("session.text.ended", "session.reasoning.ended"):
                drop.update(pending.pop((ty.split(".")[1], d.get("assistantMessageID"), d.get("ordinal")), []))
            elif ty == "session.tool.input.delta":
                pending.setdefault(("tool", d.get("id")), []).append(k)
            elif ty == "session.tool.input.ended":
                drop.update(pending.pop(("tool", d.get("id")), []))
    elif engine == "antigravity":  # 上下文用量 / 命令列表只有最后一个有用
        last = {}
        for k, e in enumerate(events):
            u = (e.get("update") or {}).get("sessionUpdate") if e.get("type") == "acp" else None
            if u in ("usage_update", "available_commands_update"):
                if u in last:
                    drop.add(last[u])
                last[u] = k
    else:
        pending, last_diff = {}, None
        for k, e in enumerate(events):
            m, p = e.get("method"), e.get("params") or {}
            if m in CODEX_DELTAS:
                pending.setdefault(p.get("itemId"), []).append(k)
            elif m == "item/completed":
                drop.update(pending.pop((p.get("item") or {}).get("id"), []))
            elif m == "turn/diff/updated":
                if last_diff is not None:
                    drop.add(last_diff)
                last_diff = k
            elif e.get("type") == "spark_reset":
                pending = {}
    return [(start + k, _clip(e, img=f"/agents/api/sessions/{sid}/img/{start + k}/" if sid else "")) for k, e in enumerate(events) if k not in drop]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True  # keep-alive 下响应头和 body 分两次写：不关 Nagle 每个请求多等 40ms（延迟确认）

    def log_message(self, *a):
        pass

    def _host_ok(self):
        if not ALLOWED_HOST.match(self.headers.get("Host", "")):
            self.send_error(403)
            return False
        return True

    def _json(self, data, code=200):
        body = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self._host_ok():
            return
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        p = u.path
        try:
            if p in ("/agents", "/agents/"):
                with open(PAGE, "rb") as f:
                    body = f.read()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
            elif p == "/agents/glass_gl.js":
                send_static(self, os.path.join(HERE, "glass_gl.js"), "text/javascript; charset=utf-8")
            elif p == "/agents/api/sessions":
                self._json(sorted((s.summary() for s in live_sessions() if q.get("all") == "1" or not s.ephemeral), key=lambda x: -x["updated"]))
            elif p == "/agents/api/history":
                t, e = q.get("target", "local"), q.get("engine", "claude")
                self._json(history(t, e, q.get("refresh") == "1", self._acct(q, e, t)))
            elif p == "/agents/api/sidebar":
                t, e = q.get("target", "local"), q.get("engine", "claude")
                self._json(sidebar(t, e, self._acct(q, e, t), q.get("refresh") == "1"))
            elif p == "/agents/api/archive":
                items, errors = archive_list(q.get("target", "local"), q.get("refresh") == "1")
                self._json({"target": q.get("target", "local"), "items": [public(c) for c in items], "errors": errors})
            elif p == "/agents/api/projects/chats":
                t = q.get("target", "local")
                rows, origs, errors = project_chats(t, q.get("path", ""))
                path = norm_path(q.get("path", ""), target_home(t))
                self._json({"chats": [public(c) for c in rows], "originals": [public(c) for c in origs],
                            "merged": sum(1 for c in rows if c.get("merged_from")), "excluded_last": last_excluded(t, path), "errors": errors})
            elif p == "/agents/api/projects/report":
                self._json(report_read(q.get("target", "local"), q.get("path", "")))
            elif p == "/agents/api/threads/view":
                self._json(thread_view(q))
            elif p == "/agents/api/jobs":
                t = q.get("target")
                js = sorted((j for j in list(Job.jobs.values()) if not t or j.data["target"] == t), key=lambda j: -j.data["created"])
                # 还能继续的（运行中 / 中断 / 出错 / 取消）全部给；已完成的只给最近 30 个
                keep = [j for j in js if j.data.get("state") != "done"] + [j for j in js if j.data.get("state") == "done"][:30]
                self._json(sorted((j.public() for j in keep), key=lambda x: -x["created"]))
            elif m := re.fullmatch(r"/agents/api/jobs/(\w+)", p):
                self._json(job_get(m.group(1)).public())
            elif p == "/agents/api/trackers":
                ts = [trk_public(t) for t in list(trackers.values()) if (not q.get("target") or t["target"] == q["target"])]
                self._json(sorted(ts, key=lambda x: -x["created"]))
            elif p == "/agents/api/models":
                t, e = q.get("target", "local"), q.get("engine", "claude")
                self._json(models(t, e, self._acct(q, e, t)))
            elif p == "/agents/api/accounts":
                self._json(accounts(q.get("target", "local"), q.get("refresh") == "1"))
            elif p == "/agents/api/accounts/login":
                j = LoginJob.jobs.get(q.get("id", ""))
                self._json(j.summary() if j else {"error": "no such sign-in"}, 200 if j else 404)
            elif p == "/agents/api/git":
                self._json(git_call(q.get("target", "local"), q.get("cwd", "~"), "status"))
            elif p == "/agents/api/git/diff":
                self._json(git_call(q.get("target", "local"), q.get("cwd", "~"), "diff", file=q.get("file", "")))
            elif p == "/agents/api/config":
                self._json(agent_config(q.get("target", "local"), q.get("cwd") or "~"))
            elif p == "/agents/api/config/file":
                self._json(agent_config(q.get("target", "local"), q.get("cwd") or "~", q.get("path") or ""))
            elif p == "/agents/api/search":
                self._json(search_messages(q.get("target", "local"), q.get("q", "")))
            elif p == "/agents/api/schedules":
                self._json([sched_public(t) for t in sched_load() if not q.get("target") or (t.get("target") or "local") == q["target"]])
            elif p == "/agents/api/files":
                self._json(list_files(q.get("target", "local"), q.get("cwd", "~")))
            elif p == "/agents/api/dirs":
                self._json(list_dirs(q.get("target", "local"), q.get("path", "~")))
            elif p == "/agents/api/account":
                t = q.get("target", "local")
                self._json(account(t, self._acct(q, "codex", t)))
            elif m := re.fullmatch(r"/agents/api/sessions/(\w+)/full", p):  # 导出用：完整事件（不截断长输出）
                s = sessions.get(m.group(1))
                if not s:
                    return self._json({"error": "no such session"}, 404)
                with s.cond:
                    evs = list(s.events)
                cut = max((k for k, e in enumerate(evs) if e.get("type") == "spark_reset"), default=0)
                self._json(evs[cut:])
            elif m := re.fullmatch(r"/agents/api/sessions/(\w+)/img/(\d+)/(\w+)", p):  # 历史里的图片（见 _clip）
                s, k = sessions.get(m.group(1)), int(m.group(2))
                hit = find_image(s.events[k], m.group(3)) if s and k < len(s.events) else None
                if not hit:
                    return self._json({"error": "no such image"}, 404)
                body = base64.b64decode(hit[1])
                self.send_response(200)
                self.send_header("Content-Type", hit[0])
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "private, max-age=86400, immutable")  # 地址里有内容校验，不会变
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                self.wfile.write(body)
            elif m := re.fullmatch(r"/agents/api/sessions/(\w+)/events", p):
                self.stream(m.group(1), int(q.get("since", "0")))
            else:
                self.send_error(404)
        except Exception as e:
            self._json({"error": str(e)}, 500)

    @staticmethod
    def _acct(q, engine, target):
        """请求里的 account（账户 id）-> 目录；没给就用当前选用的账户。"""
        if engine not in ACCT_ENGINES:
            return ""
        return acct_lookup(q["account"], engine, target) if q.get("account") else active_acct(engine, target)

    def stream(self, sid, since):
        """SSE：先发压缩过的历史（见 compact_replay），再实时推送；浏览器支持时整条流 gzip（每次写入都 flush）。"""
        s = sessions.get(sid)
        if not s:
            return self._json({"error": "no such session"}, 404)
        # 流没有 Content-Length / chunked：结束时必须关连接，不能当 keep-alive 复用
        self.close_connection = True
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store, no-transform")
        self.send_header("Connection", "close")
        gz = zlib.compressobj(6, zlib.DEFLATED, 31) if "gzip" in (self.headers.get("Accept-Encoding") or "") else None
        # 自己压缩（每次写入 Z_SYNC_FLUSH，事件不会被攒住）；不让 Caddy 再压缩
        self.send_header("Content-Encoding", "gzip" if gz else "identity")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()

        def send(text):
            data = text.encode()
            if gz:
                data = gz.compress(data) + gz.flush(zlib.Z_SYNC_FLUSH)
            self.wfile.write(data)
            self.wfile.flush()

        with s.cond:
            n = len(s.events)
            backlog = s.events[since:n]
            s.watch += 1
        i = max(0, min(since, n))
        try:
            send(f"event: hello\ndata: {json.dumps({**s.summary(), 'n': n, 'since': i})}\n\n")
            if backlog:  # 历史一次发完：跳过可由完整消息重建的流式增量，超长输出截断
                out, buf = compact_replay(backlog, i, s.engine, sid), []
                for k, e in out:
                    buf.append(f"id: {k + 1}\ndata: {json.dumps(e)}\n\n")
                    if len(buf) >= 500:
                        send("".join(buf)); buf = []
                if not out or out[-1][0] + 1 != n:  # 最后一个被省略：补一个 ping 告诉浏览器追到哪
                    buf.append(f"event: caught\ndata: {json.dumps({'n': n})}\n\n")
                send("".join(buf))
                i = n
            while True:
                with s.cond:
                    if i >= len(s.events) and not self._gone(sid, s):
                        s.cond.wait(15)
                    batch = s.events[i:]
                if not batch and self._gone(sid, s):  # 会话已关闭 / 移除：结束这条流，释放线程
                    break
                if not batch:  # 保活：用具名事件，浏览器能据此判断连接是否还活着
                    send(f"event: ping\ndata: {json.dumps({'status': s.status, 'n': len(s.events)})}\n\n")
                else:
                    out = "".join(f"id: {i + k + 1}\ndata: {json.dumps(e)}\n\n" for k, e in enumerate(batch))
                    i += len(batch)
                    send(out)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            with s.cond:
                s.watch -= 1
            s.seen = time.time()

    @staticmethod
    def _gone(sid, s):
        return sessions.get(sid) is not s or getattr(s, "closed", False)

    @staticmethod
    def _send_msg(s, text, body):
        images = [x for x in body.get("images") or [] if isinstance(x, str) and x.startswith(("/", "~"))][:10]
        if body.get("queue") and s.status in ("running", "waiting"):  # 排队：这一轮结束后再发
            return {"queued": s.enqueue(text, images)}
        _wait_idle(s, 180)  # 还在后台启动：等它好了再发
        if s.status in ("disconnected", "error") and s.native_id:
            s.revive()  # 断开了：先自动重连再发
        if s.status in ("starting", "disconnected", "error"):
            raise ValueError(s.error or "this session could not be started")
        try:
            s.send(text, images=images)
        except ValueError as e:  # 发送时才发现进程已断开：重连一次再发
            if "disconnected" not in str(e):
                raise
            s.revive()
            s.send(text, images=images)
        return {}

    def do_POST(self):
        if not self._host_ok():
            return
        if self.headers.get("X-Spark") != "1":  # 挡住跨站请求
            return self.send_error(403)
        _side_gen[0] += 1
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            p = urlparse(self.path).path
            if p == "/agents/api/sessions":
                return self._json(new_session(body))
            if p == "/agents/api/history/delete":
                t, e = body.get("target") or "local", body.get("engine")
                return self._json(delete_history(t, e, body.get("id"), self._acct(body, e, t)))
            if p in ("/agents/api/projects/rename", "/agents/api/projects/add", "/agents/api/projects/remove", "/agents/api/projects/share"):
                return self._json(project_edit(body, p.rsplit("/", 1)[1]))
            if p == "/agents/api/git":
                return self._json(git_call(body.get("target") or "local", body.get("cwd") or "~", body.get("op"),
                                           **{k: body[k] for k in ("files", "message", "all", "force", "delete_branch") if k in body}))
            if p == "/agents/api/localcmd":
                return self._json(local_cmd(body))
            if p == "/agents/api/schedules":
                return self._json(sched_edit(body))
            if p == "/agents/api/config/file":
                return self._json(agent_config(body.get("target") or "local", body.get("cwd") or "~", body.get("path") or "", "write", body.get("content")))
            if m := re.fullmatch(r"/agents/api/schedules/(\w+)/(delete|run)", p):
                if m.group(2) == "delete":
                    return self._json(sched_remove(m.group(1)))
                threading.Thread(target=sched_run, args=(m.group(1), True), daemon=True).start()
                return self._json({"ok": True})
            if p == "/agents/api/chats/move":
                return self._json(chat_move(body))
            if p == "/agents/api/chats/handoff":
                return self._json(handoff_start(body))
            if p == "/agents/api/trackers":
                return self._json(track_start(body))
            if m := re.fullmatch(r"/agents/api/trackers/(\w+)/(remove|refresh|redesign)", p):
                return self._json(track_edit(m.group(1), m.group(2), body))
            if p == "/agents/api/merge":
                return self._json(merge_start(body))
            if p == "/agents/api/threads/send":
                return self._json(thread_send(body))
            if m := re.fullmatch(r"/agents/api/jobs/(\w+)/(cancel|resume)", p):
                j = job_get(m.group(1))
                if m.group(2) == "cancel":
                    if j.data["state"] == "running":
                        j.cancelled = True
                        j.data["state"] = "cancelling"
                        j.save()
                elif j.data["state"] in ("interrupted", "error", "cancelled"):
                    j.cancelled = False
                    j.run({"merge": run_merge, "tsend": run_thread_send}.get(j.data["kind"], run_handoff))
                return self._json(j.public())
            if p == "/agents/api/chats/rename":
                return self._json(chat_rename(body))
            if p == "/agents/api/archive/set":
                return self._json(archive_set(body))
            if p == "/agents/api/archive/delete":
                return self._json(archive_delete(body))
            if p == "/agents/api/accounts/login":
                return self._json(login_start(body))
            if p in ("/agents/api/accounts/login/code", "/agents/api/accounts/login/cancel"):
                j = LoginJob.jobs.get(body.get("id") or "")
                if not j:
                    return self._json({"error": "no such sign-in"}, 404)
                j.submit(body.get("code")) if p.endswith("code") else j.cancel()
                return self._json(j.summary())
            if p == "/agents/api/accounts/logout":
                return self._json(logout(body))
            if p == "/agents/api/accounts/forget":
                return self._json(acct_forget(body))
            if p == "/agents/api/accounts/update":
                return self._json(acct_update(body))
            if p == "/agents/api/accounts/add":
                return self._json(acct_add(body))
            m = re.fullmatch(r"/agents/api/sessions/(\w+)/(send|control|close|revive|keep|fork|unqueue)", p)
            if not m or m.group(1) not in sessions:
                return self._json({"error": "no such session"}, 404)
            s = sessions[m.group(1)]
            if m.group(2) == "revive":
                try:
                    s.revive(force=bool(body.get("force")))
                except Exception as e:
                    if s.engine == "codex" and "active writer" in str(e):
                        return self._json({"locked": True, "message": str(e), "holders": codex_lock_holders(s.target, s.native_id, s.acct)})
                    raise ValueError(str(e))
            elif m.group(2) == "fork":
                return self._json({"ok": True, "session": fork_session(s, body)})
            elif m.group(2) == "unqueue":  # 取回排队的消息（页面把文字放回输入框）
                hit = s.unqueue(body.get("id") or "")
                return self._json({"ok": True, "item": hit})
            elif m.group(2) == "send":
                text = (body.get("text") or "").strip()
                if not text:
                    raise ValueError("empty message")
                cid = str(body.get("cid") or "")[:40]
                if cid:
                    with s.cond:
                        while s.sent.get(cid) == "busy":  # 重试时上一次还没处理完：等它的结果
                            s.cond.wait(1)
                        if s.sent.get(cid) == "ok":
                            return self._json({"ok": True, "dup": True, "n": len(s.events), "session": s.summary()})
                        s.sent[cid] = "busy"
                        for k in [k for k, v in s.sent.items() if v == "ok"][:-200]:
                            del s.sent[k]
                ok = False
                try:
                    r = self._send_msg(s, text, body)
                    ok = True
                finally:
                    if cid:
                        with s.cond:
                            if ok:
                                s.sent[cid] = "ok"
                            else:
                                s.sent.pop(cid, None)
                            s.cond.notify_all()
                return self._json({"ok": True, **r, "n": len(s.events), "session": s.summary()})
            elif m.group(2) == "control":
                res = s.control(body)
                if isinstance(res, dict):
                    return self._json({"ok": True, "result": res, "session": s.summary()})
            elif m.group(2) == "keep":  # 临时提问改成普通对话：留在项目里
                s.ephemeral = False
                save_index()
            else:  # 关闭：马上从列表里拿掉并回答，结束进程 / 退订在后台做（Codex 退订最长等 10 秒）
                unregister(s)
                if s.ephemeral:
                    ephemeral_drop(s)
                else:
                    remember_closed(s)
                    save_index()
                    threading.Thread(target=s.close, daemon=True).start()
            self._json({"ok": True, **({} if m.group(2) == "close" else {"session": s.summary()})})
        except (ValueError, KeyError) as e:
            self._json({"error": str(e)}, 400)
        except Exception as e:
            self._json({"error": str(e)}, 500)


if __name__ == "__main__":
    restore_index()
    jobs_restore()
    threading.Thread(target=ephemeral_reaper, daemon=True).start()
    trk_restore()
    threading.Thread(target=sched_loop, daemon=True).start()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
