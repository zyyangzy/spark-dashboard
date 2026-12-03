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


def run_hist(target, *args, timeout=60, acct=""):
    st = acct_set("claude", acct)
    if target == "local":
        cmd = ["python3", "-I", HIST, *args]
    else:
        d = sync_helpers(target)
        cmd = ssh_base(target) + [(f"SPARK_SET={shlex.quote(st)} " if st else "") + "bash -ic " +
                                  shlex.quote("python3 " + " ".join(shlex.quote(x) for x in [f"{d}/agent_hist.py", *args]))]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout,
                       env={**os.environ, "PATH": LOCAL_PATH, **({"SPARK_SET": st} if st else {})})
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
        self.acct = ""            # 账户目录（"" = 默认账户）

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
                "status": self.status, "native_id": self.native_id, "error": self.error, "pending": len(self.pending),
                "acct": self.acct, "account": acct_id(self.engine, self.target, self.acct)}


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
                ms = ((m.get("response") or {}).get("response") or {}).get("models")
                if ms:
                    claude_models[(self.target, self.acct)] = claude_model_list(ms)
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
            codex_takeover(self.target, resume, self.acct)
        self.srv = CodexServer.get(self.target, self.acct)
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
    busy = [s for s in sessions.values() if s.engine == engine and s.target == target and s.acct == d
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
    if any(s.acct == d and s.engine == engine and s.target == target for s in sessions.values()):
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

    def send(self, text, blocks=None):
        if not self.conn or self.conn.dead:
            raise ValueError("disconnected")
        if not self.title:
            self.title = " ".join(text.split())[:120]
        self.emit({"type": "spark_user", "text": text, "time": time.time()})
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
    if effort and effort not in EFFORTS and not (engine in ("opencode", "antigravity") and re.fullmatch(r"[\w-]{1,30}", effort)):
        raise ValueError("invalid effort")
    resume = body.get("resume") or None
    if resume and not re.fullmatch(r"[\w-]{8,80}", resume):
        raise ValueError("invalid session id")
    if resume:
        old = next((x for x in sessions.values() if x.native_id == resume and x.target == target and x.engine == engine), None)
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
    s = ENGINES[engine](engine, target, cwd, model, mode, body.get("title") or "", effort)
    s.acct = acct
    with slock:
        sessions[s.id] = s
    try:
        s.start(resume)
    except Exception as e:
        if engine == "codex" and "active writer" in str(e):  # 会话被别的 Codex 进程占着
            with slock:
                sessions.pop(s.id, None)
            return {"locked": True, "message": str(e), "holders": codex_lock_holders(target, resume, acct)}
        s.set_status("error", str(e))
    save_index()
    return s.summary()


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
        busy = [x for x in sessions.values() if x.engine == "codex" and x.target == target and x.acct == acct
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
        s.acct = d.get("acct") or ""
        s.status, s.error = "disconnected", None
        sessions[s.id] = s


_hist_cache = {}   # (机器, 引擎, 账户目录) -> (时间, 列表)
_hist_locks = {}
_hist_busy = set()
HIST_LIMIT = 200   # 每个引擎 / 账户最多列出的对话数（归档要看得到 30 天以前的对话）
HIST_TTL = 30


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
    return _hist_fetch(key, refresh)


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
            r = CodexServer.get(target, acct).request("thread/list", {"limit": HIST_LIMIT}, timeout=60)
            out = [{"id": t["id"], "cwd": next((e.get("cwd") for e in (t.get("environments") or []) if e.get("cwd")), t.get("cwd")),
                    "title": " ".join((t.get("name") or t.get("preview") or "").split())[:160],
                    "mtime": t.get("updatedAt") or t.get("createdAt")} for t in r.get("data") or []]
            seen = set()  # thread/list 偶尔会重复返回同一个会话
            out = [x for x in out if x["title"] and not (x["id"] in seen or seen.add(x["id"]))]
        _hist_cache[key] = (time.time(), out)
        return out


def delete_history(target, engine, hid, acct=""):
    if not re.fullmatch(r"[\w-]{8,80}", hid or ""):
        raise ValueError("invalid id")
    if any(s.native_id == hid for s in sessions.values()):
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
    live = [x for x in list(sessions.values()) if x.target == target and x.engine == engine and (any_acct or x.acct == acct)]
    by_nid = {x.native_id: x for x in live if x.native_id}
    rows, seen = [], set()

    def row(hid, s, h):
        a = s.acct if s else acct
        aid = acct_id(engine, target, a)
        m = meta.get(chat_key(engine, aid, hid)) or {} if hid else {}
        cwd = norm_path((h or {}).get("cwd") or (s.cwd if s else ""), home)
        mtime = max(float((h or {}).get("mtime") or 0), s.updated if s else 0)
        active = bool(s and s.status in LIVE)
        unf = is_unfiled(cwd, home)
        if active or not hid:
            archived = False
        elif m.get("archived"):
            archived = True
        else:
            archived = unf and now - max(mtime, m.get("at") or 0) > ARCHIVE_DAYS * 86400
        c = {"id": hid, "sid": s.id if s else None, "engine": engine, "account": aid,
             "title": m.get("title") or (s.title if s else "") or (h or {}).get("title") or "", "cwd": cwd or None,
             "mtime": mtime, "active": active, "status": s.status if s else None, "unfiled": unf, "archived": archived,
             "_acct": a}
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


def sidebar(target, engine, acct, refresh=False):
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
    for c in chats_for(target, engine, acct, hist, home, meta, any_acct=True):
        if c["archived"]:
            continue
        (unfiled if c["unfiled"] else groups.setdefault(c["cwd"], [])).append(public(c))
    for p, e in reg.items():  # 手动添加、还没有对话的项目
        if e.get("added"):
            groups.setdefault(p, [])
    projects = []
    for p, cs in groups.items():
        e = reg.get(p) or {}
        projects.append({"path": p, "name": e.get("name") or short_path(p, home), "named": bool(e.get("name")),
                         "added": bool(e.get("added")), "mtime": max([c["mtime"] for c in cs] + [e.get("added") or 0]), "chats": cs})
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


def archive_count(target, home, meta):
    """侧栏上的归档数：只用已缓存的历史，不等任何引擎（后台由 warm_archive 补齐）。"""
    n = 0
    for (t, e, a), (_, hist) in list(_hist_cache.items()):
        if t == target:
            n += sum(1 for c in chats_for(target, e, a, hist, home, meta) if c["archived"])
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
    s = next((x for x in sessions.values() if x.native_id == hid and x.target == target and x.engine == engine), None)
    if on and s and s.status in LIVE:
        raise ValueError("this conversation is running in Spark; close it first")
    store_edit(META_FILE, target, chat_key(engine, acct_id(engine, target, acct), hid), {"archived": on, "at": time.time()})
    return {"ok": True}


def archive_delete(body):
    """永久删除归档里的对话（只删对话记录，不碰文件夹和文件）。正在 Spark 里运行的跳过并说明原因。"""
    target = body.get("target") or "local"
    items, _ = archive_list(target)
    arch = {(c["engine"], c["id"]): c for c in items}
    if body.get("all"):
        want = list(arch)
    else:
        want = [(i.get("engine"), i.get("id")) for i in body.get("items") or [] if isinstance(i, dict)]
    deleted, skipped = [], []
    for engine, hid in want:
        c = arch.get((engine, hid))
        if not c:
            skipped.append({"id": hid, "engine": engine, "reason": "not in the archive"})
            continue
        s = next((x for x in sessions.values() if x.native_id == hid and x.target == target and x.engine == engine), None)
        if s and s.status in LIVE:
            skipped.append({"id": hid, "engine": engine, "reason": "open in Spark"})
            continue
        if s:  # 断开了的旧会话（服务重启后留下的）：先从 Spark 里关掉
            s.close()
            with slock:
                sessions.pop(s.id, None)
            save_index()
        try:
            delete_history(target, engine, hid, c["_acct"])
        except Exception as e:
            skipped.append({"id": hid, "engine": engine, "reason": str(e)[-200:]})
            continue
        deleted.append(hid)
    return {"deleted": deleted, "skipped": skipped}


def chat_rename(body):
    """对话改名（空 = 恢复原标题）。存在 chats.json 里，所有客户端一致；在 Spark 里打开着的也同步改。"""
    target, engine = body.get("target") or "local", body.get("engine")
    hid = body.get("id") or ""
    if not re.fullmatch(r"[\w-]{8,80}", hid):
        raise ValueError("invalid id")
    acct = acct_of(engine, target, body.get("account"))
    title = " ".join((body.get("title") or "").split())[:120]
    s = next((x for x in sessions.values() if x.native_id == hid and x.target == target and x.engine == engine), None)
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
        d = list_dirs(target, path)
        if not d.get("ok"):
            raise ValueError(d.get("error") or "folder not found")
        path = d["path"]
        store_edit(PROJ_FILE, target, path, {"added": time.time(), **({"name": name} if name else {})})
    elif op == "rename":
        store_edit(PROJ_FILE, target, path, {"name": name or None})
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
                t, e = q.get("target", "local"), q.get("engine", "claude")
                self._json(history(t, e, q.get("refresh") == "1", self._acct(q, e, t)))
            elif p == "/agents/api/sidebar":
                t, e = q.get("target", "local"), q.get("engine", "claude")
                self._json(sidebar(t, e, self._acct(q, e, t), q.get("refresh") == "1"))
            elif p == "/agents/api/archive":
                items, errors = archive_list(q.get("target", "local"), q.get("refresh") == "1")
                self._json({"target": q.get("target", "local"), "items": [public(c) for c in items], "errors": errors})
            elif p == "/agents/api/models":
                t, e = q.get("target", "local"), q.get("engine", "claude")
                self._json(models(t, e, self._acct(q, e, t)))
            elif p == "/agents/api/accounts":
                self._json(accounts(q.get("target", "local"), q.get("refresh") == "1"))
            elif p == "/agents/api/accounts/login":
                j = LoginJob.jobs.get(q.get("id", ""))
                self._json(j.summary() if j else {"error": "no such sign-in"}, 200 if j else 404)
            elif p == "/agents/api/dirs":
                self._json(list_dirs(q.get("target", "local"), q.get("path", "~")))
            elif p == "/agents/api/account":
                t = q.get("target", "local")
                self._json(account(t, self._acct(q, "codex", t)))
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
                t, e = body.get("target") or "local", body.get("engine")
                return self._json(delete_history(t, e, body.get("id"), self._acct(body, e, t)))
            if p in ("/agents/api/projects/rename", "/agents/api/projects/add", "/agents/api/projects/remove"):
                return self._json(project_edit(body, p.rsplit("/", 1)[1]))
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
            m = re.fullmatch(r"/agents/api/sessions/(\w+)/(send|control|close|revive)", p)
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
