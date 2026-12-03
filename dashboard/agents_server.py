#!/usr/bin/env python3
"""Spark Agents：Claude Code / Codex 的全屏网页界面（用户服务 spark-agents，127.0.0.1:11005，Caddy /agents）。

和官方 VS Code 插件一样直接驱动 CLI 的程序化接口，本机或经 SSH 在已连接的服务器上运行：
  - Claude Code：每个对话一个 `claude -p --input-format/--output-format stream-json --permission-prompt-tool stdio`
    进程，权限确认走 control_request / control_response
  - Codex：每台机器一个 `codex app-server`（stdio JSON-RPC），所有对话（thread）复用
  - opencode：面板的 spark-opencode 服务（opencode serve）的 HTTP API + 事件流，仅本机
浏览器经 SSE 收事件（断线后按序号补发），经 POST 发消息、审批、中断。
独立于面板后端运行，面板重启不影响进行中的对话。
"""
import base64, glob, json, os, re, shlex, subprocess, sys, threading, time, uuid, zlib
import urllib.error, urllib.parse, urllib.request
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

CLAUDE_MODES = ("default", "acceptEdits", "plan", "bypassPermissions")
EFFORTS = ("minimal", "none", "low", "medium", "high", "xhigh", "max")
claude_models = {}  # 目标机器 -> Claude Code initialize 返回的模型列表（带版本号，按账号/版本而不同）
# Codex 模式 -> (approvalPolicy, sandbox)，与官方插件的 Chat / Agent / Agent (full access) 对应
CODEX_MODES = {"read-only": ("on-request", "read-only"), "auto": ("on-request", "workspace-write"),
               "full-access": ("never", "danger-full-access")}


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


def sync_helpers(target):
    """把启动器和历史脚本同步到远程 <base>/agents/（经 ControlMaster，很快）。"""
    d = f"{server(target)['base']}/agents"
    for src in (LAUNCH, HIST):
        with open(src, "rb") as f:
            r = subprocess.run(ssh_base(target) + [f"mkdir -p {shlex.quote(d)} && cat > {shlex.quote(d)}/"
                                                    f"{os.path.basename(src)} && chmod 700 {shlex.quote(d)}/{os.path.basename(src)}"],
                               stdin=f, capture_output=True, timeout=60)
        if r.returncode:
            raise RuntimeError(f"cannot reach {target}: " + r.stderr.decode(errors="replace").strip()[-200:])
    return d


def tool_cmd(target, tool, cwd, args):
    """在目标机器上以登录环境（bash -i 读 ~/.bashrc）运行 claude / codex，返回 Popen 参数。"""
    run = ["exec", tool, cwd, bin_override(target, tool), "--", *args]
    if target == "local":
        return ["bash", "-i", LAUNCH, *run]
    d = sync_helpers(target)
    return ssh_base(target) + ["-T", "bash -i " + " ".join(shlex.quote(x) for x in [f"{d}/agent-launch.sh", *run])]


def run_hist(target, *args, timeout=60):
    if target == "local":
        cmd = ["python3", "-I", HIST, *args]
    else:
        d = sync_helpers(target)
        cmd = ssh_base(target) + ["bash -ic " + shlex.quote("python3 " + " ".join(shlex.quote(x) for x in [f"{d}/agent_hist.py", *args]))]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout,
                       env={**os.environ, "PATH": LOCAL_PATH})
    return r.stdout


def popen(cmd):
    return subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            errors="replace", bufsize=1, env={**os.environ, "PATH": LOCAL_PATH, "TERM": "dumb"},
                            start_new_session=True)


# ---------------------------------------------------------------- 会话

sessions = {}  # id -> Session
slock = threading.Lock()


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

    def emit(self, ev):
        with self.cond:
            self.events.append(ev)
            self.updated = time.time()
            self.cond.notify_all()

    def set_status(self, st, error=None):
        self.status, self.error = st, error or self.error
        self.emit({"type": "spark_status", "status": st, "error": error})
        if self.native_id:
            try:
                save_index()  # 随时更新索引：服务重启后能列出并重连（Claude 的会话 id 要等 init 之后才有）
            except Exception:
                pass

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
                "status": self.status, "native_id": self.native_id, "error": self.error, "pending": len(self.pending)}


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
            for line in run_hist(self.target, "read", resume).splitlines():  # 先把历史消息放进事件流
                try:
                    self.emit({**json.loads(line), "spark_history": True})
                except ValueError:
                    pass
            args += ["--resume", resume]
        self.proc = popen(tool_cmd(self.target, "claude", self.cwd, args))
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
                ms = ((m.get("response") or {}).get("response") or {}).get("models")
                if ms:
                    claude_models[self.target] = claude_model_list(ms)
                self.emit(m)
                continue
            if t == "control_request":
                req = m.get("request") or {}
                if req.get("subtype") == "can_use_tool":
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

    def send(self, text):
        if not self.title:
            self.title = " ".join(text.split())[:120]
        self.emit({"type": "spark_user", "text": text, "time": time.time()})
        self._write({"type": "user", "message": {"role": "user", "content": text}, "parent_tool_use_id": None,
                     "session_id": self.native_id or ""})
        self.set_status("running")

    def btw_answer(self, q):
        args = ["-p", "--resume", self.native_id, "--fork-session", "--no-session-persistence", "--tools", "",
                "--output-format", "text", *(["--model", self.model] if self.model else []), BTW_PROMPT + q]
        r = subprocess.run(tool_cmd(self.target, "claude", self.cwd, args), input="", capture_output=True, text=True,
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
            if body.get("decision") in ("allow", "allow_session"):
                resp = {"behavior": "allow", "updatedInput": body.get("input") or r.get("input") or {}}
                if body["decision"] == "allow_session" and r.get("permission_suggestions"):
                    resp["updatedPermissions"] = r["permission_suggestions"]
            else:
                resp = {"behavior": "deny", "message": body.get("message") or "The user declined this action."}
            self._write({"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": resp}})
            self.emit({"type": "spark_permission_resolved", "request_id": rid, "decision": body.get("decision")})
            self.set_status("waiting" if self.pending else "running")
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
            if e and e not in EFFORTS:
                raise ValueError("bad effort")
            self.effort = e
            self._write({"type": "control_request", "request_id": "effort-" + uuid.uuid4().hex[:8],
                         "request": {"subtype": "apply_flag_settings", "settings": {"effortLevel": e}}})
            self.emit({"type": "spark_effort", "effort": e})
        else:
            raise ValueError("unknown action")

    closed = False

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
    def get(cls, target):
        with cls.lock:  # 每台机器单独加锁：一台连不上（初始化最长 90 秒）不影响其他机器
            tl = cls.target_locks.setdefault(target, threading.Lock())
        with tl:
            s = cls.servers.get(target)
            if not s or s.proc.poll() is not None or s.dead:
                s = CodexServer(target)
                with cls.lock:
                    cls.servers[target] = s
            return s

    def __init__(self, target):
        self.target, self.next_id, self.waiters, self.threads = target, 0, {}, {}  # threadId -> CodexSession
        self.account, self.rate_limits, self.models = None, None, None
        self.pid = None  # app-server 在目标机器上的进程号（启动器 exec 前上报）
        self.dead = False
        self.wlock = threading.Lock()
        self.proc = popen(tool_cmd(target, "codex", "~", ["app-server"]))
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
            if CodexServer.servers.get(self.target) is self:
                CodexServer.servers.pop(self.target)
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
                for w in self.waiters.values():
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
        self.proc.wait()
        self.dead = True
        for s in list(self.threads.values()):
            if not s.closed:
                s.pending.clear()
                s.old_pid = self.pid  # 远程的旧 app-server 可能还在占着会话锁：重连时自动结束它
                s.set_status("disconnected", "connection to codex was lost")
        self.threads.clear()
        for w in self.waiters.values():
            w[1] = {"error": {"message": "codex app-server exited"}}
            w[0].set()


class CodexSession(Session):
    closed = False
    old_pid = None
    turn_id = None
    REQ_APPROVAL = ("item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval",
                    "applyPatchApproval", "item/permissions/requestApproval")

    def start(self, resume=None, force=False):
        if self.home is None:
            self.home = remote_home(self.target)
        if resume and force:
            codex_takeover(self.target, resume)
        self.srv = CodexServer.get(self.target)
        approval, sandbox = CODEX_MODES.get(self.mode, CODEX_MODES["auto"])
        params = {"cwd": self.abs_cwd(), "approvalPolicy": approval, "sandbox": sandbox}
        if self.model:
            params["model"] = self.model
        if self.effort:
            params["config"] = {"model_reasoning_effort": self.effort}
        if resume:
            try:
                r = self.srv.request("thread/resume", {"threadId": resume, **params})
            except RuntimeError as e:
                hs = codex_lock_holders(self.target, resume) if "active writer" in str(e) else []
                # 只被自己断线前的旧 app-server 占着：自动结束它再试
                if hs and self.old_pid and all(h["pid"] == self.old_pid for h in hs):
                    run_launcher(self.target, "codex-lock", resume, "kill", "0")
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
            if method in self.REQ_APPROVAL or method == "item/tool/requestUserInput":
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

    def send(self, text):
        if not self.title:
            self.title = " ".join(text.split())[:120]
        if self.srv.dead:
            self.set_status("disconnected", "connection to codex was lost")
            raise ValueError("disconnected — reconnecting")
        approval, sandbox = CODEX_MODES.get(self.mode, CODEX_MODES["auto"])
        pol = {"read-only": {"type": "readOnly", "networkAccess": False},
               "workspace-write": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False,
                                   "excludeTmpdirEnvVar": False, "excludeSlashTmp": False},
               "danger-full-access": {"type": "dangerFullAccess"}}[sandbox]
        params = {"threadId": self.native_id, "input": [{"type": "text", "text": text, "text_elements": []}],
                  "approvalPolicy": approval, "sandboxPolicy": pol}
        if self.model:
            params["model"] = self.model
        if self.effort:
            params["effort"] = self.effort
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
        elif a == "effort":  # 下一轮 turn/start 生效
            e = body.get("effort") or None
            if e and e not in EFFORTS:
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
        srv.threads.pop(self.native_id, None)
        try:
            srv.request("thread/unsubscribe", {"threadId": self.native_id}, timeout=10)
        except Exception:
            pass
        srv.release_if_idle()


def codex_reply(req, body):
    """按请求类型组装审批 / 提问的回复。"""
    method, p, d = req.get("method"), req.get("params") or {}, body.get("decision", "deny")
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

    def send(self, text):
        if not self.title:
            self.title = " ".join(text.split())[:120]
        self.emit({"type": "spark_user", "text": text, "time": time.time()})
        oc_req("POST", f"/api/session/{self.native_id}/prompt", {"text": text}, timeout=60)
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
    r = oc_req("GET", "/api/session?limit=80&order=desc&parentID=null", timeout=30)
    return [{"id": s["id"], "cwd": (s.get("location") or {}).get("directory"), "title": " ".join((s.get("title") or "").split())[:160],
             "mtime": ((s.get("time") or {}).get("updated") or 0) / 1000} for s in r.get("data") or [] if s.get("title")]


ENGINES = {"claude": ClaudeSession, "codex": CodexSession, "opencode": OpencodeSession}
ENGINE_MODES = {"claude": CLAUDE_MODES, "codex": CODEX_MODES, "opencode": OC_MODES}
DEFAULT_MODE = {"claude": "default", "codex": "auto", "opencode": "default"}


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
        raise ValueError("engine must be claude, codex or opencode")
    if engine == "opencode" and (body.get("target") or "local") != "local":
        raise ValueError("opencode runs on this Spark only")
    if target != "local":
        server(target)
    cwd = (body.get("cwd") or "~").strip()
    if not re.fullmatch(r"~?/?[\w./ +@-]{0,300}", cwd):
        raise ValueError("invalid folder")
    mode = body.get("mode") or DEFAULT_MODE[engine]
    if mode not in ENGINE_MODES[engine]:
        raise ValueError("invalid mode")
    model = (body.get("model") or "").strip() or None
    if model and not re.fullmatch(r"[\w.:\[\]/-]{1,80}", model):
        raise ValueError("invalid model")
    effort = (body.get("effort") or "").strip() or None
    if effort and effort not in EFFORTS and not (engine == "opencode" and re.fullmatch(r"[\w-]{1,30}", effort)):
        raise ValueError("invalid effort")
    resume = body.get("resume") or None
    if resume and not re.fullmatch(r"[\w-]{8,80}", resume):
        raise ValueError("invalid session id")
    if resume:
        old = next((x for x in sessions.values() if x.native_id == resume and x.target == target), None)
        if old:  # 已在 Spark Agents 里打开（或断开了）：回到那个对话，必要时重连
            if old.status in ("disconnected", "error"):
                try:
                    old.revive(force=bool(body.get("force")))
                except Exception as e:
                    if "active writer" in str(e):
                        return {"locked": True, "message": str(e), "holders": codex_lock_holders(target, resume), "session": old.id}
                    raise ValueError(str(e))
            return old.summary()
    if resume and engine == "codex" and body.get("force"):
        codex_takeover(target, resume)
    s = ENGINES[engine](engine, target, cwd, model, mode, body.get("title") or "", effort)
    with slock:
        sessions[s.id] = s
    try:
        s.start(resume)
    except Exception as e:
        if engine == "codex" and "active writer" in str(e):  # 会话被别的 Codex 进程占着
            with slock:
                sessions.pop(s.id, None)
            return {"locked": True, "message": str(e), "holders": codex_lock_holders(target, resume)}
        s.set_status("error", str(e))
    save_index()
    return s.summary()


def run_launcher(target, *args, timeout=60):
    if target == "local":
        cmd = ["bash", "-i", LAUNCH, *args]
    else:
        d = sync_helpers(target)
        cmd = ssh_base(target) + ["bash -i " + " ".join(shlex.quote(x) for x in [f"{d}/agent-launch.sh", *args])]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout, stdin=subprocess.DEVNULL,
                       env={**os.environ, "PATH": LOCAL_PATH})
    line = next((x for x in r.stdout.splitlines() if x.startswith("@@SPARK@@")), None)
    if not line:
        raise RuntimeError((r.stderr or r.stdout).strip()[-300:] or "launcher failed")
    return json.loads(line[len("@@SPARK@@"):])


def codex_lock_holders(target, tid):
    srv = CodexServer.servers.get(target)
    own = srv.pid if srv and srv.proc.poll() is None else None
    hs = run_launcher(target, "codex-lock", tid).get("holders", [])
    for h in hs:
        h["spark"] = h["pid"] == own  # Spark Agents 自己的 app-server
    return hs


def codex_takeover(target, tid):
    """强制接管：结束占着这个 Codex 会话的其他进程（只限自己的进程）。如果是自己的 app-server 占着，就重启它。"""
    srv = CodexServer.servers.get(target)
    own = srv.pid if srv and srv.proc.poll() is None else None
    hs = run_launcher(target, "codex-lock", tid).get("holders", [])
    if own and any(h["pid"] == own for h in hs):
        busy = [x for x in sessions.values() if x.engine == "codex" and x.target == target and x.status not in ("disconnected", "error")]
        if busy:
            raise ValueError("Spark Agents itself still holds this conversation; close the other Codex chats on this machine first")
        srv.shutdown()
        own = None  # 已经关掉：它若还没退出，也一并结束
        time.sleep(1)
    left = run_launcher(target, "codex-lock", tid, "kill", str(own or 0)).get("holders", [])
    left = [h for h in left if h["pid"] != own]
    if left:
        raise ValueError(f"could not stop pid {left[0]['pid']}")
    _hist_cache.pop((target, "codex"), None)


def save_index():
    """进行中对话的索引（服务重启后显示为可恢复）。"""
    os.makedirs(STATE, exist_ok=True)
    with slock:
        data = [x.summary() for x in list(sessions.values()) if x.native_id]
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
        s.status, s.error = "disconnected", None
        sessions[s.id] = s


_hist_cache = {}


def history(target, engine, refresh=False):
    key = (target, engine)
    hit = _hist_cache.get(key)
    if hit and not refresh and time.time() - hit[0] < 30:
        return hit[1]
    if engine == "opencode":
        out = oc_history() if target == "local" else []
    elif engine == "claude":
        try:
            out = json.loads(run_hist(target, "list", "80") or "[]")
        except ValueError:
            out = []
    else:
        r = CodexServer.get(target).request("thread/list", {"limit": 80}, timeout=60)
        out = [{"id": t["id"], "cwd": next((e.get("cwd") for e in (t.get("environments") or []) if e.get("cwd")), t.get("cwd")),
                "title": " ".join((t.get("name") or t.get("preview") or "").split())[:160],
                "mtime": t.get("updatedAt") or t.get("createdAt")} for t in r.get("data") or []]
        seen = set()  # thread/list 偶尔会重复返回同一个会话
        out = [x for x in out if x["title"] and not (x["id"] in seen or seen.add(x["id"]))]
    _hist_cache[key] = (time.time(), out)
    return out


def delete_history(target, engine, hid):
    if not re.fullmatch(r"[\w-]{8,80}", hid or ""):
        raise ValueError("invalid id")
    if any(s.native_id == hid for s in sessions.values()):
        raise ValueError("close this conversation first")
    if engine == "opencode":
        oc_req("DELETE", f"/api/session/{hid}")
    elif engine == "claude":
        if "deleted" not in run_hist(target, "delete", hid):
            raise ValueError("not found")
    else:
        srv = CodexServer.get(target)
        srv.threads.pop(hid, None)
        try:
            srv.request("thread/unsubscribe", {"threadId": hid}, timeout=20)
        except Exception:
            pass
        srv.request("thread/delete", {"threadId": hid}, timeout=60)
    _hist_cache.pop((target, engine), None)
    return {"ok": True}


def claude_model_list(ms):
    return [{"id": "" if m.get("value") == "default" else m.get("value"), "name": m.get("displayName") or m.get("value"),
             "description": m.get("description"), "resolved": m.get("resolvedModel"),
             "efforts": m.get("supportedEffortLevels") or [] if m.get("supportsEffort") else []} for m in ms]


def probe_claude_models(target):
    """启动一次 claude（不发消息）读 initialize 返回的模型列表：名称带版本号，并随账号/版本变化。"""
    p = popen(tool_cmd(target, "claude", "~", ["-p", "--input-format", "stream-json", "--output-format", "stream-json",
                                               "--verbose", "--permission-prompt-tool", "stdio"]))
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


def models(target, engine):
    if engine == "opencode":
        return oc_models() if target == "local" else []
    if engine == "claude":
        if target not in claude_models:
            claude_models[target] = probe_claude_models(target) or [
                {"id": "", "name": "Default"}, {"id": "opus", "name": "Opus"}, {"id": "sonnet", "name": "Sonnet"},
                {"id": "haiku", "name": "Haiku"}]
        return claude_models[target]
    srv = CodexServer.get(target)
    if srv.models is None:
        r = srv.request("model/list", {"limit": 50}, timeout=60)
        srv.models = [{"id": m["model"], "name": m.get("displayName") or m["model"], "default": m.get("isDefault"),
                       "efforts": [e.get("reasoningEffort") or e.get("effort") or e for e in m.get("supportedReasoningEfforts") or []],
                       "defaultEffort": m.get("defaultReasoningEffort"), "description": m.get("description")}
                      for m in r.get("data") or [] if not m.get("hidden")]
    return srv.models


def account(target):
    srv = CodexServer.get(target)
    return {"account": srv.account, "rateLimits": srv.rate_limits}


# ---------------------------------------------------------------- HTTP

REPLAY_STR_MAX = 16 << 10  # 历史里单个文本（工具输出、diff、文件内容）超过 16 KB 只留首尾；实时推送不受影响
CODEX_DELTAS = {"item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
                "item/reasoning/summaryPartAdded", "item/commandExecution/outputDelta", "item/fileChange/outputDelta"}
DROP_KEYS = {"signature", "base64"}  # 页面不用：思考签名、截图的 base64


def _clip(v, key=""):
    if isinstance(v, str):
        if key in DROP_KEYS and len(v) > 256:
            return ""
        if len(v) > 2048 and (v.startswith("data:") or key == "data"):  # 图片（页面只显示 [image]）
            return ""
        if len(v) <= REPLAY_STR_MAX:
            return v
        head, tail = v[:REPLAY_STR_MAX * 2 // 3], v[-REPLAY_STR_MAX // 3:]
        return f"{head}\n\n… [{len(v) - len(head) - len(tail):,} characters omitted when reloading this chat] …\n\n{tail}"
    if isinstance(v, dict):
        return {k: _clip(x, k) for k, x in v.items()}
    if isinstance(v, list):
        return [_clip(x, key) for x in v]
    return v


def compact_replay(events, start, engine):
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
    return [(start + k, _clip(e)) for k, e in enumerate(events) if k not in drop]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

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
            elif p == "/agents/api/sessions":
                self._json(sorted((s.summary() for s in sessions.values()), key=lambda x: -x["updated"]))
            elif p == "/agents/api/history":
                self._json(history(q.get("target", "local"), q.get("engine", "claude"), q.get("refresh") == "1"))
            elif p == "/agents/api/models":
                self._json(models(q.get("target", "local"), q.get("engine", "claude")))
            elif p == "/agents/api/dirs":
                self._json(list_dirs(q.get("target", "local"), q.get("path", "~")))
            elif p == "/agents/api/account":
                self._json(account(q.get("target", "local")))
            elif m := re.fullmatch(r"/agents/api/sessions/(\w+)/events", p):
                self.stream(m.group(1), int(q.get("since", "0")))
            else:
                self.send_error(404)
        except Exception as e:
            self._json({"error": str(e)}, 500)

    def stream(self, sid, since):
        """SSE：先发压缩过的历史（见 compact_replay），再实时推送；浏览器支持时整条流 gzip（每次写入都 flush）。"""
        s = sessions.get(sid)
        if not s:
            return self._json({"error": "no such session"}, 404)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store, no-transform")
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
        i = max(0, min(since, n))
        try:
            send(f"event: hello\ndata: {json.dumps({**s.summary(), 'n': n, 'since': i})}\n\n")
            if backlog:  # 历史一次发完：跳过可由完整消息重建的流式增量，超长输出截断
                out, buf = compact_replay(backlog, i, s.engine), []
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
                    if i >= len(s.events):
                        s.cond.wait(15)
                    batch = s.events[i:]
                if not batch:  # 保活：用具名事件，浏览器能据此判断连接是否还活着
                    send(f"event: ping\ndata: {json.dumps({'status': s.status, 'n': len(s.events)})}\n\n")
                else:
                    out = "".join(f"id: {i + k + 1}\ndata: {json.dumps(e)}\n\n" for k, e in enumerate(batch))
                    i += len(batch)
                    send(out)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def do_POST(self):
        if not self._host_ok():
            return
        if self.headers.get("X-Spark") != "1":  # 挡住跨站请求
            return self.send_error(403)
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            p = urlparse(self.path).path
            if p == "/agents/api/sessions":
                return self._json(new_session(body))
            if p == "/agents/api/history/delete":
                return self._json(delete_history(body.get("target") or "local", body.get("engine"), body.get("id")))
            m = re.fullmatch(r"/agents/api/sessions/(\w+)/(send|control|close|revive)", p)
            if not m or m.group(1) not in sessions:
                return self._json({"error": "no such session"}, 404)
            s = sessions[m.group(1)]
            if m.group(2) == "revive":
                try:
                    s.revive(force=bool(body.get("force")))
                except Exception as e:
                    if s.engine == "codex" and "active writer" in str(e):
                        return self._json({"locked": True, "message": str(e), "holders": codex_lock_holders(s.target, s.native_id)})
                    raise ValueError(str(e))
            elif m.group(2) == "send":
                text = (body.get("text") or "").strip()
                if not text:
                    raise ValueError("empty message")
                if s.status in ("disconnected", "error") and s.native_id:
                    s.revive()  # 断开了：先自动重连再发
                if s.status in ("disconnected", "error"):
                    raise ValueError(s.error or "this session could not be started")
                try:
                    s.send(text)
                except ValueError as e:  # 发送时才发现进程已断开：重连一次再发
                    if "disconnected" not in str(e):
                        raise
                    s.revive()
                    s.send(text)
            elif m.group(2) == "control":
                s.control(body)
            else:
                s.close()
                with slock:
                    sessions.pop(s.id, None)
                save_index()
            self._json({"ok": True, **({} if m.group(2) == "close" else {"session": s.summary()})})
        except (ValueError, KeyError) as e:
            self._json({"error": str(e)}, 400)
        except Exception as e:
            self._json({"error": str(e)}, 500)


if __name__ == "__main__":
    restore_index()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
