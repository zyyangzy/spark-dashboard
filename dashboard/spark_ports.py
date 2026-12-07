"""端口：这台 Spark 和已连接服务器上正在监听的端口，以及把它们转发成 tailnet 里能直接打开的 https 网址。

网址是 https://<这台机器>.ts.net:<端口>/（tailscale serve，只有自己的 tailnet 能访问，不上公网）。用单独的端口而不是子路径：
网页里写死的 /api、/static 照样能用，而且和 Spark 面板不同源，临时网页碰不到面板的接口。

    浏览器 ──https──> tailscaled :P ──> Caddy 127.0.0.1:11006（按 Host 里的端口转给 localhost:P，并把 Host 改成 localhost）
                                              ├─ 本机服务：P 就是它自己的端口
                                              └─ 服务器上的服务：用户服务 spark-fwd-P（ssh -L P:…）

server.py 用 setup() 把它需要的东西传进来；这个文件不依赖 server.py，方便测试。
"""
import json, os, re, shlex, signal, socket, subprocess, threading, time
from urllib.parse import urlsplit

PROXY_PORT = 11006
IDLE_OFF = 15 * 60          # 自动转发的网页停了这么久：收回网址
LOCAL_SYSTEM = {22: "SSH", 53: "DNS", 631: "Printing", 4096: "opencode", 8080: "Open WebUI", 11434: "Ollama", 11000: "Spark", 11001: "JupyterLab", 11002: "VS Code", 11004: "Terminal", 11005: "Spark Agents", 11006: "Spark Forwarding",
                11010: "Spark Dashboard", 11020: "Model Router", 11030: "Share Links"}
OPENABLE = {11000, 11001, 11002}

# 在目标机器上跑（python3 -，只用标准库）：列出监听的端口和自己的进程；对没见过的端口请求一次 / 看是不是网页
SCAN = r'''
import html, json, os, re, socket, sys, http.client
known = set(json.loads(%KNOWN%))
me = os.getuid(); socks = {}
def ip(h):
    b = bytes.fromhex(h)
    if len(b) == 4: return socket.inet_ntop(socket.AF_INET, b[::-1])
    return socket.inet_ntop(socket.AF_INET6, b"".join(b[i:i+4][::-1] for i in range(0, 16, 4)))
for f in ("/proc/net/tcp", "/proc/net/tcp6"):
    try: lines = open(f).read().splitlines()[1:]
    except OSError: continue
    for l in lines:
        x = l.split()
        if x[3] == "0A":
            a, p = x[1].split(":")
            socks[x[9]] = (ip(a), int(p, 16), int(x[7]))
owner = {}
for d in os.listdir("/proc"):
    if not d.isdigit(): continue
    try:
        for fd in os.listdir("/proc/%s/fd" % d):
            try: t = os.readlink("/proc/%s/fd/%s" % (d, fd))
            except OSError: continue
            if t.startswith("socket:[") and t[8:-1] in socks: owner.setdefault(t[8:-1], []).append(int(d))
    except OSError: pass
out = {}
for ino, (a, p, uid) in socks.items():
    e = out.setdefault(p, {"port": p, "addrs": [], "pid": None, "uid": uid, "own": uid == me})
    if a not in e["addrs"]: e["addrs"].append(a)
    if uid == me: e["own"] = True
    if ino in owner and not e["pid"]: e["pid"] = min(owner[ino])
for e in out.values():
    if e["pid"]:
        d = "/proc/%d/" % e["pid"]
        try: e["cmd"] = open(d + "cmdline", "rb").read().replace(b"\0", b" ").decode("utf-8", "replace").strip()[:400]
        except OSError: pass
        try: e["cwd"] = os.readlink(d + "cwd")
        except OSError: pass
        try:
            e["cgroup"] = open(d + "cgroup").read().strip()[-200:]
            e["start"] = open(d + "stat").read().rsplit(")", 1)[1].split()[19]
        except (OSError, IndexError): pass
def probe(e):
    a = e["addrs"]; h = "127.0.0.1" if {"0.0.0.0", "127.0.0.1", "::"} & set(a) else a[0]
    try:
        c = http.client.HTTPConnection(h, e["port"], timeout=1.5)
        c.request("GET", "/", headers={"Accept": "text/html", "User-Agent": "spark-ports"})
        r = c.getresponse(); ct = r.getheader("Content-Type") or ""; b = r.read(65536).decode("utf-8", "replace") if "html" in ct else ""
        m = re.search(r"<title[^>]*>([^<]{1,200})", re.sub(r"<!--.*?-->", "", b, flags=re.S), re.I); t = html.unescape(m.group(1)) if m and r.status < 400 else ""
        return {"kind": "web" if "html" in ct and r.status not in (404, 405) or r.status in (301, 302, 303, 307, 308, 401) else "api", "title": " ".join(t.split())}
    except Exception: return {"kind": "tcp", "title": ""}
from concurrent.futures import ThreadPoolExecutor
new = [e for e in out.values() if e["own"] and e["pid"] and "%d:%d" % (e["port"], e["pid"]) not in known and e["port"] not in (22, 53)][:40]
with ThreadPoolExecutor(8) as ex:
    for e, r in zip(new, ex.map(probe, new)): e["probe"] = r
ips = set()
try:
    import subprocess; ips = set(subprocess.run(["hostname", "-I"], capture_output=True, text=True, timeout=5).stdout.split())
except Exception: pass
print("@@SPARK@@" + json.dumps({"ports": sorted(out.values(), key=lambda e: e["port"]), "ips": sorted(ips), "host": socket.gethostname(), "uid": me}))
'''

# 结束占用：先核对端口现在还是这个进程在听（同一个启动时刻），再 TERM，5 秒后还在才 KILL
KILL = r'''
import os, signal, sys, time
pid, start = %PID%, %START%
def st():
    try: return open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[19]
    except (OSError, IndexError): return None
if st() != start: print("gone"); sys.exit()
os.kill(pid, signal.SIGTERM)
for i in range(25):
    time.sleep(.2)
    if st() != start: print("ended"); sys.exit()
os.kill(pid, signal.SIGKILL); print("killed")
'''

S = None                    # setup() 传进来的依赖
lock, fwd_lock = threading.Lock(), threading.RLock()   # fwd_lock：一次只改一个转发（可能要等隧道连上）
scans, probes, forwards = {}, {}, []
scan_locks = {}


class Deps:
    """server.py 提供：conf 目录、servers()、ssh_cmd(srv, *args)、env、containers()、stop_container(id)、models() -> {端口: {...}}、remote_models()"""
    def __init__(self, **kw):
        self.__dict__.update(kw)


def setup(**kw):
    global S
    S = Deps(**kw)
    try:
        with open(_file()) as f:
            forwards[:] = json.load(f)
    except (OSError, ValueError):
        pass


def _file():
    return os.path.join(S.conf, "forwards.json")


def save():
    tmp = _file() + ".tmp"
    with open(tmp, "w") as f:
        json.dump(forwards, f, indent=1)
    os.replace(tmp, _file())


def _run(*cmd, timeout=20, input=None):
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout, input=input, env={**os.environ, **S.env})


def _srv(name):
    srv = next((x for x in S.servers() if x["name"] == name), None)
    if not srv:
        raise ValueError(f"unknown server {name}")
    return srv


def _py(server, code, timeout=25):
    if server == "local":
        r = _run("python3", "-I", "-", input=code, timeout=timeout)
    else:
        r = _run(*S.ssh_cmd(_srv(server), "python3 -I -"), input=code, timeout=timeout)
    if r.returncode:
        raise RuntimeError((r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1][:200])
    return r.stdout


def scan(server, max_age=8):
    """一台机器上的监听端口（短时间内的重复请求用缓存；同一台机器同时只扫一次）。"""
    with lock:
        lk = scan_locks.setdefault(server, threading.Lock())
    with lk:
        old = scans.get(server)
        if old and time.time() - old["t"] < max_age:
            if old.get("error") and not old["ports"]:
                raise RuntimeError(old["error"])
            return old
        known = [k for k in probes.get(server, {}) if time.time() - probes[server][k]["t"] < (600 if probes[server][k]["kind"] != "tcp" else 30)]
        try:
            out = _py(server, SCAN.replace("%KNOWN%", repr(json.dumps(known))))
            d = json.loads(next(x for x in out.splitlines() if x.startswith("@@SPARK@@"))[9:])
        except (StopIteration, subprocess.TimeoutExpired, RuntimeError, OSError) as e:
            scans[server] = {"t": time.time(), "ports": [], "ips": (old or {}).get("ips") or [], "error": str(e)[:200] or "no answer"}
            raise RuntimeError(f"{server}: {scans[server]['error']}")
        pr = probes.setdefault(server, {})
        live = set()
        for e in d["ports"]:
            k = f"{e['port']}:{e.get('pid')}"
            live.add(k)
            if e.get("probe"):
                pr[k] = {**e.pop("probe"), "t": time.time()}
            e.update({x: pr[k][x] for x in ("kind", "title")} if k in pr else {"kind": "tcp", "title": ""})
        for k in [k for k in pr if k not in live]:
            pr.pop(k)
        scans[server] = {"t": time.time(), **d}
        return scans[server]


# ---- tailscale serve

def ts_map():
    """已经挂出去的：{公开端口: 后端网址}，和这台机器的域名。"""
    r = _run("tailscale", "serve", "status", "--json")
    d = json.loads(r.stdout or "{}") if r.returncode == 0 else {}
    out, host = {}, ""
    for hp, w in (d.get("Web") or {}).items():
        h, _, p = hp.rpartition(":")
        host = host or h
        out[int(p)] = ((w.get("Handlers") or {}).get("/") or {}).get("Proxy") or ""
    for p in d.get("TCP") or {}:
        out.setdefault(int(p), "")
    return out, host or ts_host()


_host = [""]


def ts_host():
    if not _host[0]:
        try:
            _host[0] = (json.loads(_run("tailscale", "status", "--json", "--peers=false").stdout)["Self"]["DNSName"] or "").rstrip(".")
        except (ValueError, KeyError, OSError, subprocess.SubprocessError):
            pass
    return _host[0]


def public_url(p, host=None):
    return f"https://{host or ts_host()}{'' if p == 443 else f':{p}'}/"


def _listening(port):
    for fam, a in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        try:
            with socket.socket(fam) as s:
                s.settimeout(.5)
                if s.connect_ex((a, port)) == 0:
                    return True
        except OSError:
            pass
    return False


def _pick(port, tmap):
    used = set(tmap) | {f["public"] for f in forwards}
    for p in [port, *range(21000, 22000)]:
        if p >= 1024 and p not in used and p not in LOCAL_SYSTEM and not _listening(p):
            return p
    raise RuntimeError("no free port left")


def _tunnel(f):
    """服务器上的端口：一条常驻的 ssh -L（systemd 用户服务，断了自动重连，面板重启也不断）。"""
    unit = f"spark-fwd-{f['public']}"
    if _run("systemctl", "--user", "is-active", unit).stdout.strip() in ("active", "activating"):
        return
    _run("systemctl", "--user", "reset-failed", unit)
    cmd = S.ssh_cmd(_srv(f["server"]))
    ssh = [cmd[0], "-N", "-o", "ExitOnForwardFailure=yes", "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
           "-L", f"127.0.0.1:{f['public']}:{f['dest']}:{f['port']}", *cmd[1:]]
    r = _run("systemd-run", "--user", "--collect", f"--unit={unit}", f"--description=Spark forward {f['server']}:{f['port']}",
             "-p", "Restart=always", "-p", "RestartSec=5", "-p", "StartLimitIntervalSec=0", "--", *ssh)
    if r.returncode:
        raise RuntimeError(r.stderr.strip()[-200:] or "could not start the tunnel")


def _publish(p):
    r = _run("tailscale", "serve", "--bg", "--yes", f"--https={p}", f"http://127.0.0.1:{PROXY_PORT}")
    if r.returncode:
        raise RuntimeError((r.stderr or r.stdout).strip()[-300:] or "tailscale serve failed")


def _unpublish(f):
    tmap, _ = ts_map()
    if tmap.get(f["public"]) == f"http://127.0.0.1:{PROXY_PORT}":   # 只收回自己挂的
        r = _run("tailscale", "serve", "--yes", f"--https={f['public']}", "off")
        if r.returncode:
            raise RuntimeError((r.stderr or r.stdout).strip()[-300:] or "tailscale serve failed")
    if f["server"] != "local":
        _run("systemctl", "--user", "stop", f"spark-fwd-{f['public']}")


def _existing(server, port, tmap, host):
    """这个端口已经有网址了：自己转发的，或者本来就用 tailscale serve 挂着的（Open WebUI、opencode…）。"""
    f = next((f for f in forwards if f["server"] == server and f["port"] == port), None)
    if f:
        return public_url(f["public"], host), f
    if server == "local":
        for p, u in tmap.items():
            if re.fullmatch(rf"http://(?:127\.0\.0\.1|localhost):{port}/?", u or ""):
                return public_url(p, host), None
    return None, None


def forward(server, port, auto=False):
    port = int(port)
    with fwd_lock:
        tmap, host = ts_map()
        if not host:
            raise RuntimeError("Tailscale is not connected on this Spark")
        url, f = _existing(server, port, tmap, host)
        if f and not auto and f.get("auto"):
            f["auto"] = False    # 手动点过的：一直留着
            save()
        if url:
            return {"url": url, "server": server, "port": port}
        e = next((x for x in scan(server, 2)["ports"] if x["port"] == port), None)
        if not e:
            raise ValueError(f"nothing is listening on port {port} on {'this Spark' if server == 'local' else server}")
        if server == "local" and port in LOCAL_SYSTEM:
            raise ValueError(f"port {port} belongs to {LOCAL_SYSTEM[port]}")
        loop = {"0.0.0.0", "127.0.0.1", "::", "::1"} & set(e["addrs"])
        if server == "local":
            if not loop:
                raise ValueError(f"port {port} only listens on {e['addrs'][0]}")
            if tmap.get(port, "http://127.0.0.1:%d" % PROXY_PORT) != "http://127.0.0.1:%d" % PROXY_PORT or port < 1024:   # 自己以前挂的（记录丢了）可以接着用
                raise ValueError(f"the address with port {port} is already used for something else")
            public, dest = port, "localhost"
        else:
            public, dest = _pick(port, tmap), "localhost" if loop else next((a for a in e["addrs"] if ":" not in a), e["addrs"][0])
        f = {"server": server, "port": port, "public": public, "dest": dest, "auto": bool(auto), "created": time.time(), "title": e.get("title") or ""}
        try:
            if server != "local":
                _tunnel(f)
                for _ in range(40):
                    if _listening(public):
                        break
                    time.sleep(.25)
                else:
                    raise RuntimeError(f"could not reach port {port} on {server}")
            _publish(public)
        except Exception:
            if server != "local":
                _run("systemctl", "--user", "stop", f"spark-fwd-{public}")
            raise
        forwards.append(f)
        save()
        return {"url": public_url(public, host), "server": server, "port": port}


def unforward(server, port):
    with fwd_lock:
        f = next((f for f in forwards if f["server"] == server and f["port"] == int(port)), None)
        if f:
            _unpublish(f)
            forwards.remove(f)
            save()
    return {"ok": True}


# ---- 对话里的网址 -> 转发后的网址

PRIVATE = re.compile(r"^(?:localhost|127\.\d+\.\d+\.\d+|0\.0\.0\.0|\[::1?\]|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(?:1[6-9]|2\d|3[01])\.\d+\.\d+|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+)$")
LOOP = re.compile(r"^(?:localhost|127\.\d+\.\d+\.\d+|0\.0\.0\.0|\[::1?\])$")


def resolve(target, url):
    """这个网址指的是哪台机器的哪个端口：(服务器, 端口)；不是已连接机器上的就是 None。"""
    u = urlsplit(url)
    try:
        port = u.port
    except ValueError:
        return None
    host = (u.netloc.rsplit("@", 1)[-1].rsplit(":", 1)[0] if port else u.netloc).lower()
    if u.scheme != "http" or not port:
        return None
    names = ["local"] + [x["name"] for x in S.servers()]
    if LOOP.match(host):
        return (target, port) if target in names else None
    for s in S.servers():
        if host in (s["host"].lower(), s["name"].lower(), s["host"].lower().split(".")[0]):
            return s["name"], port
    if PRIVATE.match(host):
        for n in sorted(names, key=lambda n: n != target):
            try:
                if host in scan(n, 300)["ips"]:
                    return n, port
            except RuntimeError:
                continue
    elif host == os.uname().nodename.lower() or host == ts_host().lower():
        return "local", port
    return None


def open_url(target, url, auto=False):
    hit = resolve(target, url)
    if not hit:
        return {"url": url, "forwarded": False}
    if auto:   # 自动的只管自己启动的、确实是网页 / HTTP 服务的端口
        e = next((x for x in scan(hit[0], 2)["ports"] if x["port"] == hit[1]), None)
        if not e or not e["own"] or e["kind"] == "tcp":
            return {"url": url, "forwarded": False}
    r = forward(*hit, auto=auto)
    u = urlsplit(url)
    return {**r, "url": r["url"] + (u.path.lstrip("/") + (f"?{u.query}" if u.query else "") + (f"#{u.fragment}" if u.fragment else "")), "base": r["url"], "forwarded": True}


def links():
    """页面用：已有的转发（把对话里的网址直接换掉，不用再问服务器）。"""
    host = ts_host()
    srv = {s["name"]: s for s in S.servers()}
    out = []
    for f in list(forwards):
        s = srv.get(f["server"])
        out.append({"server": f["server"], "port": f["port"], "url": public_url(f["public"], host),
                    "hosts": sorted(set((scans.get(f["server"]) or {}).get("ips") or []) | ({s["host"], s["name"]} if s else set()))})
    return out


# ---- 列表（Overview 的 Ports）

def _name(e):
    """没有标题时，从命令行取个看得懂的名字：python3 -m http.server → http.server；python3 app.py → app.py"""
    a = (e.get("cmd") or "").split()
    if not a:
        return ""
    b = os.path.basename(a[0])
    if re.match(r"(?:python|node|bun|deno|ruby|java|perl|bash|sh|uv)[\d.]*$", b):
        if "-m" in a[:-1]:
            return a[a.index("-m") + 1]
        s = next((x for x in a[1:] if not x.startswith("-") and x != "run"), "")
        return os.path.basename(s) or b
    return b


def view(refresh=False):
    names = ["local"] + [s["name"] for s in S.servers()]
    res, errs = {}, {}

    def one(n):
        try:
            res[n] = scan(n, 2 if refresh else 8)
        except Exception as e:
            errs[n] = str(e).split(": ", 1)[-1][:200]
    ts = [threading.Thread(target=one, args=(n,), daemon=True) for n in names]
    [t.start() for t in ts]
    end = time.time() + 12   # 连不上的服务器不拖住整张表
    [t.join(max(0, end - time.time())) for t in ts]
    try:
        tmap, host = ts_map()
    except Exception:
        tmap, host = {}, ""
    try:
        ctr = {p: c for c in S.containers() if c["state"] == "running" for p in c["ports"]}
    except Exception:
        ctr = {}
    models, rmodels = S.models(), S.remote_models()   # {端口: {"model", "engine", "container"}}；{(服务器, 远程端口): {…, "lport"}}
    mine = {f["public"] for f in forwards if f["server"] != "local"}
    lports = {m["lport"] for m in rmodels.values() if m.get("lport")}
    rows = []
    for n in names:
        for e in (res.get(n) or {"ports": []})["ports"]:
            p = e["port"]
            m = models.get(p) if n == "local" else rmodels.get((n, p))
            c = ctr.get(p) if n == "local" else None
            url, f = _existing(n, p, tmap, host) if host else (None, None)
            if n == "local":
                if p in mine or p in lports or (p in tmap and not url and not e["pid"] and not c):   # 自己的隧道、tailscaled 的监听：不是服务
                    continue
                if all(a.startswith("100.") or a.startswith("fd7a:115c") for a in e["addrs"]):
                    continue
            elif not e["own"] and not m:   # 公用服务器上别人的端口不列
                continue
            system = not m and ((n == "local" and (p in LOCAL_SYSTEM or not (e["own"] or c))) or (n != "local" and p == 22))
            minor = system or (not url and not m and not c and e["kind"] != "web" and p >= 32768)   # 编辑器 / 助手自己开的临时端口：收起来
            if n == "local" and p in OPENABLE:
                url = {11000: public_url(443, host), 11001: public_url(443, host) + "jupyter/", 11002: public_url(443, host) + "code/"}[p]
            rows.append({"server": n, "port": p, "pid": e.get("pid"), "start": e.get("start"), "kind": "model" if m else "web" if c and e["kind"] == "tcp" else e["kind"],
                         "title": (m or {}).get("model") or (LOCAL_SYSTEM.get(p) if n == "local" else None) or e.get("title") or (c or {}).get("name") or _name(e) or f"Port {p}",
                         "engine": (m or {}).get("engine"), "container": (m or {}).get("container") or (c or {}).get("name"), "cmd": e.get("cmd") or "", "cwd": e.get("cwd") or "",
                         "system": system, "minor": minor, "url": url, "forwarded": bool(f), "auto": bool(f and f.get("auto")),
                         "can_end": not system and bool(c or (m or {}).get("container") or (e["own"] and e.get("pid") and e.get("start"))),
                         "can_forward": not url and not system})
    seen = {(r["server"], r["port"]) for r in rows}
    for f in forwards:   # 网址还在、服务已经停了
        if (f["server"], f["port"]) not in seen:
            rows.append({"server": f["server"], "port": f["port"], "kind": "web", "title": f.get("title") or f"Port {f['port']}", "url": public_url(f["public"], host), "forwarded": True,
                         "auto": bool(f.get("auto")), "down": True, "unknown": f["server"] in errs or f["server"] not in res, "system": False, "minor": False, "can_end": False, "can_forward": False, "cmd": "", "cwd": ""})
    rows.sort(key=lambda r: (r["minor"], r["kind"] != "model", not r["url"], r["server"] != "local", r["server"], r["port"]))
    return {"ports": rows, "errors": errs, "host": host, "servers": names}


def end(server, port, pid=None):
    """结束占用这个端口的程序。容器 → 停容器；systemd 用户服务 → 停服务（不然会被拉起来）；其他 → 结束进程。"""
    port = int(port)
    e = next((x for x in scan(server, 0)["ports"] if x["port"] == port), None)
    if not e:
        return {"ok": True, "how": "gone"}
    if server == "local":
        if port in LOCAL_SYSTEM:
            raise ValueError(f"port {port} belongs to {LOCAL_SYSTEM[port]}")
        m = S.models().get(port) or {}
        c = next((c for c in S.containers() if c["state"] == "running" and (port in c["ports"] or (m.get("container") and c["name"] == m["container"]))), None)
        if c:
            S.stop_container(c["id"])
            scans.pop(server, None)
            return {"ok": True, "how": "container"}
    if not e["own"] or not e.get("pid") or not e.get("start"):
        raise ValueError("this port belongs to another user")
    if pid and int(pid) != e["pid"]:
        raise ValueError("another program is using this port now; refresh and try again")
    m = re.search(r"/user@\d+\.service/(?:[^/]+\.slice/)*([^/]+\.service)(?:/|$)", e.get("cgroup") or "")
    if server == "local" and m and not m.group(1).startswith("user@"):
        unit = m.group(1)
        if unit == "spark-agents.service":   # 对话里启动的程序：只结束它自己
            unit = None
        elif unit.startswith("spark-"):
            raise ValueError(f"port {port} belongs to Spark ({unit})")
        if unit:
            r = _run("systemctl", "--user", "stop", unit, timeout=60)
            if r.returncode:
                raise RuntimeError(r.stderr.strip()[-200:])
            scans.pop(server, None)
            return {"ok": True, "how": "service"}
    out = _py(server, KILL.replace("%PID%", str(int(e["pid"]))).replace("%START%", repr(str(e["start"]))))
    scans.pop(server, None)
    return {"ok": True, "how": out.strip()}


def restore():
    """面板启动时：重启机器后隧道没了，补上；网址也核对一遍。"""
    for f in list(forwards):
        try:
            if f["server"] != "local":
                _tunnel(f)
            if f["public"] not in ts_map()[0]:
                _publish(f["public"])
        except Exception:
            pass


def loop():
    restore()
    gone = {}
    while True:
        time.sleep(60)
        for f in list(forwards):
            k = (f["server"], f["port"])
            try:
                up = any(e["port"] == f["port"] for e in scan(f["server"], 50)["ports"])
            except Exception:
                continue   # 服务器连不上：不知道停没停，先留着
            if up:
                gone.pop(k, None)
            elif f.get("auto") and time.time() - gone.setdefault(k, time.time()) > IDLE_OFF:
                try:
                    unforward(*k)
                    gone.pop(k, None)
                except Exception:
                    pass
