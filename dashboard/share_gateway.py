#!/usr/bin/env python3
"""Spark 分享网关（用户服务 spark-share，127.0.0.1:11030）：Gradio 公网隧道 → 这里 → 面板（Caddy :11000）。

每个分享链接一条 Gradio 隧道（share_tunnel.py），公网地址是唯一的 *.gradio.live 子域名，网关按 Host 认出是哪个链接，
然后对每个请求检查：链接是否有效（未过期 / 未作废）、是否已输入密码（可选），以及链接的权限是否允许这个请求。

权限（面板创建链接时勾选，view 必选）：
  view    只读浏览面板（GET 接口；不含 token / 日志 / 终端 / 编程助手）
  chat    简易聊天页 /_share/chat，以及经模型路由的 OpenAI 兼容接口 /_share/v1
  manage  部署 / 停止模型、下载、启停已有容器（不能新建容器、不能关机、不能改网络）
  full    与本人相同（终端、编程助手、JupyterLab、VS Code、Docker、电源）
任何权限都不能访问分享管理接口 /api/share*。

Open WebUI 和 opencode 不支持子路径，完全控制的链接给它们各开一条隧道（<id>.webui.url / <id>.opencode.url）；
从主链接的 /_share/go/<服务> 跳过去时带一次性签名令牌，有密码的链接不用再输一次。
VS Code 和终端会按 Host 生成自己的地址（WebSocket），这两个路径原样保留访问者的 Host / Origin；
面板、Spark Agents、JupyterLab 有自己的域名检查，改写成 localhost。
"""
import hashlib, hmac, html, http.client, json, os, re, secrets, socket, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs, quote

HOME = os.path.expanduser("~")
CONF = os.path.join(HOME, ".config/spark")
SHARES = os.path.join(CONF, "shares.json")
STATE = os.path.join(HOME, ".local/share/spark/shares")
SECRET_FILE = os.path.join(CONF, "share_secret")
PORT = 11030
UPSTREAM = ("127.0.0.1", 11000)   # Caddy：面板、Spark Agents、终端、Jupyter、VS Code
ROUTER = ("127.0.0.1", 11020)     # 模型路由（OpenAI 兼容）
SERVICES = {"webui": ("127.0.0.1", 8080), "opencode": ("127.0.0.1", 4096)}  # 单独隧道的服务（仅完全控制）
KEEP_HOST_PREFIX = ("/code", "/term")  # 这些应用按 Host 生成地址：原样保留访问者的 Host / Origin

FULL_ONLY_PREFIX = ("/term", "/agents", "/jupyter", "/code", "/open/")
FULL_ONLY_GET = {"/api/opencode", "/api/agents", "/api/agents/file", "/api/ports", "/api/ports/links", "/api/files"}               # 含密码 / 本机路径
MANAGE_GET = {"/api/docker/logs", "/api/remote/logs"}           # 日志可能含敏感内容
MANAGE_POST = {"/api/vllm/deploy", "/api/vllm/deploy-cancel", "/api/vllm/redeploy", "/api/vllm/recipe", "/api/vllm/pull-image", "/api/tf/deploy", "/api/tf/prepare",
               "/api/ollama/pull", "/api/ollama/load", "/api/ollama/unload", "/api/ollama/delete",
               "/api/hf/download", "/api/hf/delete", "/api/jobs/pause", "/api/jobs/resume", "/api/jobs/remove",
               "/api/docker/action", "/api/gpu/kill", "/api/remote/deploy", "/api/remote/action"}
HOP = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "te", "trailer", "upgrade", "host"}


def secret():
    try:
        with open(SECRET_FILE, "rb") as f:
            s = f.read()
        if len(s) >= 32:
            return s
    except OSError:
        pass
    s = secrets.token_bytes(32)
    with open(os.open(SECRET_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
        f.write(s)
    return s


SECRET = secret()
_cache = {"mtime": None, "links": {}}
_lock = threading.Lock()
_fails = {}  # (链接, IP) -> [失败时间...]


def links():
    """读 shares.json（面板写）；按修改时间缓存。"""
    try:
        m = os.stat(SHARES).st_mtime
    except OSError:
        return {}
    if m != _cache["mtime"]:
        try:
            with open(SHARES) as f:
                _cache["links"] = {x["id"]: x for x in json.load(f)}
            _cache["mtime"] = m
        except (OSError, ValueError):
            pass
    return _cache["links"]


def service_url(lid, svc=None):
    try:
        with open(os.path.join(STATE, f"{lid}.{svc}.url" if svc else f"{lid}.url")) as f:
            return f.read().strip()
    except OSError:
        return ""


def link_for_host(host):
    """(链接, 服务)：服务为 None 表示主链接（面板），否则是 webui / opencode 的单独隧道。"""
    host = (host or "").split(":")[0].lower()
    for lid in links():
        for svc in (None, *SERVICES):
            u = service_url(lid, svc)
            if u and urlparse(u).hostname == host:
                return links()[lid], svc
    return None, None


def handoff_token(link, svc, ttl=120):
    exp = int(time.time()) + ttl
    mac = hmac.new(SECRET, f"handoff.{link['id']}.{svc}.{exp}".encode(), hashlib.sha256).hexdigest()
    return f"{exp}.{mac}"


def handoff_ok(link, svc, tok):
    try:
        exp, mac = tok.split(".", 1)
        good = hmac.new(SECRET, f"handoff.{link['id']}.{svc}.{exp}".encode(), hashlib.sha256).hexdigest()
        return int(exp) > time.time() and hmac.compare_digest(mac, good)
    except (ValueError, AttributeError):
        return False


def opencode_pair():
    """向 opencode 申请一次性配对码（和面板的 /open/opencode 一样）。"""
    import base64
    with open(os.path.join(CONF, "opencode_token")) as f:
        token = f.read().strip()
    conn = http.client.HTTPConnection(*SERVICES["opencode"], timeout=10)
    conn.request("POST", "/api/pair", body=b"{}", headers={"Content-Type": "application/json", "Authorization":
                 "Basic " + base64.b64encode(f"opencode:{token}".encode()).decode()})
    return json.loads(conn.getresponse().read())["code"]


def record(lid, ip):
    """访问统计（面板显示）。"""
    with _lock:
        p = os.path.join(STATE, f"{lid}.stats")
        try:
            with open(p) as f:
                st = json.load(f)
        except (OSError, ValueError):
            st = {"visits": 0, "ips": []}
        st["visits"] += 1
        st["last"] = time.time()
        if ip and ip not in st["ips"]:
            st["ips"] = (st["ips"] + [ip])[-20:]
        with open(p + ".tmp", "w") as f:
            json.dump(st, f)
        os.replace(p + ".tmp", p)


def cookie_value(link):
    exp = int(link["expires"])
    mac = hmac.new(SECRET, f"{link['id']}.{exp}.{link['pw']['salt']}".encode(), hashlib.sha256).hexdigest()
    return f"{exp}.{mac}"


def check_password(link, pw):
    p = link.get("pw") or {}
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(p["salt"]), int(p["iter"]))
    return hmac.compare_digest(dk.hex(), p["hash"])


def allowed(perms, method, path, body=None):
    """这个链接的权限是否允许这个请求。"""
    if path.startswith("/api/share"):
        return False
    if "full" in perms:
        return True
    if path.startswith(FULL_ONLY_PREFIX):
        return False
    if method in ("GET", "HEAD"):
        if path in FULL_ONLY_GET:
            return False
        if path in MANAGE_GET:
            return "manage" in perms
        return path == "/" or path.startswith("/api/") or path in ("/favicon.ico", "/glass_gl.js")
    if method == "POST" and "manage" in perms and path in MANAGE_POST:
        if path == "/api/docker/action":  # 只允许启停已有容器，不能删除
            try:
                return json.loads(body or b"{}").get("action") in ("start", "stop", "restart")
            except ValueError:
                return False
        return True
    return False


PAGE_CSS = """<style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0e100d;color:#e8ebe4;
font:15px/1.5 Inter,Ubuntu,system-ui,sans-serif}.box{width:min(380px,90vw);background:#171a15;border:1px solid #262b23;border-radius:16px;
padding:28px}h1{font-size:19px;margin:0 0 6px}p{color:#8e9689;margin:0 0 18px;font-size:13.5px}input{width:100%;box-sizing:border-box;
height:40px;border-radius:10px;border:1px solid #343a30;background:#121411;color:#e8ebe4;padding:0 12px;font:inherit}
button{margin-top:12px;width:100%;height:40px;border:0;border-radius:10px;background:#76b900;color:#fff;font:inherit;font-weight:600;cursor:pointer}
.err{color:#f0524a;font-size:13px;margin-top:10px}.logo{width:30px;height:30px;border-radius:9px;background:#76b900;margin-bottom:14px}</style>"""


def page(title, msg, form="", err=""):
    return (f"<!doctype html><html><head><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
            f"<title>{html.escape(title)}</title>{PAGE_CSS}</head><body><div class=box><div class=logo></div><h1>{html.escape(title)}</h1>"
            f"<p>{html.escape(msg)}</p>{form}{f'<div class=err>{html.escape(err)}</div>' if err else ''}</div></body></html>").encode()


CHAT_PAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "share_chat.html")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"  # 每个请求一条连接，流式响应直接写到关闭

    def log_message(self, *a):
        pass

    def client_ip(self):
        return (self.headers.get("X-Forwarded-For") or self.client_address[0]).split(",")[0].strip()

    def send_bytes(self, code, body, ctype="text/html; charset=utf-8", extra=()):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Robots-Tag", "noindex")
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def deny(self, msg="This share link does not allow that."):
        if self.path.startswith("/api/") or self.path.startswith("/_share/v1"):
            return self.send_bytes(403, json.dumps({"error": msg}).encode(), "application/json")
        return self.send_bytes(403, page("Not available", msg))

    def handle_any(self):
        link, svc = link_for_host(self.headers.get("Host"))
        now = time.time()
        if not link or link.get("revoked") or now > link.get("expires", 0):
            return self.send_bytes(410, page("Link unavailable", "This share link has expired or was turned off."))
        perms = set(link.get("perms") or ["view"]) | {"view"}
        u = urlparse(self.path)
        path = u.path
        if svc:
            return self.handle_service(link, svc, perms, u)
        # 密码
        if link.get("pw"):
            ck = f"ss_{link['id']}"
            cookies = dict(c.strip().split("=", 1) for c in (self.headers.get("Cookie") or "").split(";") if "=" in c)
            authed = hmac.compare_digest(cookies.get(ck, ""), cookie_value(link))
            if path == "/_share/login" and self.command == "POST":
                key = (link["id"], self.client_ip())
                recent = [t for t in _fails.get(key, []) if now - t < 600]
                if len(recent) >= 8:
                    return self.send_bytes(429, page("Too many attempts", "Try again in a few minutes."))
                n = int(self.headers.get("Content-Length") or 0)
                pw = parse_qs(self.rfile.read(min(n, 4096)).decode(errors="replace")).get("password", [""])[0]
                if pw and check_password(link, pw):
                    _fails.pop(key, None)
                    attrs = f"Path=/; Max-Age={max(60, int(link['expires'] - now))}; HttpOnly; Secure; SameSite=Lax"
                    self.send_response(303)
                    self.send_header("Location", "/")
                    self.send_header("Set-Cookie", f"{ck}={cookie_value(link)}; {attrs}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                _fails[key] = recent + [now]
                return self.send_bytes(401, self.login_page(link, "Wrong password."))
            if not authed:
                if path.startswith("/api/") or path.startswith("/_share/v1"):
                    return self.send_bytes(401, json.dumps({"error": "password required"}).encode(), "application/json")
                return self.send_bytes(401, self.login_page(link))
        record(link["id"], self.client_ip())
        # 网关自己的页面
        if path == "/_share/chat":
            if "chat" not in perms:
                return self.deny()
            with open(CHAT_PAGE, "rb") as f:
                return self.send_bytes(200, f.read())
        if path.startswith("/_share/v1/"):
            if "chat" not in perms or path not in ("/_share/v1/models", "/_share/v1/chat/completions"):
                return self.deny()
            body = None
            if self.command == "POST":
                n = int(self.headers.get("Content-Length") or 0)
                if n > 20 * 2 ** 20:
                    return self.deny("Request too large.")
                body = self.rfile.read(n)
            return self.proxy(ROUTER, path.replace("/_share", "", 1) + (f"?{u.query}" if u.query else ""), link, body)
        if path.startswith("/_share/go/"):
            target = path.split("/")[3] if len(path.split("/")) > 3 else ""
            if "full" not in perms or target not in SERVICES:
                return self.deny()
            dest = service_url(link["id"], target)
            if not dest:
                return self.send_bytes(503, page("Starting", "This service's link is still being opened. Try again in half a minute."))
            nxt = "/" + "/".join(path.split("/")[4:]) + (f"?{u.query}" if u.query else "")
            if target == "opencode":
                try:
                    nxt = f"/auth/connect/{opencode_pair()}"
                except Exception as e:  # noqa: BLE001
                    return self.send_bytes(502, page("opencode unavailable", str(e)[:200]))
            q = f"t={handoff_token(link, target)}&next={quote(nxt, safe='')}"
            self.send_response(302)
            self.send_header("Location", f"{dest}/_share/enter?{q}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path.startswith("/_share/"):
            return self.deny()
        body = None
        if self.command in ("POST", "PUT", "PATCH", "DELETE"):
            n = int(self.headers.get("Content-Length") or 0)
            if n > 50 * 2 ** 20:
                return self.deny("Request too large.")
            body = self.rfile.read(n)
        if not allowed(perms, self.command, path, body):
            return self.deny()
        if (self.headers.get("Upgrade") or "").lower() == "websocket":
            return self.websocket(link)
        return self.proxy(UPSTREAM, self.path, link, body)

    def handle_service(self, link, svc, perms, u):
        """Open WebUI / opencode 的单独隧道：只给完全控制；有密码时凭主链接给的一次性令牌或本主机的 cookie 进入。"""
        if "full" not in perms:
            return self.deny()
        ck = f"ss_{link['id']}"
        if u.path == "/_share/enter":
            q = parse_qs(u.query)
            if not handoff_ok(link, svc, q.get("t", [""])[0]):
                return self.send_bytes(403, page("Link expired", "Open this from the shared dashboard again."))
            nxt = q.get("next", ["/"])[0]
            if not nxt.startswith("/") or nxt.startswith("//"):
                nxt = "/"
            self.send_response(302)
            self.send_header("Location", nxt)
            if link.get("pw"):
                self.send_header("Set-Cookie", f"{ck}={cookie_value(link)}; Path=/; Max-Age={max(60, int(link['expires'] - time.time()))}; HttpOnly; Secure; SameSite=Lax")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if link.get("pw"):
            cookies = dict(c.strip().split("=", 1) for c in (self.headers.get("Cookie") or "").split(";") if "=" in c)
            if not hmac.compare_digest(cookies.get(ck, ""), cookie_value(link)):
                return self.send_bytes(401, page("Open from the dashboard", "Open this service from the shared Spark dashboard (Quick Actions)."))
        record(link["id"], self.client_ip())
        body = None
        if self.command in ("POST", "PUT", "PATCH", "DELETE"):
            n = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(n)
        if (self.headers.get("Upgrade") or "").lower() == "websocket":
            return self.websocket(link, SERVICES[svc], keep_host=True)
        return self.proxy(SERVICES[svc], self.path, link, body, keep_host=True)

    def login_page(self, link, err=""):
        form = ("<form method=post action=/_share/login><input type=password name=password placeholder=Password autofocus>"
                "<button>Continue</button></form>")
        return page("Spark", f"{link.get('name') or 'This shared link'} is password-protected.", form, err)

    def upstream_headers(self, link, host, keep_host=False):
        h = {}
        for k, v in self.headers.items():
            if k.lower() in HOP or k.lower() in ("cookie", "x-forwarded-for", "x-spark-share") or \
                    (not keep_host and k.lower() in ("origin", "referer")):
                continue
            h[k] = v
        # 去掉本网关的登录 cookie，其他（如 Jupyter / VS Code 的）照传
        ck = "; ".join(c.strip() for c in (self.headers.get("Cookie") or "").split(";") if c.strip() and not c.strip().startswith("ss_"))
        if ck:
            h["Cookie"] = ck
        if keep_host:  # 应用按访问者的地址生成链接 / WebSocket
            h["Host"] = self.headers.get("Host")
            h["X-Forwarded-Proto"] = "https"
            h["X-Forwarded-Host"] = self.headers.get("Host")
            h["X-Forwarded-For"] = self.client_ip()
        else:
            if self.headers.get("Origin"):
                h["Origin"] = f"http://{host}"
            h["Host"] = host
        h["X-Spark-Share"] = link["id"]
        return h

    def proxy(self, target, path, link, body=None, keep_host=False):
        host = f"{target[0]}:{target[1]}" if target == ROUTER else "localhost:11000"
        keep_host = keep_host or (target == UPSTREAM and urlparse(path).path.startswith(KEEP_HOST_PREFIX))
        h = self.upstream_headers(link, host, keep_host)
        inject = self.command == "GET" and urlparse(path).path == "/" and target == UPSTREAM
        if inject:
            h.pop("Accept-Encoding", None)  # 需要明文 HTML 才能注入分享信息
        if body is not None:
            h["Content-Length"] = str(len(body))
        try:
            conn = http.client.HTTPConnection(*target, timeout=3600)
            conn.request(self.command, path, body=body, headers=h)
            r = conn.getresponse()
        except OSError as e:
            return self.send_bytes(502, page("Unavailable", f"Spark is not reachable right now ({e})."))
        if inject and r.status == 200:
            data = r.read()
            info = {"perms": sorted(set(link.get("perms") or []) | {"view"}), "expires": link["expires"], "name": link.get("name")}
            data = data.replace(b"<head>", b"<head><script>window.SPARK_SHARE=" + json.dumps(info).encode() + b";</script>", 1)
            return self.send_bytes(200, data)
        self.send_response(r.status, r.reason)
        for k, v in r.getheaders():
            if k.lower() in HOP or k.lower() == "content-length":
                continue
            self.send_header(k, v)
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            while True:
                chunk = r.read1(65536) if hasattr(r, "read1") else r.read(65536)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except OSError:
            pass
        finally:
            conn.close()

    def websocket(self, link, target=UPSTREAM, keep_host=False):
        """只有 full 权限会走到这里（终端、VS Code、Jupyter、Open WebUI、opencode）：原样转发升级请求，再双向转发字节。"""
        up = socket.create_connection(target, timeout=30)
        keep_host = keep_host or urlparse(self.path).path.startswith(KEEP_HOST_PREFIX)
        h = self.upstream_headers(link, "localhost:11000", keep_host)
        h["Connection"] = "Upgrade"
        h["Upgrade"] = self.headers.get("Upgrade")
        req = f"{self.command} {self.path} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in h.items()) + "\r\n"
        up.sendall(req.encode())
        up.settimeout(None)
        cl = self.connection
        cl.settimeout(None)

        def pipe(a, b):
            try:
                while (d := a.recv(65536)):
                    b.sendall(d)
            except OSError:
                pass
            finally:
                for s in (a, b):
                    try:
                        s.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass

        t = threading.Thread(target=pipe, args=(up, cl), daemon=True)
        t.start()
        pipe(cl, up)
        t.join()
        self.close_connection = True

    do_GET = do_POST = do_HEAD = do_PUT = do_DELETE = do_PATCH = handle_any


if __name__ == "__main__":
    os.makedirs(STATE, exist_ok=True)
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
