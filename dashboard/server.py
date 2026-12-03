#!/usr/bin/env python3
# Spark Dashboard 后端：DGX Dashboard 的轻量替代。
# 系统/网络监控 + Ollama / vLLM 模型管理 + Docker 管理，经 Caddy (端口 11000) 统一对外。
import glob, hashlib, html, pwd, secrets, signal, http.client, json, os, re, shlex, shutil, socket, subprocess, sys, threading, time
import base64, tempfile, urllib.parse, urllib.request, uuid, xml.etree.ElementTree as ET
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs, quote, urlencode

HOST, PORT = "127.0.0.1", 11010
HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
CONF = os.path.join(HOME, ".config/spark")
TOKEN_FILE = os.path.join(CONF, "jupyter_token")
HF_TOKEN_FILE = os.path.join(CONF, "hf_token")
VSCODE_TOKEN_FILE = os.path.join(CONF, "vscode_token")
HF_CACHE = os.path.join(HOME, ".cache/huggingface")
OLLAMA = "http://127.0.0.1:11434"
VLLM_IMAGE = "nvcr.io/nvidia/vllm"
VLLM_DEFAULT_TAG = "26.10-py3"
SPARK_CTL = "/usr/local/bin/spark-ctl"
UA = {"User-Agent": "spark-dashboard/1.0"}
# 只接受本机地址，防 DNS rebinding
ALLOWED_HOST = re.compile(r"^(localhost|127\.0\.0\.1|[\w-]+\.localhost|[\w-]+\.[\w-]+\.ts\.net)(:\d+)?$")


def run(*cmd, timeout=5):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def num(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None


def fetch(url, timeout=15, headers=None):
    req = urllib.request.Request(url, headers={**UA, **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode()


_cache = {}


def cached(key, ttl, fn):
    hit = _cache.get(key)
    if hit and time.time() - hit[0] < ttl:
        return hit[1]
    val = fn()
    _cache[key] = (time.time(), val)
    return val


def read_file(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def write_secret(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(value)


def dir_size(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            try:
                total += os.stat(os.path.join(root, f)).st_size  # 跟随链接：新版 HF 缓存把大文件放在共享 blobs 里
            except OSError:
                pass
    return total


# ---------- 后台任务 ----------
# Docker 镜像拉取：内存任务（Docker 自己会续传）。
# 模型下载：持久化到 JOBS_DIR，面板重启、断网、关机后都能自动续传。

jobs = {}  # 内存任务 id -> {kind, name, status, completed, total, error, started}


def new_job(kind, name):
    for j in jobs.values():
        if j["kind"] == kind and j["name"] == name and j["status"] == "running":
            raise RuntimeError("already downloading")
    jid = uuid.uuid4().hex[:8]
    jobs[jid] = {"id": jid, "kind": kind, "name": name, "status": "running", "detail": "",
                 "completed": 0, "total": 0, "error": None, "started": time.time()}
    return jobs[jid]


def finish(job, error=None):
    job["status"] = "error" if error else "done"
    job["error"] = error
    job["finished"] = time.time()


def prune_jobs():
    for jid in [k for k, j in jobs.items() if j.get("finished") and time.time() - j["finished"] > 600]:
        del jobs[jid]


JOBS_DIR = os.path.join(HOME, ".local/share/spark/jobs")
HF_FETCH = os.path.join(HERE, "hf_fetch.py")
USER_ENV = {"XDG_RUNTIME_DIR": f"/run/user/{os.getuid()}",
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path=/run/user/{os.getuid()}/bus"}
ollama_threads = {}  # jid -> Thread


def _job_path(jid, name="job.json"):
    return os.path.join(JOBS_DIR, jid, name)


def _read_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def _write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump(data, f)
    os.replace(path + ".tmp", path)


def _unit(jid):
    return f"spark-dl-{jid}"


def _unit_alive(jid):
    st = subprocess.run(["systemctl", "--user", "is-active", _unit(jid)], capture_output=True, text=True,
                        env={**os.environ, **USER_ENV}).stdout.strip()
    return st in ("active", "activating", "reloading")


def disk_jobs():
    out = []
    if not os.path.isdir(JOBS_DIR):
        return out
    for jid in os.listdir(JOBS_DIR):
        meta = _read_json(_job_path(jid))
        if not meta:
            continue
        st = _read_json(_job_path(jid, "state.json"), {})
        out.append({**meta, **{k: st.get(k) for k in ("status", "total", "completed", "attempt", "last_error",
                                                       "files_total", "files_done", "updated", "detail")}})
    return out


def job_view(j):
    """统一给前端的任务视图。status: running / retrying / interrupted / paused / done / error"""
    status = j.get("status") or "running"
    if j.get("paused") and status not in ("done", "error"):
        status = "paused"
    elif status in ("running", "paused") and not j.get("alive", True):
        status = "interrupted"  # 被中断，稍后自动续传
    elif status == "running" and j.get("last_error"):
        status = "retrying"  # 网络问题，下载器正在自动重试
    err = j.get("last_error") if status in ("error", "retrying", "interrupted") else None
    return {"id": j["id"], "kind": j["kind"], "name": j["name"], "status": status, "persistent": True,
            "completed": j.get("completed") or 0, "total": j.get("total") or 0, "attempt": j.get("attempt") or 0,
            "error": err, "detail": j.get("detail") or "", "started": j.get("started"),
            "files": f"{j.get('files_done') or 0}/{j['files_total']}" if j.get("files_total") else None}


def list_jobs():
    out = [{k: v for k, v in j.items() if k != "proc"} for j in jobs.values()]
    for j in disk_jobs():
        j["alive"] = _unit_alive(j["id"]) if j["kind"] == "hf" else j["id"] in ollama_threads
        out.append(job_view(j))
    return out


def start_download(kind, name):
    """新建或续传一个模型下载任务（同一模型已有未完成任务时直接续传它）。"""
    for j in disk_jobs():
        if j["kind"] == kind and j["name"] == name and j.get("status") not in ("done",):
            meta = _read_json(_job_path(j["id"]))
            meta["paused"] = False
            _write_json(_job_path(j["id"]), meta)
            if j.get("status") == "error":
                st = _read_json(_job_path(j["id"], "state.json"), {})
                _write_json(_job_path(j["id"], "state.json"), {**st, "status": "running", "last_error": None})
            _launch(meta)
            return meta
    jid = uuid.uuid4().hex[:8]
    meta = {"id": jid, "kind": kind, "name": name, "started": time.time(), "paused": False}
    _write_json(_job_path(jid), meta)
    _write_json(_job_path(jid, "state.json"), {"status": "running", "total": 0, "completed": 0, "updated": time.time()})
    _launch(meta)
    return meta


def _launch(meta):
    jid = meta["id"]
    if meta["kind"] == "hf":
        if _unit_alive(jid):
            return
        cmd = ["systemd-run", "--user", "--unit", _unit(jid), "--collect", "-q",
               "-p", "Restart=on-failure", "-p", "RestartSec=20", "-p", "RestartPreventExitStatus=2",
               "-E", f"HF_HOME={HF_CACHE}"]
        token = read_file(HF_TOKEN_FILE)
        if token:
            cmd += ["-E", f"HF_TOKEN={token}"]
        cmd += ["/usr/bin/python3", HF_FETCH, meta["name"], os.path.join(JOBS_DIR, jid)]
        subprocess.run(cmd, env={**os.environ, **USER_ENV}, capture_output=True, timeout=30)
    elif meta["kind"] in ("ollama", "image") and jid not in ollama_threads:
        worker = ollama_worker if meta["kind"] == "ollama" else image_worker
        t = threading.Thread(target=worker, args=(jid, meta["name"]), daemon=True)
        ollama_threads[jid] = t
        t.start()


def pause_job(jid):
    meta = _read_json(_job_path(jid))
    if not meta:
        return
    meta["paused"] = True
    _write_json(_job_path(jid), meta)
    if meta["kind"] == "hf":
        subprocess.run(["systemctl", "--user", "stop", _unit(jid)], env={**os.environ, **USER_ENV}, capture_output=True)


def resume_job(jid):
    meta = _read_json(_job_path(jid))
    if meta:
        start_download(meta["kind"], meta["name"])


def remove_job(jid):
    pause_job(jid)
    shutil.rmtree(os.path.join(JOBS_DIR, jid), ignore_errors=True)


def reconcile_jobs():
    """自动续传被中断的任务（面板重启、开机后），清理完成超过 10 分钟的任务。"""
    for j in disk_jobs():
        st = j.get("status")
        if st in ("done", "error"):
            if time.time() - (j.get("updated") or 0) > 600 and st == "done":
                shutil.rmtree(os.path.join(JOBS_DIR, j["id"]), ignore_errors=True)
            continue
        if not j.get("paused"):
            _launch(j)

# ---------- Ollama ----------

def ollama(path, body=None, timeout=10):
    req = urllib.request.Request(OLLAMA + path, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def try_ollama(path):
    try:
        return ollama(path, timeout=2)
    except Exception:
        return None


def ollama_worker(jid, name):
    """Ollama 自己会保留已下载的分块；这里负责断线重试，并把进度写盘。"""
    state_path = _job_path(jid, "state.json")
    delay = 5
    try:
        while True:
            meta = _read_json(_job_path(jid))
            if not meta or meta.get("paused"):
                return
            st = _read_json(state_path, {})
            layers, last_write = {}, 0
            try:
                req = urllib.request.Request(OLLAMA + "/api/pull", data=json.dumps({"model": name}).encode())
                with urllib.request.urlopen(req, timeout=600) as r:
                    for line in r:
                        if (_read_json(_job_path(jid)) or {}).get("paused"):
                            return  # 断开连接即暂停，Ollama 保留已下载部分
                        ev = json.loads(line)
                        if ev.get("error"):
                            raise RuntimeError(ev["error"])
                        if ev.get("digest") and ev.get("total"):
                            layers[ev["digest"]] = (ev.get("completed", 0), ev["total"])
                        if time.time() - last_write > 1:
                            st.update(status="running", detail=ev.get("status", ""), updated=time.time(),
                                      completed=sum(c for c, _ in layers.values()),
                                      total=sum(t for _, t in layers.values()), last_error=None)
                            _write_json(state_path, st)
                            last_write = time.time()
                st.update(status="done", completed=st.get("total", 0), updated=time.time(), last_error=None)
                _write_json(state_path, st)
                return
            except Exception as e:
                msg = str(e)
                permanent = any(k in msg.lower() for k in ("not found", "does not exist", "manifest unknown", "invalid"))
                st.update(status="error" if permanent else "running", last_error=msg[:300], updated=time.time(),
                          attempt=st.get("attempt", 0) + 1)
                _write_json(state_path, st)
                if permanent:
                    return
                time.sleep(delay)
                delay = min(delay * 2, 120)
    finally:
        ollama_threads.pop(jid, None)


def image_worker(jid, image):
    """Docker 镜像拉取：已完成的层 Docker 会保留，中断后重新拉取即可续上；断网自动重试。"""
    state_path = _job_path(jid, "state.json")
    delay = 5
    try:
        while True:
            meta = _read_json(_job_path(jid))
            if not meta or meta.get("paused"):
                return
            st = _read_json(state_path, {})
            img, tag = split_image(image)
            try:
                conn = DockerConn(timeout=3600)
                conn.request("POST", f"/images/create?fromImage={quote(img)}" + (f"&tag={quote(tag)}" if tag else ""))
                resp = conn.getresponse()
                if resp.status >= 400:
                    raise RuntimeError(json.loads(resp.read()).get("message"))
                layers, last_write = {}, 0
                while line := resp.readline():
                    if (_read_json(_job_path(jid)) or {}).get("paused"):
                        conn.close()
                        return
                    ev = json.loads(line)
                    if "error" in ev:
                        raise RuntimeError(ev["error"])
                    d = ev.get("progressDetail") or {}
                    if ev.get("id") and d.get("total"):
                        layers[ev["id"]] = (d.get("current", 0), d["total"])
                    elif ev.get("id") and ev.get("status") in ("Pull complete", "Already exists", "Download complete") \
                            and ev["id"] in layers:
                        layers[ev["id"]] = (layers[ev["id"]][1], layers[ev["id"]][1])
                    if time.time() - last_write > 1:
                        st.update(status="running", detail=ev.get("status", ""), updated=time.time(), last_error=None,
                                  completed=sum(c for c, _ in layers.values()), total=sum(t for _, t in layers.values()))
                        _write_json(state_path, st)
                        last_write = time.time()
                if image == TF_PREBUILT:
                    repo, _, tg = TF_IMAGE.rpartition(":")
                    docker("POST", f"/images/{quote(TF_PREBUILT, safe='')}/tag?repo={quote(repo)}&tag={quote(tg)}")
                    if not tf_image():
                        st.update(status="error", last_error="pulled image is not a TensorFold recipe image")
                        _write_json(state_path, st)
                        return
                st.update(status="done", completed=st.get("total", 0), updated=time.time(), last_error=None)
                _write_json(state_path, st)
                return
            except Exception as e:
                msg = str(e)
                permanent = any(k in msg.lower() for k in ("not found", "manifest unknown", "denied", "unauthorized"))
                st.update(status="error" if permanent else "running", last_error=msg[:300], updated=time.time(),
                          attempt=st.get("attempt", 0) + 1)
                _write_json(state_path, st)
                if permanent:
                    return
                time.sleep(delay)
                delay = min(delay * 2, 120)
    finally:
        ollama_threads.pop(jid, None)


def strip_tags(s):
    return html.unescape(re.sub(r"<[^>]+>", "", s or "")).strip()


SIZE_BADGE = re.compile(r"^(e?\d+(\.\d+)?[bmk]|\d+x\d+(\.\d+)?b)$", re.I)


def ollama_search(q, page):
    page_html = fetch(f"https://ollama.com/search?{urlencode({'q': q, 'p': page})}")
    out = []
    for block in re.split(r"<li\s", page_html)[1:]:
        m = re.search(r'href="/library/([^"]+)"', block)
        if not m:
            continue
        badges = [strip_tags(b) for b in re.findall(r'<span\s+class="inline-flex items-center rounded-md[^"]*">(.*?)</span>', block)]
        dl = re.search(r'title="([\d,]+) downloads"', block)
        upd = re.search(r'title="Updated ([^"]+)">([^<]+)<', block)
        tags = re.search(r">(\d+) tags?<", block)
        out.append({"name": m.group(1),
                    "desc": strip_tags((re.search(r"<p[^>]*>(.*?)</p>", block, re.S) or [None, ""])[1]),
                    "caps": [b for b in badges if not SIZE_BADGE.match(b)],
                    "sizes": [b for b in badges if SIZE_BADGE.match(b)],
                    "downloads": int(dl.group(1).replace(",", "")) if dl else None,
                    "updated": upd.group(2).strip() if upd else "",
                    "tags": int(tags.group(1)) if tags else None})
    return {"results": out, "more": 'data-has-more="true"' in page_html}


def ollama_tags(name):
    page_html = fetch(f"https://ollama.com/library/{quote(name)}/tags")
    seen = {}
    for m in re.finditer(r'<a href="/library/([^"]+)" class="md:hidden.*?font-mono">\s*(\w+)\s*</span>\s*•\s*'
                         r'([\d.]+\s*[KMGT]?B)\s*•\s*([^<•]*?)\s*context window.*?(\w[\w ,]*?) input', page_html, re.S):
        tag, digest, size, ctx, inputs = m.groups()
        # 同一个文件的多个别名只保留最短的名字
        if digest not in seen or len(tag) < len(seen[digest]["tag"]):
            seen[digest] = {"tag": tag, "size": size.replace(" ", ""), "ctx": ctx.strip(), "inputs": inputs.strip()}
    return list(seen.values())


# ---------- Hugging Face ----------

HF_SKIP = ["*.bin", "*.pt", "*.pth", "*.gguf", "*.onnx", "*.msgpack", "*.h5", "*.ot", "original/*", "onnx/*", "*.tflite"]


def hf_headers():
    token = read_file(HF_TOKEN_FILE)
    return {"Authorization": f"Bearer {token}"} if token else {}


HF_FIELDS = ("safetensors", "downloads", "likes", "gated", "pipeline_tag", "lastModified", "library_name", "trendingScore")
LLM_TASKS = ("text-generation", "image-text-to-text")


def hf_search(q, task):
    sort = "downloads" if q else "trendingScore"

    def query(pipeline):
        params = [("search", q), ("limit", "80"), ("sort", sort), ("direction", "-1")]
        if pipeline:
            params.append(("pipeline_tag", pipeline))
        params += [("expand[]", f) for f in HF_FIELDS]
        return json.loads(fetch("https://huggingface.co/api/models?" + urlencode(params), headers=hf_headers()))

    # 默认 "llm"：文本生成 + 图文多模态（很多新模型属于后者）
    tasks = LLM_TASKS if task == "llm" else (task,)
    seen, data = set(), []
    for m in [m for t in tasks for m in query(t)]:
        if m["id"] not in seen:
            seen.add(m["id"])
            data.append(m)
    data.sort(key=lambda m: m.get(sort) or 0, reverse=True)
    # 输入了完整仓库名就直接查，排在最前
    if re.fullmatch(r"[\w.-]+/[\w.-]+", q):
        try:
            exact = json.loads(fetch(f"https://huggingface.co/api/models/{q}?" +
                                     urlencode([("expand[]", f) for f in HF_FIELDS]), headers=hf_headers()))
            data = [exact] + [m for m in data if m["id"] != exact["id"]]
        except Exception:
            pass
    return [{"id": m["id"], "params": (m.get("safetensors") or {}).get("total"),
             "dtypes": list(((m.get("safetensors") or {}).get("parameters") or {}).keys()),
             "downloads": m.get("downloads"), "likes": m.get("likes"), "gated": bool(m.get("gated")),
             "task": m.get("pipeline_tag"), "library": m.get("library_name"), "updated": m.get("lastModified")}
            for m in data if not NOT_VLLM.search(m["id"]) and m.get("library_name") not in NOT_VLLM_LIBS][:40]


# vLLM 用不了的格式（GGUF 给 llama.cpp/Ollama，MLX 给 Apple 芯片）
NOT_VLLM = re.compile(r"(gguf|mlx|onnx)", re.I)
NOT_VLLM_LIBS = {"gguf", "mlx", "onnx", "transformers.js", "llama.cpp", "coreml"}


def hf_repo_dir(repo):
    return os.path.join(HF_CACHE, "hub", "models--" + repo.replace("/", "--"))


def hf_local():
    hub = os.path.join(HF_CACHE, "hub")
    out = []
    if not os.path.isdir(hub):
        return out
    custom = set(recipes_index())
    states = {}
    for j in list_jobs():
        if j["kind"] == "hf" and j["status"] != "done":
            states[j["name"]] = j["status"]
    for d in sorted(os.listdir(hub)):
        if not d.startswith("models--"):
            continue
        repo = d[len("models--"):].replace("--", "/")
        blobs = os.path.join(hub, d, "blobs")
        names = os.listdir(blobs) if os.path.isdir(blobs) else []
        partial = any(f.endswith((".incomplete", ".spark-partial")) for f in names)
        complete = bool(names) and not partial and os.path.exists(os.path.join(hub, d, "refs", "main")) \
            and repo not in states
        out.append({"id": repo, "size": dir_size(blobs), "complete": complete, "job": states.get(repo),
                    "engine": "tensorfold" if complete and tf_eligible(repo) else "vllm",
                    "downloading": states.get(repo) in ("running", "retrying", "interrupted"), "recipe": repo in custom,
                    "modified": os.path.getmtime(os.path.join(hub, d))})
    return out


# ---------- Docker (unix socket) ----------

class DockerConn(http.client.HTTPConnection):
    def __init__(self, timeout=30):
        super().__init__("docker", timeout=timeout)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect("/var/run/docker.sock")


def docker(method, path, body=None, timeout=30, raw=False):
    conn = DockerConn(timeout)
    conn.request(method, path, body=json.dumps(body) if body is not None else None,
                 headers={"Content-Type": "application/json"})
    resp = conn.getresponse()
    data = resp.read()
    if resp.status >= 400:
        try:
            msg = json.loads(data).get("message", data.decode())
        except ValueError:
            msg = data.decode(errors="replace")
        raise RuntimeError(msg)
    if raw:
        return data
    return json.loads(data) if data else None


def demux_logs(data):
    """拆开 docker 非 TTY 日志的 8 字节帧头。"""
    if not data or data[0] not in (0, 1, 2):
        return data.decode(errors="replace")
    out, i = [], 0
    while i + 8 <= len(data):
        size = int.from_bytes(data[i + 4:i + 8], "big")
        out.append(data[i + 8:i + 8 + size])
        i += 8 + size
    return b"".join(out).decode(errors="replace")


def split_image(image):
    """'nvcr.io:443/nvidia/pytorch:25.01' -> ('nvcr.io:443/nvidia/pytorch', '25.01')"""
    if "@" in image:  # 按 digest 拉取：repo@sha256:...
        return image, ""
    if ":" in image.split("/")[-1]:
        img, _, tag = image.rpartition(":")
        return img, tag
    return image, "latest"


def parse_lines(text):
    return [l.strip() for l in (text or "").replace(",", "\n").splitlines() if l.strip()]


def create_and_start(body, name=""):
    path = "/containers/create" + (f"?name={quote(name)}" if name else "")
    try:
        cid = docker("POST", path, body)["Id"]
    except RuntimeError as e:
        if "No such image" not in str(e):
            raise
        img, tag = split_image(body["Image"])
        docker("POST", f"/images/create?fromImage={quote(img)}&tag={quote(tag)}", timeout=3600, raw=True)
        cid = docker("POST", path, body)["Id"]
    docker("POST", f"/containers/{cid}/start")
    return {"id": cid}


def docker_run(spec):
    ports, bindings = {}, {}
    for p in parse_lines(spec.get("ports")):
        host, _, ctr = p.rpartition(":")
        ctr = ctr if "/" in ctr else ctr + "/tcp"
        ports[ctr] = {}
        bindings.setdefault(ctr, []).append({"HostIp": "127.0.0.1", "HostPort": host or ctr.split("/")[0]})
    host_cfg = {"PortBindings": bindings,
                "Binds": [os.path.expanduser(v) for v in parse_lines(spec.get("volumes"))],
                "RestartPolicy": {"Name": spec.get("restart") or "no"}}
    if spec.get("gpu"):
        host_cfg["DeviceRequests"] = [{"Driver": "nvidia", "Count": -1, "Capabilities": [["gpu"]]}]
        host_cfg["IpcMode"] = "host"
    body = {"Image": spec["image"].strip(), "ExposedPorts": ports, "HostConfig": host_cfg,
            "Env": [e.strip() for e in (spec.get("env") or "").splitlines() if e.strip()]}
    if spec.get("cmd", "").strip():
        body["Cmd"] = ["/bin/sh", "-c", spec["cmd"]]
    return create_and_start(body, spec.get("name", "").strip())


def containers():
    out = []
    for c in docker("GET", "/containers/json?all=1", timeout=5):
        labels = dict(c.get("Labels") or {})
        # 手动 docker run 起来的 vLLM 容器没有 spark.* 标签：按镜像 + "vllm serve <模型>" 命令识别
        if "spark.vllm" not in labels and "spark.engine" not in labels and c["Image"].startswith(VLLM_IMAGE + ":"):
            m = re.search(r"\bvllm serve (?:--model[ =])?([^\s-]\S*)", c.get("Command") or "")
            if m:
                labels.update({"spark.vllm": "1", "spark.model": m.group(1), "spark.external": "1"})
        out.append({"id": c["Id"][:12], "name": c["Names"][0].lstrip("/"), "image": c["Image"],
                    "state": c["State"], "status": c["Status"], "created": c["Created"],
                    "labels": labels, "command": c.get("Command") or "",
                    "ports": sorted({p["PublicPort"] for p in c.get("Ports", []) if p.get("PublicPort")})})
    return out


def images():
    used = {c["ImageID"] for c in docker("GET", "/containers/json?all=1", timeout=5)}
    return [{"id": i["Id"].split(":")[1][:12], "full_id": i["Id"],
             "tags": [t for t in (i.get("RepoTags") or []) if t != "<none>:<none>"],
             "size": i["Size"], "created": i["Created"], "used": i["Id"] in used}
            for i in docker("GET", "/images/json", timeout=10)]


def volumes():
    return [{"name": v["Name"], "driver": v["Driver"], "mount": v["Mountpoint"], "created": v.get("CreatedAt")}
            for v in (docker("GET", "/volumes", timeout=5).get("Volumes") or [])]


# ---------- vLLM ----------

def vllm_image():
    """本地已有的最新 NGC vLLM 镜像，没有则返回默认版本。"""
    tags = sorted(t.split(":")[1] for i in images() for t in i["tags"] if t.startswith(VLLM_IMAGE + ":"))
    return (VLLM_IMAGE + ":" + tags[-1], True) if tags else (VLLM_IMAGE + ":" + VLLM_DEFAULT_TAG, False)


def free_port(start=8000):
    used = {p for c in containers() for p in c["ports"]}
    for port in range(start, start + 100):
        if port in used:
            continue
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", port)) != 0:
                return port
    raise RuntimeError("no free port")


def _vllm_body(repo, recipe, port, image, served=None):
    """按（已套上工具调用保证的）配方生成容器参数。"""
    args = ["vllm", "serve", repo, "--host", "0.0.0.0", "--port", "8000",
            "--gpu-memory-utilization", str(float(recipe.get("gpu_mem") or 0.4)),
            "--served-model-name", served or repo]
    # 没指定就让 vLLM 按分到的显存自动选能放下的最大上下文（否则显存给得少时会因 KV cache 不够起不来）
    args += ["--max-model-len", str(int(recipe["max_len"])) if recipe.get("max_len") else "-1"]
    if recipe.get("max_num_seqs"):
        args += ["--max-num-seqs", str(int(recipe["max_num_seqs"]))]
    args += shlex.split(recipe.get("args") or "")
    env = ["HF_HUB_OFFLINE=1"] + [f"{k}={v}" for k, v in (recipe.get("env") or {}).items()]
    token = read_file(HF_TOKEN_FILE)
    if token:
        env.append(f"HF_TOKEN={token}")
    return {"Image": image, "Cmd": args, "Env": env,
            "Labels": {"spark.vllm": "1", "spark.model": repo},
            "ExposedPorts": {"8000/tcp": {}},
            "HostConfig": {"PortBindings": {"8000/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(port)}]},
                           "Binds": [f"{HF_CACHE}:/root/.cache/huggingface"],
                           "DeviceRequests": [{"Driver": "nvidia", "Count": -1, "Capabilities": [["gpu"]]}],
                           "IpcMode": "host", "RestartPolicy": {"Name": "unless-stopped"},
                           "Ulimits": [{"Name": "memlock", "Soft": -1, "Hard": -1}]}}


def _deploy_recipe(spec):
    """部署请求里的配方：新写法 {recipe: {...}}，兼容旧写法 {gpu_mem, max_len, extra, env}；都没有就用已保存 / 推荐的配方。"""
    if isinstance(spec.get("recipe"), dict):
        return spec["recipe"]
    if any(k in spec for k in ("gpu_mem", "extra", "args", "max_len", "env")):
        return {k: spec.get(k) for k in ("gpu_mem", "max_len", "max_num_seqs", "args", "extra", "env") if k in spec}
    return None


def vllm_deploy(spec):
    repo = _repo_ok(spec["model"])
    if spec.get("replace"):
        return vllm_redeploy(spec["replace"], _deploy_recipe(spec), save=spec.get("save", True))
    image, _ = vllm_image()
    port = free_port()
    recipe = _deploy_recipe(spec)
    prof = vllm_profile(repo)
    if recipe is not None and spec.get("save"):
        recipe_save(repo, recipe, prof)  # 从配方编辑器部署：这次的改动就是这个模型的配方
    eff, fixes = recipe_effective(repo, prof, recipe)
    body = _vllm_body(repo, eff, port, image)
    name = "vllm-" + re.sub(r"[^a-z0-9]+", "-", repo.lower()).strip("-")[:50]
    out = {**create_and_start(body, name), "port": port, "fixes": fixes}
    _opencode_soon()
    return out


def _ctr_port(info):
    for binds in ((info.get("HostConfig") or {}).get("PortBindings") or {}).values():
        for b in binds or []:
            if b.get("HostPort"):
                return int(b["HostPort"])
    return None


def vllm_redeploy(cid, recipe=None, save=True):
    """按模型配方重建一个 vLLM 部署：保留端口和对外模型名。先停旧容器（释放内存和端口），新容器起不来就恢复旧的。"""
    info = docker("GET", f"/containers/{quote(cid)}/json", timeout=10)
    cmd = info["Config"].get("Cmd") or []
    labels = info["Config"].get("Labels") or {}
    if labels.get("spark.engine"):
        raise RuntimeError("only vLLM deployments can be restarted with a recipe")
    repo = labels.get("spark.model")
    if not repo and "serve" in cmd:
        repo = cmd[cmd.index("serve") + 1]
    repo = _repo_ok(repo)
    if not _snapshot(repo):
        raise RuntimeError(f"{repo} is not in the local Hugging Face cache, so it can't be recreated from a recipe")
    port = _ctr_port(info) or free_port()
    served = arg_get(args_items(cmd), "--served-model-name")
    prof = _replace_profile(repo, info)
    if recipe is not None and save:
        recipe_save(repo, recipe, prof)
    eff, fixes = recipe_effective(repo, prof, recipe)
    image = info["Config"]["Image"] if info["Config"]["Image"].startswith(VLLM_IMAGE + ":") else vllm_image()[0]
    body = _vllm_body(repo, eff, port, image, served if isinstance(served, str) else None)
    name = info["Name"].lstrip("/")
    old = f"{name}-old-{int(time.time())}"
    if info["State"].get("Running"):
        docker("POST", f"/containers/{quote(cid)}/stop?t=30", timeout=120)
    docker("POST", f"/containers/{quote(cid)}/rename?name={quote(old)}")
    try:
        out = create_and_start(body, name)
    except Exception as e:
        try:
            docker("DELETE", f"/containers/{quote(name)}?force=1")
        except Exception:
            pass
        docker("POST", f"/containers/{quote(cid)}/rename?name={quote(name)}")
        if info["State"].get("Running"):
            docker("POST", f"/containers/{quote(cid)}/start")
        raise RuntimeError(f"recreate failed, the old deployment was restored: {e}")
    docker("DELETE", f"/containers/{quote(cid)}?force=1")
    _opencode_soon()
    return {**out, "port": port, "fixes": fixes, "replaced": cid}


def _replace_profile(repo, info):
    """要替换的部署正占着的内存在重建时会释放：推荐值按释放后的可用内存算。"""
    total, _ = _mem_info()
    util = 0
    if info["State"].get("Running"):
        try:
            util = float(arg_get(args_items(info["Config"].get("Cmd") or []), "--gpu-memory-utilization") or 0)
        except ValueError:
            pass
    return vllm_profile(repo, freed=int(util * total), exclude=info["Id"][:12])


def _opencode_soon():
    """部署 / 停止 / 删除后尽快刷新 opencode 的模型列表（模型加载好后后台轮询还会再同步）。"""
    def later():
        for delay in (2, 20):
            time.sleep(delay)
            try:
                opencode_sync()
            except Exception:
                pass
    threading.Thread(target=later, daemon=True).start()


# ---------- vLLM 工具调用 / 推理解析器 ----------
# Open WebUI 默认发 tool_choice="auto"，vLLM 必须开 --enable-auto-tool-choice 并指定与模型匹配的解析器

def _readme_flags(text):
    tool = re.search(r"--tool-call-parser[ =]([a-z0-9_]+)", text)
    reason = re.search(r"--reasoning-parser[ =]([a-z0-9_]+)", text)
    base = re.search(r"^base_model:\s*\n?\s*-?\s*([\w.-]+/[\w.-]+)", text, re.M)
    return (tool and tool.group(1), reason and reason.group(1), base and base.group(1))


def vllm_model_task(repo):
    """chat / asr / embed / rerank：按本地 config.json 的架构名与 README 的 pipeline_tag 判断。"""
    snaps = os.path.join(hf_repo_dir(repo), "snapshots")
    archs, tag = "", ""
    for snap in sorted(os.listdir(snaps)) if os.path.isdir(snaps) else []:
        try:
            with open(os.path.join(snaps, snap, "config.json")) as f:
                archs = " ".join(json.load(f).get("architectures") or [])
        except (OSError, ValueError):
            pass
        m = re.search(r"^pipeline_tag:\s*(\S+)", read_file(os.path.join(snaps, snap, "README.md")) or "", re.M)
        tag = m.group(1) if m else tag
    probe = f"{archs} {tag} {repo}".lower()
    if re.search(r"asr|whisper|speech|ctc|automatic-speech-recognition|audio-to-text|transcri", probe):
        return "asr"
    if re.search(r"rerank|text-classification|sequenceclassification", probe):
        return "rerank"
    if re.search(r"embed|sentence-similarity|feature-extraction", probe):
        return "embed"
    return "chat"


def _local_readme(repo):
    snaps = os.path.join(hf_repo_dir(repo), "snapshots")
    for snap in sorted(os.listdir(snaps)) if os.path.isdir(snaps) else []:
        text = read_file(os.path.join(snaps, snap, "README.md"))
        if text:
            return text
    return ""


def _guess_flags(repo):
    n = repo.lower()
    rules = [  # (名称匹配, 工具解析器, 推理解析器)
        (r"qwen3[.-]?coder", "qwen3_coder", None),
        (r"qwen3\.[5-9]|qwen3-next|qwen3\.\d+-flash", "qwen3_coder", "qwen3"),  # 对话模板是 <function=...> 格式
        (r"qwen3", "hermes", "qwen3"),
        (r"qwen2|qwq", "hermes", None),
        (r"gpt-oss", "openai", "openai_gptoss"),
        (r"llama-?4", "llama4_pythonic", None),
        (r"llama-?3", "llama3_json", None),
        (r"mistral|ministral|devstral|magistral", "mistral", None),
        (r"deepseek-v4\.1", "deepseek_v41", "deepseek_v41"),
        (r"deepseek-v4", "deepseek_v4", "deepseek_v4"),
        (r"deepseek-v3\.[12]", "deepseek_v31", "deepseek_v3"),
        (r"glm-?4\.[56]", "glm45", "glm45"),
        (r"glm-?(4\.7|5)", "glm47", "glm47"),
        (r"gemma-?4", "gemma4", "gemma4"),
        (r"kimi-k3", "kimi_k3", "kimi_k3"),
        (r"kimi-k2", "kimi_k2", "kimi_k2"),
        (r"minimax-m3", "minimax_m3", "minimax_m3"),
        (r"minimax-m2", "minimax_m2", "minimax_m2"),
        (r"nemotron", "hermes", "nemotron_v3"),
        (r"granite", "granite", None),
    ]
    for pat, tool, reason in rules:
        if re.search(pat, n):
            return tool, reason
    return "hermes", None


def vllm_recommend(repo):
    """从模型 README（本地 → 原始模型）读取推荐的解析器，读不到再按模型名推断。"""
    text = _local_readme(repo)
    if not text:
        try:
            text = fetch(f"https://huggingface.co/{repo}/raw/main/README.md", timeout=8, headers=hf_headers())
        except Exception:
            text = ""
    tool, reason, base = _readme_flags(text)
    source = "readme" if tool else None
    if not tool and base:
        try:
            btool, breason, _ = _readme_flags(fetch(f"https://huggingface.co/{base}/raw/main/README.md", timeout=8,
                                                    headers=hf_headers()))
            if btool:
                tool, reason, source = btool, reason or breason, "base"
        except Exception:
            pass
    if not tool:
        gtool, greason = _guess_flags(repo)
        tool, reason, source = gtool, reason or greason, "guess"
    args = f"--enable-auto-tool-choice --tool-call-parser {tool}"
    if reason:
        args += f" --reasoning-parser {reason}"
    return {"tool": tool, "reasoning": reason, "source": source, "base": base, "args": args}


# ---------- vLLM 部署配置：按模型给出正确的默认参数 ----------
# 来源（按优先级）：README 里最适合单机的 `vllm serve` 命令（提到 DGX/RTX Spark、GB10 的优先）→ 对话模板 / config.json 推断。
# 参数、解析器、架构都对照当前 vLLM 镜像实际支持的列表（vllm-args-*.txt / vllm-caps-*.json，由 `vllm serve --help=all`
# 与注册表导出）；预留显存 = 权重 + KV cache 预算 + 运行开销，并且不超过当前可用内存。

VLLM_ARGS_FILE = os.path.join(HOME, ".local/share/spark/vllm-args-26.10.txt")
VLLM_CAPS_FILE = os.path.join(HOME, ".local/share/spark/vllm-caps-26.10.json")
# 面板自己管理、或单卡上没意义的参数
VLLM_MANAGED = {"--host", "--port", "--served-model-name", "--gpu-memory-utilization", "--tensor-parallel-size", "-tp",
                "--data-parallel-size", "-dp", "--pipeline-parallel-size", "-pp", "--enable-expert-parallel",
                "--max-model-len", "--api-key", "--download-dir", "--uvicorn-log-level"}
GIB = 2 ** 30


def _vllm_caps():
    args = set(read_file(VLLM_ARGS_FILE).split())
    try:
        with open(VLLM_CAPS_FILE) as f:
            caps = json.load(f)
    except (OSError, ValueError):
        caps = {}
    return args, set(caps.get("archs") or []), set(caps.get("tool") or []), set(caps.get("reasoning") or [])


def _snapshot(repo):
    d = hf_repo_dir(repo)
    ref = read_file(os.path.join(d, "refs", "main")).strip()
    snap = os.path.join(d, "snapshots", ref) if ref else ""
    if not os.path.isdir(snap):
        snaps = sorted(glob.glob(os.path.join(d, "snapshots", "*")))
        snap = snaps[-1] if snaps else ""
    return snap


def _weights_bytes(snap):
    return sum(os.stat(p).st_size for p in glob.glob(os.path.join(snap, "**", "*"), recursive=True)
               if p.endswith((".safetensors", ".bin", ".pt", ".pth")) and os.path.exists(p))


def _text_cfg(cfg):
    for k in ("text_config", "llm_config", "language_config", "thinker_config"):
        if isinstance(cfg.get(k), dict):
            sub = cfg[k]
            return sub.get("text_config") if isinstance(sub.get("text_config"), dict) else sub
    return cfg


def _kv_per_token(cfg):
    """每个 token 的 KV cache 字节数（bf16）；混合架构只算注意力层。算不出返回 None。"""
    t = _text_cfg(cfg)
    layers = t.get("num_hidden_layers")
    pattern = t.get("layer_types") or t.get("layers_block_type")
    if isinstance(pattern, list) and pattern:
        layers = sum(1 for x in pattern if "attention" in str(x) and "linear" not in str(x))
    elif isinstance(t.get("hybrid_override_pattern"), str):
        layers = t["hybrid_override_pattern"].count("*")
    heads = t.get("num_attention_heads")
    kvh = t.get("num_key_value_heads") or heads
    hd = t.get("head_dim") or (t.get("hidden_size") // heads if t.get("hidden_size") and heads else None)
    if not (layers and kvh and hd):
        return None
    return 2 * layers * kvh * hd * 2


def _readme_serve(text):
    """挑出最适合单机的 `vllm serve` 命令，返回 (参数 token 列表, 环境变量, 来源说明)。"""
    exports = dict(re.findall(r"^\s*export\s+([A-Z][A-Z0-9_]*)=[\"']?([^\s\"']+)", text, re.M))
    best, best_score = None, -99
    for m in re.finditer(r"```[^\n]*\n(.*?)```", text, re.S):
        block = m.group(1)
        if "vllm serve" not in block:
            continue
        cmd = re.sub(r"\\\s*\n", " ", block[block.index("vllm serve"):].split("\n\n")[0]).splitlines()[0]
        ctx = text[max(0, m.start() - 2500):m.start()].lower()
        ctx = ctx[ctx.rfind("\n#"):] if "\n#" in ctx else ctx  # 只看所在小节
        score = 1 if best is None else 0
        if re.search(r"dgx spark|rtx spark|gb10|single (gpu|node)", ctx):
            score += 4
        if re.search(r"vllm serve\s+\.\.\.|\s\.\.\.\s", cmd):  # `vllm serve ... --x` 这类片段只是示意（如超长上下文扩展）
            score -= 10
        if re.search(r"--(tensor-parallel-size|data-parallel-size|tp)[ =]?([2-9]|\d\d)", cmd):
            score -= 4
        if score > best_score:
            pre = block[:block.index("vllm serve")]
            env = dict(re.findall(r"\b([A-Z][A-Z0-9_]*)=([^\s\\]+)", pre.splitlines()[-1] if pre.strip() else ""))
            best, best_score = (cmd, env, "readme-spark" if score >= 4 else "readme"), score
    if not best or best_score < -5:
        return [], {}, None, exports
    cmd, env, src = best
    try:
        toks = shlex.split(cmd.replace("\t", " "))
    except ValueError:
        toks = cmd.split()
    return toks[3:] if len(toks) > 2 else [], env, src, exports  # 去掉 vllm serve <model>


def _template_parsers(snap, cfg):
    tpl = read_file(os.path.join(snap, "chat_template.jinja"))
    if not tpl:
        try:
            with open(os.path.join(snap, "tokenizer_config.json")) as f:
                tpl = str(json.load(f).get("chat_template") or "")
        except (OSError, ValueError):
            tpl = ""
    tool = "qwen3_coder" if "<function=" in tpl else "hermes" if "<tool_call>" in tpl else None
    reason = "qwen3" if "<think>" in tpl and str(cfg.get("model_type", "")).startswith("qwen") else None
    return tool, reason


def _mem_info():
    info = {}
    for line in read_file("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        info[k] = int(v.split()[0]) * 1024 if v.split() else 0
    return info.get("MemTotal", 0), info.get("MemAvailable", 0)


def vllm_profile(repo, freed=0, exclude=None):
    """一个已下载模型的推荐部署参数：预留显存、运行参数、环境变量，以及每一项的来由。
    freed / exclude：按配方重启某个部署时，它占的内存（字节）会先释放，不算作占用。"""
    snap = _snapshot(repo)
    if not snap:
        raise RuntimeError("model is not downloaded")
    try:
        with open(os.path.join(snap, "config.json")) as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        cfg = {}
    sup_args, sup_archs, sup_tool, sup_reason = _vllm_caps()
    task = vllm_model_task(repo)
    notes, flags, env = [], [], {}
    archs = cfg.get("architectures") or []
    if sup_archs and archs and not any(a in sup_archs for a in archs):
        notes.append(f"warn:architecture {archs[0]} is not in this vLLM image's model registry — it will probably fail to load")

    # 1) README 推荐命令
    readme_text = _local_readme(repo)
    toks, renv, src, exports = _readme_serve(readme_text)
    i = 0
    while i < len(toks):
        tk = toks[i]
        if not tk.startswith("-"):
            i += 1
            continue
        name, _, inline = tk.partition("=")
        val = inline or (toks[i + 1] if i + 1 < len(toks) and not toks[i + 1].startswith("--") else None)
        i += 1 if inline or val is None else 2
        base = name.split(".")[0].replace("_", "-")
        if base in VLLM_MANAGED or name in VLLM_MANAGED:
            continue
        if val and "$" in val:  # 引用 README 里的变量（如草稿模型）
            var = re.search(r"\$\{?([A-Z_][A-Z0-9_]*)", val).group(1)
            real = exports.get(var)
            if real and re.fullmatch(r"[\w.-]+/[\w.-]+", real) and _snapshot(real):
                val = real
            else:
                notes.append(f"skip:{name} {val} — needs {real or var}" + (" (download it first)" if real else ""))
                continue
        if sup_args and base not in sup_args:
            notes.append(f"skip:{name} — not supported by this vLLM version")
            continue
        if base == "--tool-call-parser" and sup_tool and val not in sup_tool:
            notes.append(f"skip:{name} {val} — parser not in this vLLM version")
            continue
        if base == "--reasoning-parser" and sup_reason and val not in sup_reason:
            notes.append(f"skip:{name} {val} — parser not in this vLLM version")
            continue
        flags.append([name, val])
    dropped = {n.split(":", 1)[1].split()[0].split(".")[0].replace("_", "-") for n in notes if n.startswith("skip:")}
    for g in dropped:
        gone = [f for f in flags if f[0].split(".")[0].replace("_", "-") == g]
        if gone:
            flags = [f for f in flags if f not in gone]
            notes.append(f"skip:{g}.* — the rest of this group is dropped too")
    for k, v in {**renv, **{k: v for k, v in exports.items() if k.startswith("VLLM_")}}.items():
        if k.startswith("VLLM_") and "$" not in v:
            env[k] = v
    # --speculative_config.method mtp 这类点号写法合并成一个 JSON 参数（配方里按一个开关处理）
    items = args_items(flags)
    spec_cfg = _json_arg(items, "--speculative-config")
    if spec_cfg:
        arg_set(items, "--speculative-config", json.dumps(spec_cfg, separators=(",", ":")))
        flags = items
    have = {f[0].split(".")[0].replace("_", "-") for f in flags}
    readme_tool = next((f[1] for f in flags if f[0].replace("_", "-") == "--tool-call-parser"), None)
    tool_src = "readme" if readme_tool else None

    # 2) 补充推断的参数
    if cfg.get("auto_map") and "--trust-remote-code" not in have:
        flags.append(["--trust-remote-code", None])
        notes.append("auto:--trust-remote-code — the model ships custom code (auto_map)")
    if task == "chat" and "--tool-call-parser" not in have:
        ttool, treason = _template_parsers(snap, cfg)
        rec = vllm_recommend(repo)
        tool = ttool or rec["tool"]
        if tool and (not sup_tool or tool in sup_tool):
            flags += [["--enable-auto-tool-choice", None], ["--tool-call-parser", tool]]
            tool_src = "template" if ttool else "name" if rec["source"] == "guess" else "readme"
            notes.append(f"auto:--tool-call-parser {tool} — from the " + {"template": "chat template", "name": "model name"}
                         .get(tool_src, "model README"))
        reason = treason or rec["reasoning"]
        if reason and "--reasoning-parser" not in have and (not sup_reason or reason in sup_reason):
            flags.append(["--reasoning-parser", reason])
    elif task != "chat":
        notes.append(f"auto:{task} model — chat tool / reasoning parsers are not used")
    if "--tool-call-parser" in have and "--enable-auto-tool-choice" not in have:
        flags.append(["--enable-auto-tool-choice", None])
    # 并发上限：vLLM 默认 256，单机自用用不到。混合架构（DeltaNet / Mamba 层）每个并发还要一块状态缓存，
    # 预算小时 256 放不下会直接起不来（max_num_seqs exceeds available Mamba cache blocks）
    if "--max-num-seqs" not in have and task in ("chat", "asr"):
        t0 = _text_cfg(cfg)
        pattern = " ".join(map(str, t0.get("layer_types") or t0.get("layers_block_type") or [])) + str(t0.get("hybrid_override_pattern") or "")
        hybrid = bool(re.search(r"linear|mamba|M", pattern)) or "mamba" in json.dumps(cfg).lower()[:20000]
        flags.append(["--max-num-seqs", "8" if hybrid else "16"])
        notes.append(f"auto:--max-num-seqs {'8' if hybrid else '16'} — " + ("hybrid model: each concurrent request needs its own state cache"
                                                                          if hybrid else "enough for single-machine use"))

    # 3) 预留显存（统一内存：vLLM 按 比例 × 总内存 申请，启动时必须有这么多空闲）
    total, avail = _mem_info()
    avail = min(total, avail + freed)
    weights = _weights_bytes(snap)
    kvpt = _kv_per_token(cfg)
    t = _text_cfg(cfg)
    max_pos = t.get("max_position_embeddings") or t.get("max_seq_len") or 131072
    target_tokens = min(max_pos, 131072)
    kv = min(max(kvpt * target_tokens, 4 * GIB), 24 * GIB) if kvpt else min(max(0.2 * weights, 4 * GIB), 16 * GIB)
    modalities = _modalities(snap, cfg, repo) if task == "chat" else []
    vision = bool(modalities)
    mm_weights = _mm_weight_bytes(snap) if vision else 0
    mm_extra = 2 * GIB if vision else 0  # 视觉编码器的激活 / 预处理缓存
    overhead = 4 * GIB + mm_extra
    kv_fp8 = str(arg_get(args_items(flags), "--kv-cache-dtype") or "").startswith("fp8")
    spec = next((f[1] for f in flags if f[0].replace("_", "-").startswith("--speculative-config") and f[1]
                 and re.fullmatch(r"[\w.-]+/[\w.-]+", f[1])), None)
    draft = _weights_bytes(_snapshot(spec)) if spec else 0
    need = weights + draft + kv + overhead
    util = need / total if total else 0.4
    readme_util = next((float(v) for k, v in re.findall(r"(--gpu-memory-utilization)[ =]([\d.]+)", " ".join(toks))), None)
    if src == "readme-spark" and readme_util:
        util = max(util, min(readme_util, 0.95))
    cap = (avail - 3 * GIB) / total if total else 0.9
    minimum = (weights + draft + overhead + 2 * GIB) / total if total else 0
    warn = None
    if util > cap:
        if cap < minimum:  # 现在放不下：保持正确的需求值，提示先停掉占内存的模型
            running = [c["labels"].get("spark.model") or c["name"] for c in containers()
                       if c["state"] == "running" and is_model_container(c) and c["id"] != exclude]
            warn = {"code": "short", "need": round(need / GIB), "avail": round(avail / GIB), "stop": running}
        else:
            warn = {"code": "reduced", "avail": round(avail / GIB)}
            util = cap
    util = min(max(round(util + 0.005, 2), 0.05), 0.95)
    # 关掉多模态（--language-model-only）时不加载视觉 / 音频编码器，预算相应减少
    text_util = util
    if vision and total:
        text_util = min(max(round(util - (mm_weights + mm_extra) / total + 0.005, 2), 0.05), 0.95)
    extra = items_text(flags)
    schema = _recipe_schema(snap, cfg, task, flags, modalities, tool_src, sup_args, sup_tool, sup_reason, t, readme_text, spec_cfg)
    schema["gpu_mem_text_only"] = text_util
    return {"gpu_mem": util, "max_len": None, "extra": extra,
            "env": env, "notes": notes, "warn": warn, "source": src or "auto", "task": task, "schema": schema,
            "plan": {"weights_gb": round(weights / GIB, 1), "draft_gb": round(draft / GIB, 1), "kv_gb": round(kv / GIB, 1),
                     "overhead_gb": round(overhead / GIB, 1), "need_gb": round(need / GIB, 1), "total_gb": round(total / GIB, 1),
                     "avail_gb": round(avail / GIB, 1), "mm_gb": round((mm_weights + mm_extra) / GIB, 1),
                     "mm_weights_gb": round(mm_weights / GIB, 1), "mm_overhead_gb": round(mm_extra / GIB, 1),
                     "kv_tokens": int(kv // (kvpt / (2 if kv_fp8 else 1))) if kvpt else None,
                     "kv_per_token": kvpt, "kv_fp8": kv_fp8}}


# ---------- vLLM 部署配方（recipe）：每个已下载模型一份，推荐值来自 vllm_profile，用户改动存成文件 ----------
# 配方 = 完整的部署参数：gpu_mem / max_len / max_num_seqs / args（其余 vLLM 参数原文）/ env。
# 结构化选项（多模态、思考、工具解析器、KV 精度、前缀缓存、投机解码）不单独存，而是直接读写 args 里对应的参数，
# 所以参数原文与开关永远一致。聊天模型无论配方怎么写，部署时都保证带上 --enable-auto-tool-choice 和有效的
# --tool-call-parser（Open WebUI 默认发 tool_choice="auto"，opencode 靠工具调用干活）。

RECIPES_DIR = os.path.join(HOME, ".local/share/spark/recipes/vllm")
RECIPE_FIELDS = ("gpu_mem", "max_len", "max_num_seqs", "args", "env")
_MM_TENSOR = re.compile(r"(^|\.)(visual|vision_model|vision_tower|vision_encoder|vision_projector|multi_modal_projector|"
                        r"mm_projector|audio_tower|audio_model|audio_encoder|sound_encoder|sound_projector|mlp1)\.")


def _is_flag(tk):
    return isinstance(tk, str) and tk.startswith("-") and len(tk) > 1 and not re.fullmatch(r"-[\d.]+(e-?\d+)?", tk)


def _flag_base(name):
    """--speculative_config.method -> --speculative-config"""
    return (name or "").split("=", 1)[0].split(".", 1)[0].replace("_", "-")


def args_items(args):
    """参数原文（或 token 列表 / [名, 值] 列表）-> [[参数名, 值或 None], ...]；值看下一个 token 是不是参数。"""
    if isinstance(args, str):
        try:
            toks = shlex.split(args.replace("\n", " "))
        except ValueError:
            toks = args.split()
    elif args and isinstance(args[0], (list, tuple)):
        return [[n, v] for n, v in args]
    else:
        toks = list(args or [])
    items, i = [], 0
    while i < len(toks):
        tk = toks[i]
        if not _is_flag(tk):
            items.append([None, tk])  # 孤立的值：原样保留
            i += 1
        elif "=" in tk and tk.startswith("--"):
            name, _, val = tk.partition("=")
            items.append([name, val])
            i += 1
        elif i + 1 < len(toks) and not _is_flag(toks[i + 1]):
            items.append([tk, toks[i + 1]])
            i += 2
        else:
            items.append([tk, None])
            i += 1
    return items


def items_text(items):
    out = []
    for n, v in items:
        if n is None:
            out.append(shlex.quote(v))
        else:
            out.append(n if v is None else f"{n} {shlex.quote(str(v))}")
    return " ".join(out)


def _neg(base):
    return "--no-" + base[2:]


def arg_get(items, base):
    """最后一次出现的值；无值参数返回 True，--no-xxx 返回 False，没有返回 None（不含点号写法）。"""
    out = None
    for n, v in items:
        if n is None or "." in n.split("=")[0]:
            continue
        b = _flag_base(n)
        if b == base:
            out = True if v is None else v
        elif b == _neg(base):
            out = False
    return out


def arg_del(items, base):
    items[:] = [x for x in items if x[0] is None or _flag_base(x[0]) not in (base, _neg(base))]


def arg_set(items, base, val):
    """val: None 删除；True 无值参数；False 写成 --no-xxx；其他写成 '参数 值'。已有同名参数时原位替换。"""
    pos = next((i for i, x in enumerate(items) if x[0] is not None and _flag_base(x[0]) in (base, _neg(base))), None)
    arg_del(items, base)
    if val is None:
        return
    new = [_neg(base), None] if val is False else [base, None if val is True else str(val)]
    items.insert(len(items) if pos is None else min(pos, len(items)), new)


def _json_arg(items, base):
    """JSON 参数（含点号写法 --x.key value）合并成 dict；解析不了返回 {}。"""
    out = {}
    for n, v in items:
        if n is None or _flag_base(n) != base:
            continue
        key = n.split("=", 1)[0]
        if "." in key:
            sub = key.split(".", 1)[1]
            try:
                val = json.loads(v) if v is not None else True
            except ValueError:
                val = v
            out[sub] = val
        elif v not in (None, ""):
            try:
                d = json.loads(v)
                if isinstance(d, dict):
                    out.update(d)
            except ValueError:
                pass
    return out


def _cjson(d):
    return json.dumps(d, separators=(",", ":"))


def recipe_options(args):
    """参数原文 -> 结构化选项（界面开关用同样的规则，见 index.html recipeParse）。"""
    items = args_items(args)
    lim = _json_arg(items, "--limit-mm-per-prompt")
    kw = _json_arg(items, "--default-chat-template-kwargs")
    spec = _json_arg(items, "--speculative-config")
    tp, rp = arg_get(items, "--tool-call-parser"), arg_get(items, "--reasoning-parser")
    return {"tools": arg_get(items, "--enable-auto-tool-choice") is True,
            "tool_parser": tp if isinstance(tp, str) else None,
            "reasoning_parser": rp if isinstance(rp, str) else None,
            "multimodal": arg_get(items, "--language-model-only") is not True,
            "mm_limits": {k: (v.get("count") if isinstance(v, dict) else v) for k, v in lim.items()},
            "thinking": kw.get("enable_thinking") is not False,
            "kv_cache_dtype": arg_get(items, "--kv-cache-dtype") or "auto",
            "prefix_caching": arg_get(items, "--enable-prefix-caching") is not False,
            "speculative": _cjson(spec) if spec else None}


def apply_options(args, opts):
    """把结构化选项写回参数原文；opts 里没给的项不动。"""
    items = args_items(args)
    if "tool_parser" in opts:
        arg_set(items, "--tool-call-parser", opts["tool_parser"] or None)
    if "tools" in opts:
        arg_set(items, "--enable-auto-tool-choice", True if opts["tools"] else None)
    if "reasoning_parser" in opts:
        arg_set(items, "--reasoning-parser", opts["reasoning_parser"] or None)
    if "multimodal" in opts:
        arg_set(items, "--language-model-only", None if opts["multimodal"] else True)
    if "mm_limits" in opts or opts.get("multimodal") is False:
        lim = {k: int(v) for k, v in (opts.get("mm_limits") or {}).items() if v not in (None, "")}
        if "mm_limits" not in opts:
            lim = {}
        arg_set(items, "--limit-mm-per-prompt", _cjson(lim) if lim and opts.get("multimodal", True) else None)
    if "thinking" in opts:
        kw = _json_arg(items, "--default-chat-template-kwargs")
        if opts["thinking"]:
            kw.pop("enable_thinking", None)
        else:
            kw["enable_thinking"] = False
        arg_set(items, "--default-chat-template-kwargs", _cjson(kw) if kw else None)
    if "kv_cache_dtype" in opts:
        arg_set(items, "--kv-cache-dtype", None if opts["kv_cache_dtype"] in (None, "", "auto") else opts["kv_cache_dtype"])
    if "prefix_caching" in opts:
        cur = arg_get(items, "--enable-prefix-caching")
        arg_set(items, "--enable-prefix-caching", (cur if cur is True else None) if opts["prefix_caching"] else False)
    if "speculative" in opts:
        spec = opts["speculative"]
        if isinstance(spec, dict):
            spec = _cjson(spec)
        arg_set(items, "--speculative-config", spec or None)
    return items_text(items)


def vllm_tool_parser(repo):
    """聊天模型应使用的工具解析器（与 vllm_profile 同一顺序：README → 对话模板 → 模型名），保证在当前 vLLM 支持列表内。"""
    _, _, sup_tool, _ = _vllm_caps()
    snap = _snapshot(repo)
    cand = []
    if snap:
        toks, _, _, _ = _readme_serve(_local_readme(repo))
        cand.append(arg_get(args_items(toks), "--tool-call-parser"))
        try:
            with open(os.path.join(snap, "config.json")) as f:
                cfg = json.load(f)
        except (OSError, ValueError):
            cfg = {}
        cand.append(_template_parsers(snap, cfg)[0])
    try:
        cand.append(vllm_recommend(repo)["tool"])
    except Exception:
        pass
    for c in cand:
        if isinstance(c, str) and (not sup_tool or c in sup_tool):
            return c
    return "hermes"


def vllm_ensure_tools(args, task, parser, sup_tool=None):
    """聊天模型：确保同时有 --enable-auto-tool-choice 与有效的 --tool-call-parser（缺哪个补哪个，解析器无效就换成推荐的）。
    返回 (参数原文, 修正说明列表)；非聊天模型原样返回。"""
    if task != "chat":
        return args if isinstance(args, str) else items_text(args_items(args)), []
    items, fixes = args_items(args), []
    cur = arg_get(items, "--tool-call-parser")
    plugin = arg_get(items, "--tool-parser-plugin")
    if not isinstance(cur, str) or not cur:
        arg_set(items, "--tool-call-parser", parser)
        fixes.append(f"added --tool-call-parser {parser}")
    elif sup_tool and cur not in sup_tool and not isinstance(plugin, str):
        arg_set(items, "--tool-call-parser", parser)
        fixes.append(f"replaced unsupported --tool-call-parser {cur} with {parser}")
    if arg_get(items, "--enable-auto-tool-choice") is not True:
        arg_set(items, "--enable-auto-tool-choice", True)
        fixes.append("added --enable-auto-tool-choice")
    return items_text(items), fixes


def cmd_tools_ok(cmd, task="chat", sup_tool=None):
    """容器命令里是否开了工具调用：返回 (True/False/None, 原因)。None = 不适用（非聊天模型）。"""
    if task != "chat":
        return None, ""
    items = args_items(cmd if isinstance(cmd, list) else (cmd or "").split())
    auto = arg_get(items, "--enable-auto-tool-choice") is True
    parser = arg_get(items, "--tool-call-parser")
    if not isinstance(parser, str):
        return False, "missing --tool-call-parser" + ("" if auto else " and --enable-auto-tool-choice")
    if not auto:
        return False, "missing --enable-auto-tool-choice"
    if sup_tool and parser not in sup_tool and not isinstance(arg_get(items, "--tool-parser-plugin"), str):
        return False, f"tool parser {parser} is not supported by this vLLM version"
    return True, ""


def _chat_template(snap):
    tpl = read_file(os.path.join(snap, "chat_template.jinja"))
    if not tpl:
        try:
            with open(os.path.join(snap, "tokenizer_config.json")) as f:
                tpl = str(json.load(f).get("chat_template") or "")
        except (OSError, ValueError):
            tpl = ""
    return tpl


def _modalities(snap, cfg, repo):
    """config.json 声明的输入模态（image / video / audio）。"""
    txt = json.dumps(cfg)
    vis = any(isinstance(cfg.get(k), dict) for k in ("vision_config", "visual")) or \
        cfg.get("image_token_id") is not None or cfg.get("image_token_index") is not None
    mods = []
    if vis or (not cfg and "VL" in repo):
        mods.append("image")
        if re.search(r'"video_[a-z_]*":', txt) or os.path.exists(os.path.join(snap, "video_preprocessor_config.json")):
            mods.append("video")
    sub = [cfg] + [v for v in cfg.values() if isinstance(v, dict)]
    if any(isinstance(d.get(k), dict) for d in sub for k in ("audio_config", "sound_config")) or \
            any(d.get("audio_token_id") is not None for d in sub):
        mods.append("audio")
    return mods


_mm_cache = {}


def _mm_weight_bytes(snap):
    """多模态编码器（视觉 / 音频塔与投影层）的权重字节数：按 safetensors 头里的张量大小统计。"""
    if snap in _mm_cache:
        return _mm_cache[snap]
    total = 0
    try:
        with open(os.path.join(snap, "model.safetensors.index.json")) as f:
            wmap = json.load(f).get("weight_map") or {}
        files = sorted({fn for k, fn in wmap.items() if _MM_TENSOR.search(k)})
    except (OSError, ValueError):
        files = [os.path.basename(p) for p in glob.glob(os.path.join(snap, "*.safetensors"))][:1]
    for fn in files:
        try:
            with open(os.path.join(snap, fn), "rb") as f:
                n = int.from_bytes(f.read(8), "little")
                if n > 512 << 20:
                    continue
                head = json.loads(f.read(n))
            for k, v in head.items():
                if k != "__metadata__" and _MM_TENSOR.search(k):
                    a, b = v.get("data_offsets") or (0, 0)
                    total += b - a
        except (OSError, ValueError):
            pass
    _mm_cache[snap] = total
    return total


def _readme_mtp(text):
    """README 其他命令里的 MTP 投机解码写法（不需要额外下载草稿模型）。"""
    for m in re.finditer(r"--speculative[-_]config[ =]'(\{[^']*\})'", text or ""):
        try:
            c = json.loads(m.group(1))
        except ValueError:
            continue
        if c.get("method") == "mtp" and not c.get("model"):
            return c
    m = re.search(r"--speculative[-_]config\.method[ =]mtp\b", text or "")
    if m:
        n = re.search(r"--speculative[-_]config\.num_speculative_tokens[ =](\d+)", text[max(0, m.start() - 600):m.end() + 600])
        return {"method": "mtp", "num_speculative_tokens": int(n.group(1)) if n else 2}
    return None


def _recipe_schema(snap, cfg, task, flags, modalities, tool_src, sup_args, sup_tool, sup_reason, tcfg, readme_text, spec_cfg):
    """配方编辑器里该显示哪些选项、每项的来由。"""
    items = args_items(flags)
    ok = lambda f: not sup_args or f in sup_args
    schema = {"task": task, "max_pos": tcfg.get("max_position_embeddings") or tcfg.get("max_seq_len")}
    pattern = " ".join(map(str, tcfg.get("layer_types") or tcfg.get("layers_block_type") or [])) + str(tcfg.get("hybrid_override_pattern") or "")
    schema["hybrid"] = bool(re.search(r"linear|mamba|M", pattern))
    if task == "chat":
        tool = arg_get(items, "--tool-call-parser")
        schema["tools"] = {"parsers": sorted(sup_tool), "recommended": tool if isinstance(tool, str) else "hermes",
                           "why": tool_src or "name"}
        reason = arg_get(items, "--reasoning-parser")
        schema["reasoning"] = {"parsers": sorted(sup_reason), "recommended": reason if isinstance(reason, str) else None}
        tpl = _chat_template(snap)
        if "enable_thinking" in tpl and ok("--default-chat-template-kwargs"):
            schema["thinking"] = {"why": "template"}
        if modalities and ok("--language-model-only"):
            schema["multimodal"] = {"modalities": modalities, "limits": ok("--limit-mm-per-prompt")}
    if ok("--kv-cache-dtype"):
        schema["kv_dtypes"] = ["auto", "fp8"]
    if ok("--enable-prefix-caching"):
        schema["prefix_caching"] = True
    if ok("--speculative-config") and task == "chat":
        t = tcfg
        if spec_cfg:
            schema["speculative"] = {"config": _cjson(spec_cfg), "why": "readme", "default": True}
        elif (alt := _readme_mtp(readme_text)):
            schema["speculative"] = {"config": _cjson(alt), "why": "readme-alt", "default": False}
        elif t.get("mtp_num_hidden_layers") or t.get("num_nextn_predict_layers"):
            schema["speculative"] = {"config": _cjson({"method": "mtp", "num_speculative_tokens": 2}), "why": "config", "default": False}
    return schema


def _repo_ok(repo):
    if not isinstance(repo, str) or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
        raise RuntimeError("invalid model name")
    return repo


def _recipe_path(repo):
    return os.path.join(RECIPES_DIR, _repo_ok(repo).replace("/", "__") + ".json")


def recipe_clean(r):
    """规范化一份配方：参数原文里的 --gpu-memory-utilization / --max-model-len / --max-num-seqs 移到专门字段，
    面板管理的参数（端口、served-model-name 等）去掉，环境变量只留 VLLM_*。"""
    r = dict(r or {})
    items = args_items(r.get("args") if r.get("args") is not None else r.get("extra") or "")
    for base, key, conv in (("--gpu-memory-utilization", "gpu_mem", float), ("--max-model-len", "max_len", int),
                            ("--max-num-seqs", "max_num_seqs", int)):
        v = arg_get(items, base)
        if isinstance(v, str):
            try:
                r[key] = conv(v)
            except ValueError:
                pass
        arg_del(items, base)
    for base in VLLM_MANAGED:
        if base.startswith("--"):
            arg_del(items, base)
    items = [x for x in items if x[0] not in ("-tp", "-dp", "-pp")]
    if isinstance(r.get("options"), dict):
        items = args_items(apply_options(items_text(items), r["options"]))

    def num(v, conv):
        try:
            return conv(v) if v not in (None, "") else None
        except (TypeError, ValueError):
            return None
    gm = num(r.get("gpu_mem"), float)
    ml = num(r.get("max_len"), int)
    env = r.get("env") or {}
    if isinstance(env, str):
        env = dict(x.split("=", 1) for x in env.split() if "=" in x)
    return {"gpu_mem": min(max(gm, 0.05), 0.95) if gm else None,
            "max_len": ml if ml and ml > 0 else None,
            "max_num_seqs": max(1, num(r.get("max_num_seqs"), int)) if num(r.get("max_num_seqs"), int) else None,
            "args": items_text(items),
            "env": {k: str(v) for k, v in env.items()
                    if re.fullmatch(r"VLLM_[A-Z0-9_]+", k) and re.fullmatch(r"[\w.,:/=-]{1,200}", str(v))}}


def recipe_saved(repo):
    d = _read_json(_recipe_path(repo))
    return recipe_clean(d) if isinstance(d, dict) else None


def recipe_save(repo, recipe, prof=None):
    """保存配方（没给的字段取当前生效值；聊天模型的工具调用参数一并写入）。"""
    r, _ = recipe_effective(repo, prof, recipe)
    r["saved"] = time.time()
    _write_json(_recipe_path(repo), r)
    return r


def recipe_reset(repo):
    try:
        os.remove(_recipe_path(repo))
    except FileNotFoundError:
        pass


def recipe_recommended(repo, prof=None):
    prof = prof or vllm_profile(repo)
    return recipe_clean({"gpu_mem": prof["gpu_mem"], "args": prof["extra"], "env": prof["env"]})


def recipe_effective(repo, prof=None, recipe=None):
    """推荐值 ← 已保存的配方 ← 本次传入的配方，最后套上工具调用保证。返回 (配方, 修正说明)。"""
    prof = prof or vllm_profile(repo)
    rec = recipe_recommended(repo, prof)
    eff = dict(rec)
    saved = recipe_saved(repo)
    if saved:
        eff.update({k: saved[k] for k in RECIPE_FIELDS})
    if recipe is not None:  # 只覆盖本次实际给出的字段
        given = {"args" if k in ("extra", "options") else k for k in recipe}
        if any(k in recipe for k in ("args", "extra", "options")):
            given.update(("max_len", "max_num_seqs") if re.search(r"--max-(model-len|num-seqs)", str(recipe.get("args") or recipe.get("extra") or "")) else ())
        if "options" in recipe and not any(k in recipe for k in ("args", "extra")):
            recipe = {**recipe, "args": eff["args"]}  # 只给了选项：在当前配方的参数上修改
        new = recipe_clean(recipe)
        eff.update({k: new[k] for k in RECIPE_FIELDS if k in given})
    eff["gpu_mem"] = eff.get("gpu_mem") or rec["gpu_mem"]
    _, _, sup_tool, _ = _vllm_caps()
    parser = (prof.get("schema") or {}).get("tools", {}).get("recommended") or vllm_tool_parser(repo)
    eff["args"], fixes = vllm_ensure_tools(eff["args"], prof["task"], parser, sup_tool)
    return eff, fixes


def vllm_recipe_view(repo, replace=None):
    prof = None
    if replace:  # 从运行中的部署打开：它占的内存会在重建时释放
        try:
            prof = _replace_profile(repo, docker("GET", f"/containers/{quote(replace)}/json", timeout=10))
        except Exception:
            pass
    prof = prof or vllm_profile(repo)
    eff, fixes = recipe_effective(repo, prof)
    saved = recipe_saved(repo)
    return {"model": repo, "task": prof["task"], "recommended": recipe_recommended(repo, prof), "saved": saved,
            "effective": eff, "fixes": fixes, "schema": prof["schema"], "options": recipe_options(eff["args"]),
            "plan": prof["plan"], "warn": prof["warn"], "notes": prof["notes"], "source": prof["source"]}


def recipes_index():
    """已保存配方的模型列表（下载列表里显示「自定义配方」标记）。"""
    try:
        return sorted(f[:-5].replace("__", "/", 1) for f in os.listdir(RECIPES_DIR) if f.endswith(".json"))
    except OSError:
        return []


def is_model_container(c):
    return c["labels"].get("spark.vllm") == "1" or bool(c["labels"].get("spark.engine"))


def model_port(c):
    """vLLM 发布端口；TensorFold 用主机网络，端口记在标签里。"""
    return c["ports"][0] if c["ports"] else int(c["labels"].get("spark.port") or 0) or None


def vllm_deployments():
    out = []
    for c in containers():
        if not is_model_container(c):
            continue
        engine = c["labels"].get("spark.engine") or "vllm"
        port, ready = model_port(c), False
        if c["state"] == "running" and port:
            try:
                path = "/health" if engine == "tensorfold" else "/v1/models"
                with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=1):
                    ready = True
            except Exception:
                pass
        model = c["labels"].get("spark.model")
        tools_ok, tools_why = None, ""
        if engine == "vllm":  # 没开工具调用的聊天模型：Open WebUI 的工具 / opencode 用不了
            local = bool(model and re.fullmatch(r"[\w.-]+/[\w.-]+", model) and _snapshot(model))
            tools_ok, tools_why = cmd_tools_ok(c.get("command"), vllm_model_task(model) if local else "chat", _vllm_caps()[2])
        out.append({**c, "ports": [port] if port else [], "engine": engine,
                    "model": model, "ready": ready, "tools_ok": tools_ok, "tools_why": tools_why})
    return out


def vllm_image_pull(job):
    img, tag = split_image(job["name"])
    try:
        conn = DockerConn(timeout=24 * 3600)
        conn.request("POST", f"/images/create?fromImage={quote(img)}" + (f"&tag={quote(tag)}" if tag else ""))
        resp = conn.getresponse()
        if resp.status >= 400:
            return finish(job, json.loads(resp.read()).get("message"))
        layers = {}
        while line := resp.readline():
            ev = json.loads(line)
            if "error" in ev:
                return finish(job, ev["error"])
            d = ev.get("progressDetail") or {}
            job["detail"] = ev.get("status", "")
            if ev.get("id") and d.get("total"):
                layers[ev["id"]] = (d.get("current", 0), d["total"])
                job["completed"] = sum(c for c, _ in layers.values())
                job["total"] = sum(t for _, t in layers.values())
        finish(job)
    except Exception as e:
        finish(job, str(e))


# ---------- TensorFold（Qwen3.8-Flash-Next 单机方案） ----------
# 配置取自 MiaAI-Lab/Qwen3.8-Flash-Next-Single-DGX-Spark-TensorFold（main@20e15e4 的 scripts/config.sh 与 start.sh，
# 已审查）。不执行方案自带的脚本，用相同的镜像、环境变量与参数直接创建容器；改为只监听本机。

TF_IMAGE = "tensorfold-qwen38:v1.1.4-eab8582"
TF_PREBUILT = ("ghcr.io/miaai-lab/qwen3.8-flash-next-single-dgx-spark-tensorfold"
               "@sha256:5c6c42b9747318c1cd8b6cb85cb69493fff2e82cb23b61e49b9cf54cd09ac28e")
TF_CONTAINER = "qwen38-flash-next-tf"
TF_PORT = 8888
TF_SERVED_NAME = "Qwen3.8-Flash-Next"
TF_RECOMMENDED = "nvidia/Qwen3.8-Flash-Next-FP4-Local"
TF_WEIGHTS_GIB = 81   # 加载 NVIDIA FP4 QAD 检查点占用的内存（方案实测，开启视觉）
TF_RESERVE_GIB = 9    # 引擎始终保留的空闲内存
TF_ENV = {
    "HF_HUB_OFFLINE": "1",
    "TF_FLASHNEXT_DRAFTS": "6", "TF_FLASHNEXT_SAMPLED_HEADS": "1", "TF_FLASHNEXT_SAMPLE_CAND": "1",
    "TF_FLASHNEXT_GATHER_EARLY": "1", "TF_FLASHNEXT_HOST_DRAW_THREADS": "7", "TF_FLASHNEXT_KEEP_LATE": "1",
    "TF_FLASHNEXT_GATHER_READ": "pread", "TF_FLASHNEXT_DRAFT_AHEAD": "1", "TF_FLASHNEXT_WARM_AHEAD": "1",
    "TF_FLASHNEXT_PREFILL_TAIL": "512", "TF_FLASHNEXT_PROMPT_HC2": "1", "TF_FLASHNEXT_PROMPT_SHARED_DIRECT": "1",
    "TF_FLASHNEXT_PROMPT_EXPERT_TILE_ROWS": "256", "TF_FLASHNEXT_HEAD_PIECE": "1536", "TF_FLASHNEXT_PROMPT_GEMM2": "1",
    "TF_FLASHNEXT_SHARED_SIDE": "1", "TF_FLASHNEXT_GDN_LANES": "1", "TF_FLASHNEXT_CONFIDENCE": "-0.4",
    "TF_FLASHNEXT_PRODUCT_STREAMS": "5",
    "TENSORFOLD_MAX_IMAGES": "50", "TENSORFOLD_IMAGE_TOKENS": "16384", "TENSORFOLD_VIDEO_TOKENS": "16384",
    "TENSORFOLD_VISION_WORKSPACE_MIB": "2048", "TENSORFOLD_MEMORY_RESERVE_GIB": str(TF_RESERVE_GIB),
    "TENSORFOLD_NO_UPDATE_CHECK": "1",
}


def tf_kv_gib(context):
    return -(-17888 * context // 2**30)  # fp8 KV，每 token 17888 字节，向上取整


def tf_mem_need_gib(context, vision=True):
    """与方案 start.sh 的启动前检查一致：权重 + 一个满窗口 KV + 8 + 视觉 2 + 保留 + 2。"""
    return TF_WEIGHTS_GIB + tf_kv_gib(context) + 8 + (2 if vision else 0) + TF_RESERVE_GIB + 2


def mem_available_gib():
    with open("/proc/meminfo") as f:
        for line in f:
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) // 2**20
    return 0


def hf_snapshot(repo):
    d = hf_repo_dir(repo)
    rev = read_file(os.path.join(d, "refs", "main"))
    snap = os.path.join(d, "snapshots", rev)
    return (snap, rev) if rev and os.path.isfile(os.path.join(snap, "config.json")) else (None, None)


def tf_compatible(config):
    """TensorFold 方案只跑 Qwen3.8-Flash-Next（model_type qwen4_exp）的 ModelOpt NVFP4 检查点（与方案 prepare.sh 的校验一致）。"""
    config = config or {}
    return config.get("model_type") == "qwen4_exp" and \
        str((config.get("quantization_config") or {}).get("quant_method", "")).lower() == "modelopt"


def tf_eligible(repo):
    snap, _ = hf_snapshot(repo)
    if not snap:
        return False
    try:
        return tf_compatible(json.load(open(os.path.join(snap, "config.json"))))
    except (OSError, ValueError):
        return False


def tf_search(q):
    """在 Hugging Face 上找 TensorFold 能跑的检查点；推荐（方案实测）的排最前。"""
    params = [("search", "Flash-Next"), ("limit", "300"), ("sort", "downloads"), ("direction", "-1")]
    params += [("expand[]", f) for f in HF_FIELDS + ("config",)]
    data = json.loads(fetch("https://huggingface.co/api/models?" + urlencode(params), headers=hf_headers()))
    words = q.lower().split()
    out = [{"id": m["id"], "params": (m.get("safetensors") or {}).get("total"),
            "downloads": m.get("downloads"), "likes": m.get("likes"), "gated": bool(m.get("gated")),
            "library": m.get("library_name"), "updated": m.get("lastModified"),
            "recommended": m["id"] == TF_RECOMMENDED}
           for m in data if tf_compatible(m.get("config")) and all(w in m["id"].lower() for w in words)]
    out.sort(key=lambda m: (not m["recommended"], -(m["downloads"] or 0)))
    return out


def tf_image():
    try:
        info = docker("GET", f"/images/{quote(TF_IMAGE, safe='')}/json", timeout=5)
    except Exception:
        return None
    labels = (info.get("Config") or {}).get("Labels") or {}
    return labels if labels.get("tf.kernels") == "embedded" else None


def tf_status():
    pulling = any(j["kind"] == "image" and j["name"] == TF_PREBUILT and j.get("status") not in ("done", "error")
                  and not j.get("paused") for j in disk_jobs())
    return {"present": tf_image() is not None, "pulling": pulling, "image": TF_IMAGE,
            "mem_available": mem_available_gib(), "weights_gib": TF_WEIGHTS_GIB, "reserve_gib": TF_RESERVE_GIB,
            "recommended": TF_RECOMMENDED}


def tf_deploy(spec):
    repo = spec["model"]
    context = int(spec.get("context") or 262144)
    parallel = int(spec.get("parallel") or 2)
    vision = bool(spec.get("vision", True))
    # parallel 不设上限：放不下时 TensorFold 启动时会自己拒绝（见容器日志）
    if not (1 <= context <= 262144 and parallel >= 1):
        raise RuntimeError("context must be ≤ 262144 and parallel ≥ 1")
    labels = tf_image()
    if labels is None:
        raise RuntimeError("ENGINE_MISSING")
    snap, rev = hf_snapshot(repo)
    if not snap or not tf_eligible(repo):
        raise RuntimeError(f"{repo} is not a downloaded Qwen3.8-Flash-Next checkpoint")
    for c in containers():
        if c["name"] == TF_CONTAINER:
            if c["state"] == "running":
                raise RuntimeError("a TensorFold deployment is already running — remove it first")
            docker("DELETE", f"/containers/{c['id']}?force=1")
    if port_open(TF_PORT):
        raise RuntimeError(f"port {TF_PORT} is already in use")
    need, avail = tf_mem_need_gib(context, vision), mem_available_gib()
    if avail < need and not spec.get("force"):
        raise RuntimeError(f"MEM:{need}:{avail}")
    kcache = os.path.join(HOME, ".cache/tensorfold-qwen38", labels.get("tf.patches") or "default")
    os.makedirs(kcache, exist_ok=True)
    sub = os.path.relpath(snap, HF_CACHE)
    args = ["tensorfold-native", "serve", f"/root/.cache/huggingface/{sub}", "--name", TF_SERVED_NAME,
            "--host", "127.0.0.1", "--port", str(TF_PORT), "--context", str(context), "--parallel", str(parallel),
            "--max-tokens", "32768", "--temperature", "1.0", "--top-p", "0.95", "--top-k", "20",
            "--thinking", "--kv-cache", "fp8"]
    if vision:
        args += ["--vision", "--vision-max-images", "50", "--vision-max-videos", "4", "--vision-image-tokens", "16384"]
    body = {"Image": TF_IMAGE, "Cmd": args, "Env": [f"{k}={v}" for k, v in TF_ENV.items()],
            "Labels": {"spark.engine": "tensorfold", "spark.model": repo, "spark.port": str(TF_PORT)},
            "HostConfig": {"NetworkMode": "host", "IpcMode": "host",
                           "Binds": [f"{HF_CACHE}:/root/.cache/huggingface:ro", f"{kcache}:/cache"],
                           "DeviceRequests": [{"Driver": "nvidia", "Count": -1, "Capabilities": [["gpu"]]}],
                           "Ulimits": [{"Name": "memlock", "Soft": -1, "Hard": -1},
                                       {"Name": "stack", "Soft": 67108864, "Hard": 67108864}],
                           # 不自动重启：开机时其他模型可能已占内存，避免两者抢内存
                           "RestartPolicy": {"Name": "no"}}}
    return {**create_and_start(body, TF_CONTAINER), "port": TF_PORT, "need": need, "available": avail}


# ---------- Tailscale ----------
# tailscaled 以 root 运行，本用户已设为 operator（tailscale set --operator），无需 sudo 即可控制。

def ts(*args, timeout=20):
    try:
        r = subprocess.run(["tailscale", *args], capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr.strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, "", str(e)


def _ts_json(*args):
    code, out, err = ts(*args)
    i = out.find("{")
    if i < 0:
        raise RuntimeError(err or out or "tailscale returned no JSON")
    return json.loads(out[i:])


def ts_status():
    if not shutil.which("tailscale"):
        return {"installed": False}
    try:
        d = _ts_json("status", "--json")
    except Exception as e:
        return {"installed": True, "state": "Unavailable", "error": str(e)}
    prefs = {}
    try:
        prefs = _ts_json("debug", "prefs")
    except Exception:
        pass
    users = {str(k): v.get("LoginName") for k, v in (d.get("User") or {}).items()}

    def node(p):
        return {"id": p.get("ID"), "host": p.get("HostName"), "dns": (p.get("DNSName") or "").rstrip("."),
                "ips": p.get("TailscaleIPs") or [], "os": p.get("OS"), "online": bool(p.get("Online")),
                "last_seen": p.get("LastSeen"), "exit_node": bool(p.get("ExitNode")),
                "exit_option": bool(p.get("ExitNodeOption")), "relay": p.get("Relay"), "cur_addr": p.get("CurAddr"),
                "rx": p.get("RxBytes"), "tx": p.get("TxBytes"), "active": bool(p.get("Active")),
                "user": users.get(str(p.get("UserID")))}

    peers = sorted((node(p) for p in (d.get("Peer") or {}).values()), key=lambda n: (not n["online"], n["host"] or ""))
    routes = prefs.get("AdvertiseRoutes") or []
    tailnet = d.get("CurrentTailnet") or {}
    serve = {}
    try:
        serve = _ts_json("serve", "status", "--json")
    except Exception:
        pass
    return {"installed": True, "state": d.get("BackendState"), "auth_url": d.get("AuthURL") or None,
            "version": (d.get("Version") or "").split("-")[0], "tailnet": tailnet.get("Name"),
            "magic_dns": tailnet.get("MagicDNSEnabled"), "suffix": d.get("MagicDNSSuffix"),
            "self": node(d.get("Self") or {}), "peers": peers, "health": d.get("Health") or [],
            "serving": bool((serve or {}).get("TCP")), "serve_pending": ts_serve_state["running"],
            "serve_enable_url": ts_serve_state["enable_url"], "serve_error": ts_serve_state["error"],
            "prefs": {"accept_routes": prefs.get("RouteAll", False), "accept_dns": prefs.get("CorpDNS", True),
                      "ssh": prefs.get("RunSSH", False), "shields_up": prefs.get("ShieldsUp", False),
                      "hostname": prefs.get("Hostname") or "", "exit_node_id": prefs.get("ExitNodeID") or "",
                      "advertise_exit": "0.0.0.0/0" in routes, "operator": prefs.get("OperatorUser")},
            "user": pwd.getpwuid(os.getuid()).pw_name,
            "operator_ok": not prefs or prefs.get("OperatorUser") == pwd.getpwuid(os.getuid()).pw_name or os.getuid() == 0}


def ts_brief():
    """概览页用的简要状态。"""
    if not shutil.which("tailscale"):
        return {"installed": False}
    try:
        d = _ts_json("status", "--json")
    except Exception:
        return {"installed": True, "state": "Unavailable"}
    peers = (d.get("Peer") or {}).values()
    return {"installed": True, "state": d.get("BackendState"), "ip": ((d.get("Self") or {}).get("TailscaleIPs") or [None])[0],
            "online": sum(1 for p in peers if p.get("Online")), "peers": len(peers), "auth_url": d.get("AuthURL") or None}


def ts_action(body):
    act = body.get("action")
    if act == "up":
        return ts_up([])
    if act == "reauth":  # 切换账号 / 重新登录；不用 logout，因为 logout 会清空 operator 等全部设置
        return ts_up(["--force-reauth"])
    if act == "down":
        code, out, err = ts(act)
    elif act == "set":
        opts = {"accept_routes": "--accept-routes", "accept_dns": "--accept-dns", "ssh": "--ssh",
                "shields_up": "--shields-up", "advertise_exit": "--advertise-exit-node"}
        args = [f"{flag}={'true' if body['value'] else 'false'}" for key, flag in opts.items() if body.get("key") == key]
        if body.get("key") == "hostname":
            name = re.sub(r"[^a-zA-Z0-9-]", "", str(body.get("value") or ""))[:63]
            args = [f"--hostname={name}"]
        elif body.get("key") == "exit_node":
            ip = str(body.get("value") or "")
            if ip and not re.fullmatch(r"[0-9a-fA-F.:]+", ip):
                raise RuntimeError("bad exit node")
            args = [f"--exit-node={ip}"] + (["--exit-node-allow-lan-access=true"] if ip else [])
        if not args:
            raise RuntimeError("unknown setting")
        code, out, err = ts("set", *args)
    elif act == "serve":
        if body.get("value"):
            return ts_serve_on()
        ts_serve_state.update(running=False, enable_url=None, error=None)
        code, out, err = ts("serve", "reset")
    elif act == "ping":
        ip = str(body.get("ip") or "")
        if not re.fullmatch(r"[0-9a-fA-F.:]+", ip):
            raise RuntimeError("bad ip")
        code, out, err = ts("ping", "--c", "1", "--timeout", "5s", ip, timeout=10)
        m = re.search(r"pong from \S+ \(([^)]+)\) via (.+?) in (\S+)", out)
        if m:
            return {"ok": True, "via": m.group(2), "latency": m.group(3)}
        raise RuntimeError((err or out or "no reply").strip().splitlines()[-1])
    else:
        raise RuntimeError("unknown action")
    if code != 0:
        raise RuntimeError(err or out or f"tailscale {act} failed")
    return {"ok": True}


def ts_up(args, retried=False):
    """`tailscale up` 未登录时会一直等待浏览器登录（登录链接出现在 status 的 AuthURL 里），所以放后台；
    几秒内就退出则说明出错，把错误返回给页面。"""
    p = subprocess.Popen(["tailscale", "up", *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         start_new_session=True)
    try:
        out, _ = p.communicate(timeout=4)
    except subprocess.TimeoutExpired:
        threading.Thread(target=p.communicate, daemon=True).start()  # 等待登录中，后台读完输出
        return {"ok": True, "waiting": True}
    if p.returncode == 0:
        return {"ok": True}
    # 已改过设置时 tailscale 要求带上所有非默认参数，并给出完整命令：照它的建议重试一次
    m = re.search(r"^\s*tailscale up (.+)$", out, re.M)
    if m and "requires mentioning all" in out and not retried:
        return ts_up([a for a in shlex.split(m.group(1)) if a.startswith("--")] + [a for a in args if a not in m.group(1)],
                     retried=True)
    lines = [l for l in out.strip().splitlines() if l.strip()]
    if any("access denied" in l.lower() for l in lines):
        raise RuntimeError("NO_OPERATOR")
    raise RuntimeError(lines[0] if lines else f"tailscale up failed ({p.returncode})")


ts_serve_state = {"running": False, "enable_url": None, "error": None}
TS_SERVE = [["--https=443", "http://127.0.0.1:11000"],   # 面板
            ["--https=8443", "http://127.0.0.1:8080"],   # Open WebUI
            ["--https=10000", "http://127.0.0.1:4096"]]  # opencode（有密码保护）


def ts_serve_on():
    """把面板分享到 tailnet。tailnet 还没开 Serve/HTTPS 时，tailscale 会打印一个启用链接并一直等待：
    把链接交给页面显示，命令留在后台，用户在浏览器里启用后它会自己完成配置。"""
    if ts_serve_state["running"]:
        return {"ok": True, "enable_url": ts_serve_state["enable_url"]}
    ts_serve_state.update(running=True, enable_url=None, error=None)
    found = threading.Event()

    def worker():
        try:
            for args in TS_SERVE:
                p = subprocess.Popen(["tailscale", "serve", "--bg", *args], stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, start_new_session=True)
                out = []
                for line in p.stdout:
                    out.append(line)
                    m = re.search(r"https://login\.tailscale\.com/\S+", line)
                    if m:
                        ts_serve_state["enable_url"] = m.group(0)
                        found.set()
                if p.wait() != 0:
                    ts_serve_state["error"] = "".join(out).strip()[-300:] or "tailscale serve failed"
                    return
            ts_serve_state["enable_url"] = None
        finally:
            ts_serve_state["running"] = False
            found.set()

    threading.Thread(target=worker, daemon=True).start()
    found.wait(6)  # 已启用时几秒内完成；未启用时拿到链接就返回
    if ts_serve_state["error"]:
        raise RuntimeError(ts_serve_state["error"])
    return {"ok": True, "enable_url": ts_serve_state["enable_url"]}


def ts_netcheck():
    d = _ts_json("netcheck", "--format=json")
    lat = d.get("RegionLatency") or {}
    best = min(lat.items(), key=lambda kv: kv[1]) if lat else (None, None)
    return {"udp": d.get("UDP"), "ipv4": d.get("IPv4"), "ipv6": d.get("IPv6"), "global_v4": d.get("GlobalV4"),
            "nat_varies": d.get("MappingVariesByDestIP"), "upnp": d.get("UPnP"), "pmp": d.get("PMP"), "pcp": d.get("PCP"),
            "derp": d.get("PreferredDERP"), "derp_ms": round(best[1] / 1e6) if best[1] else None, "regions": len(lat)}


# ---------- opencode：自动把当前部署的模型配置为后端 ----------
# 生成 ~/.config/spark/opencode.json（经 OPENCODE_CONFIG 与用户自己的 ~/.config/opencode 配置合并）；
# 模型集合变化时重写并重启 spark-opencode 服务。

OPENCODE_CONFIG = os.path.join(CONF, "opencode.json")
OPENCODE_PORT = 4096
_ollama_caps = {}  # digest -> (supports tools, context length)


def _openai_models(port):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/models", timeout=2) as r:
            return json.load(r).get("data") or []
    except Exception:
        return []


def _ollama_model_info(m):
    key = m.get("digest") or m["name"]
    if key not in _ollama_caps:
        try:
            info = ollama("/api/show", {"model": m["name"]}, timeout=10)
            ctx = next((v for k, v in (info.get("model_info") or {}).items() if k.endswith(".context_length")), None)
            _ollama_caps[key] = ("tools" in (info.get("capabilities") or []), ctx)
        except Exception:
            return (False, None)
    return _ollama_caps[key]


def opencode_desired():
    providers, order = {}, []
    deployments = []
    try:
        deployments = vllm_deployments()
    except Exception:
        pass
    for d in deployments:
        if d["state"] != "running" or not d["ready"] or not d["ports"]:
            continue
        if d.get("tools_ok") is False:  # opencode 靠工具调用工作：没开工具调用的部署只会报错，不列出
            continue
        port, engine = d["ports"][0], d["engine"]
        models = {}
        for m in _openai_models(port):
            ctx = m.get("max_model_len") or m.get("context_length")
            models[m["id"]] = {"name": f"{m['id']} ({'TensorFold' if engine == 'tensorfold' else 'vLLM'})",
                               "tool_call": True, "reasoning": engine == "tensorfold" or None,
                               "limit": {"context": int(ctx), "output": min(32768, int(ctx) // 2)} if ctx else None}
            models[m["id"]] = {k: v for k, v in models[m["id"]].items() if v is not None}
        if models:
            pid = f"spark-{engine}-{port}"
            providers[pid] = {"npm": "@ai-sdk/openai-compatible",
                              "name": f"Spark · {'TensorFold' if engine == 'tensorfold' else 'vLLM'} :{port}",
                              "options": {"baseURL": f"http://127.0.0.1:{port}/v1"}, "models": models}
            order += [(0 if engine == "tensorfold" else 1, f"{pid}/{mid}") for mid in models]
    for r in remote_deployments_view():
        if not r["ready"]:
            continue
        pid = f"spark-remote-{r['server']}-{r['lport']}"
        label = f"{r['model']} ({'vLLM' if r['engine'] == 'vllm' else 'Ollama'} @ {r['server']})"
        providers[pid] = {"npm": "@ai-sdk/openai-compatible", "name": f"Spark · {r['server']} :{r['lport']}",
                          "options": {"baseURL": f"http://127.0.0.1:{r['lport']}/v1"},
                          "models": {r["model"]: {"name": label, "tool_call": True}}}
        order.append((3, f"{pid}/{r['model']}"))
    tags = try_ollama("/api/tags") or {}
    om = {}
    for m in tags.get("models", []):
        tools, ctx = _ollama_model_info(m)
        if tools:  # opencode 要靠工具调用读写文件、执行命令
            om[m["name"]] = {"name": f"{m['name']} (Ollama)", "tool_call": True,
                             # Ollama 按请求的上下文分配内存，模型标称的 256K 很容易撑爆统一内存
                             **({"limit": {"context": min(int(ctx), 32768), "output": 8192}} if ctx else {})}
    if om:
        providers["spark-ollama"] = {"npm": "@ai-sdk/openai-compatible", "name": "Spark · Ollama",
                                     "options": {"baseURL": "http://127.0.0.1:11434/v1"}, "models": om}
        order += [(2, f"spark-ollama/{n}") for n in om]
    cfg = {"$schema": "https://opencode.ai/config.json", "provider": providers}
    if order:
        cfg["model"] = sorted(order)[0][1]
    return cfg


def opencode_sync(force=False):
    cfg = opencode_desired()
    old = _read_json(OPENCODE_CONFIG)
    if old == cfg and not force:
        return False
    _write_json(OPENCODE_CONFIG, cfg)
    env = {**os.environ, **USER_ENV}
    if subprocess.run(["systemctl", "--user", "is-active", "spark-opencode"], capture_output=True, text=True,
                      env=env).stdout.strip() == "active":
        subprocess.run(["systemctl", "--user", "restart", "spark-opencode"], env=env, capture_output=True, timeout=60)
    return True


def opencode_status():
    cfg = _read_json(OPENCODE_CONFIG) or {}
    return {"running": port_open(OPENCODE_PORT), "default": cfg.get("model"),
            "password": read_file(os.path.join(CONF, "opencode_token")),
            "models": [f"{pid}/{mid}" for pid, p in (cfg.get("provider") or {}).items() for mid in p.get("models", {})]}


# ---------- 远程服务器：SSH 免密登录 + GPU 监控 ----------
# 面板专用密钥 ~/.ssh/id_spark 与 ssh 配置 ~/.config/spark/ssh_config（ControlMaster 复用连接，轮询很轻）。
# 添加服务器时用一次性密码经 ssh-copy-id 装上公钥，密码不落盘。

SSH_DIR = os.path.join(HOME, ".ssh")
SSH_KEY = os.path.join(SSH_DIR, "id_spark")
SSH_CFG = os.path.join(CONF, "ssh_config")
SERVERS_FILE = os.path.join(CONF, "servers.json")
remote_state = {}  # 服务器名 -> 最近一次轮询结果


def servers():
    return _read_json(SERVERS_FILE, [])


def ssh_alias(srv):
    return "spark-" + srv["name"]


def write_ssh_config(lst):
    lines = []
    for srv in lst:
        lines += [f"Host {ssh_alias(srv)}", f"  HostName {srv['host']}", f"  User {srv['user']}",
                  f"  Port {srv.get('port', 22)}", f"  IdentityFile {SSH_KEY}", "  IdentitiesOnly yes",
                  "  ControlMaster auto", f"  ControlPath {SSH_DIR}/cm-spark-%C", "  ControlPersist 10m",
                  "  ServerAliveInterval 30", "  StrictHostKeyChecking accept-new",
                  f"  UserKnownHostsFile {os.path.join(CONF, 'known_hosts')}", ""]
    os.makedirs(CONF, exist_ok=True)
    with open(os.open(SSH_CFG, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write("\n".join(lines))


def save_servers(lst):
    _write_json(SERVERS_FILE, lst)
    write_ssh_config(lst)


def ensure_ssh_key():
    if not os.path.exists(SSH_KEY):
        os.makedirs(SSH_DIR, mode=0o700, exist_ok=True)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "spark-dashboard", "-f", SSH_KEY],
                       check=True, capture_output=True)


def ssh_cmd(srv, *args):
    return ["ssh", "-F", SSH_CFG, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", ssh_alias(srv), *args]


def remote_run(srv, script, timeout=30):
    r = subprocess.run(ssh_cmd(srv, "bash -s"), input=script, capture_output=True, text=True, timeout=timeout)
    return r.returncode, r.stdout, r.stderr.strip()


# ---------- Spark Agents 回复里的文件链接：下载本机或远程服务器上的文件（目录打包成 .tar.gz） ----------
def agent_file(h, q):
    target, path, cwd = q.get("target") or "local", (q.get("path") or "").strip(), (q.get("cwd") or "~").strip()
    if not path or "\0" in path or "\0" in cwd:
        return h._json({"error": "missing path"}, 400)
    inline = q.get("inline") == "1"
    if target == "local":
        p = os.path.expanduser(path)
        if not os.path.isabs(p):
            p = os.path.join(os.path.expanduser(cwd), p)
        p = os.path.realpath(p)
        if os.path.isdir(p):
            kind, size = "dir", None
            cmd = ["tar", "-czf", "-", "-C", os.path.dirname(p) or "/", os.path.basename(p) or "."]
        elif os.path.isfile(p):
            kind, size, cmd = "file", os.path.getsize(p), None
        else:
            return h._json({"error": f"not found: {path}"}, 404)
    else:
        srv = next((x for x in servers() if x["name"] == target), None)
        if not srv:
            return h._json({"error": f"unknown server {target}"}, 404)
        q_ = shlex.quote
        # ~ 开头的路径交给远程 shell 展开；相对路径相对会话目录
        rp = ('"$HOME"' + q_(path[1:]) if path.startswith("~") else q_(path))
        rc = ('"$HOME"' + q_(cwd[1:]) if cwd.startswith("~") else q_(cwd))
        probe = f'cd {rc} 2>/dev/null || cd; p={rp}; p=$(readlink -f -- "$p") || exit 3; ' \
                'if [ -d "$p" ]; then echo "dir $p"; elif [ -f "$p" ]; then echo "file $(stat -c %s -- "$p") $p"; else exit 3; fi'
        try:
            r = subprocess.run(ssh_cmd(srv, probe), capture_output=True, text=True, timeout=30)
        except subprocess.TimeoutExpired:
            return h._json({"error": f"{target} did not answer"}, 504)
        if r.returncode or not r.stdout.strip():
            return h._json({"error": f"not found on {target}: {path}"}, 404)
        parts = r.stdout.strip().split(" ", 2) if r.stdout.startswith("file ") else r.stdout.strip().split(" ", 1)
        if parts[0] == "file":
            kind, size, p = "file", int(parts[1]), parts[2]
            cmd = ssh_cmd(srv, f"cat -- {q_(p)}")
        else:
            kind, size, p = "dir", None, parts[1]
            cmd = ssh_cmd(srv, f"tar -czf - -C {q_(os.path.dirname(p) or '/')} {q_(os.path.basename(p) or '.')}")
    name = (os.path.basename(p.rstrip("/")) or "download") + (".tar.gz" if kind == "dir" else "")
    if q.get("check") == "1":
        return h._json({"name": name, "size": size, "dir": kind == "dir", "path": p})
    ctype = "application/gzip" if kind == "dir" else "application/octet-stream"
    if inline and kind == "file":
        import mimetypes
        ctype = mimetypes.guess_type(name)[0] or "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/json", "application/xml", "application/javascript"):
            ctype = "text/plain; charset=utf-8"  # 文本一律按纯文本显示，不在本站执行 HTML/JS
    h.send_response(200)
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Disposition", f"{'inline' if inline else 'attachment'}; filename*=UTF-8''{quote(name)}")
    h.send_header("X-Content-Type-Options", "nosniff")
    h.send_header("Content-Security-Policy", "sandbox")
    h.send_header("Cache-Control", "no-store")
    if size is not None:
        h.send_header("Content-Length", str(size))
    h.end_headers()
    proc = None
    try:
        if cmd is None:
            with open(p, "rb") as f:
                shutil.copyfileobj(f, h.wfile, 1 << 20)
        else:
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            shutil.copyfileobj(proc.stdout, h.wfile, 1 << 20)
    except (BrokenPipeError, ConnectionResetError):
        pass
    finally:
        if proc:
            proc.kill()
            proc.wait()


# ---------- Spark Agents 拖拽上传：文件临时放到会话所在机器，24 小时后自动删除 ----------
UPLOAD_TTL_MIN = 24 * 60
UPLOAD_MAX = 4 << 30
UPLOAD_LOCAL = os.path.expanduser("~/.cache/spark/uploads")  # 本机 /tmp 是内存盘，放磁盘上


def clean_local_uploads():
    try:
        now = time.time()
        for e in os.scandir(UPLOAD_LOCAL):
            if now - e.stat(follow_symlinks=False).st_mtime > UPLOAD_TTL_MIN * 60:
                shutil.rmtree(e.path, ignore_errors=True) if e.is_dir(follow_symlinks=False) else os.unlink(e.path)
    except OSError:
        pass


def _upload_name(raw):
    raw = raw or ""
    try:  # 未经百分号编码的 UTF-8 文件名会被按 latin-1 解出来
        raw = raw.encode("latin-1").decode("utf-8")
    except (UnicodeEncodeError, UnicodeDecodeError):
        pass
    name = os.path.basename(raw.replace("\\", "/")).strip()
    name = re.sub(r"[\x00-\x1f]", "_", name)[:180].lstrip("-")
    return name if name not in ("", ".", "..") else "file"


def agent_upload(h, q, length):
    target, name = q.get("target") or "local", _upload_name(q.get("name"))
    if length <= 0:
        return h._json({"error": "empty file"}, 400)
    if length > UPLOAD_MAX:
        return h._json({"error": f"file is larger than {UPLOAD_MAX >> 30} GB"}, 413)
    tok = secrets.token_hex(6)

    def pump(write):
        left = length
        while left > 0:
            chunk = h.rfile.read(min(left, 1 << 20))
            if not chunk:
                raise OSError("upload interrupted")
            write(chunk)
            left -= len(chunk)

    if target == "local":
        os.makedirs(UPLOAD_LOCAL, mode=0o700, exist_ok=True)
        os.chmod(UPLOAD_LOCAL, 0o700)
        clean_local_uploads()
        d = os.path.join(UPLOAD_LOCAL, tok)
        os.mkdir(d, 0o700)
        dest = os.path.join(d, name)
        try:
            with open(dest, "wb") as f:
                pump(f.write)
        except OSError as e:
            shutil.rmtree(d, ignore_errors=True)
            return h._json({"error": str(e)}, 400)
    else:
        srv = next((x for x in servers() if x["name"] == target), None)
        if not srv:
            return h._json({"error": f"unknown server {target}"}, 404)
        qn = shlex.quote(name)
        script = (f'r="${{TMPDIR:-/tmp}}/spark-uploads-$(id -u)"; umask 077; mkdir -p "$r" && chmod 700 "$r" || exit 1; '
                  f'find "$r" -mindepth 1 -maxdepth 1 -mmin +{UPLOAD_TTL_MIN} -exec rm -rf {{}} + 2>/dev/null; '
                  f'd="$r/{tok}"; mkdir "$d" && cat > "$d"/{qn} && printf "%s\\n" "$d"/{qn}')
        p = subprocess.Popen(ssh_cmd(srv, script), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            pump(p.stdin.write)
            p.stdin.close()
            out, err = p.communicate(timeout=120)
        except (OSError, subprocess.TimeoutExpired) as e:
            p.kill()
            return h._json({"error": f"upload to {target} failed: {e}"}, 502)
        if p.returncode or not out.strip():
            return h._json({"error": f"upload to {target} failed: " + err.decode(errors="replace").strip()[-200:]}, 502)
        dest = out.decode().strip().splitlines()[-1]
    return h._json({"path": dest, "name": name, "size": length, "target": target})


def server_add(body):
    host = (body.get("host") or "").strip()
    user = (body.get("user") or "").strip()
    if not re.fullmatch(r"[\w.-]+", host) or not re.fullmatch(r"[\w.-]+", user):
        raise RuntimeError("invalid host or user")
    name = re.sub(r"[^a-zA-Z0-9-]", "", body.get("name") or host.split(".")[0])[:32] or "server"
    base = (body.get("base") or f"/scratch/{user}/spark").rstrip("/")
    if not re.fullmatch(r"/[\w./-]+", base):
        raise RuntimeError("invalid base directory")
    srv = {"name": name, "host": host, "user": user, "port": int(body.get("port") or 22), "base": base}
    save_servers([x for x in servers() if x["name"] != name] + [srv])
    ensure_ssh_key()
    if remote_run(srv, "true", timeout=20)[0] == 0:
        return {"ok": True, "name": name, "key": "already installed"}
    password = body.get("password") or ""
    if not password:
        raise RuntimeError("NEED_PASSWORD")
    # 一次性 askpass：密码只经环境变量传给这一次 ssh-copy-id
    askpass = os.path.join(CONF, ".askpass.sh")
    with open(os.open(askpass, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o700), "w") as f:
        f.write('#!/bin/sh\nprintf "%s\\n" "$SPARK_SSH_PASSWORD"\n')
    env = {**os.environ, "SSH_ASKPASS": askpass, "SSH_ASKPASS_REQUIRE": "force", "SPARK_SSH_PASSWORD": password,
           "DISPLAY": os.environ.get("DISPLAY", ":0")}
    try:
        r = subprocess.run(["ssh-copy-id", "-F", SSH_CFG, "-i", SSH_KEY + ".pub",
                            "-o", "ControlMaster=no", "-o", "ControlPath=none", ssh_alias(srv)],
                           env=env, capture_output=True, text=True, timeout=90, stdin=subprocess.DEVNULL,
                           start_new_session=True)
    finally:
        env.pop("SPARK_SSH_PASSWORD", None)
    if remote_run(srv, "true", timeout=20)[0] != 0:
        msg = (r.stderr or r.stdout or "").strip().splitlines()
        raise RuntimeError("key install failed: " + (msg[-1] if msg else "check the password"))
    return {"ok": True, "name": name, "key": "installed"}


def server_remove(name):
    srv = next((x for x in servers() if x["name"] == name), None)
    if srv:
        subprocess.run(["ssh", "-F", SSH_CFG, "-O", "exit", ssh_alias(srv)], capture_output=True, timeout=10)
    save_servers([x for x in servers() if x["name"] != name])
    remote_state.pop(name, None)


GPU_PROBE = r"""
echo '##INFO'; hostname; uname -m; nproc; awk '/MemTotal|MemAvailable/{print $2}' /proc/meminfo
d="$BASE"; while [ ! -d "$d" ]; do d=$(dirname "$d"); done; df -Pk "$d" | tail -1
if docker info >/dev/null 2>&1; then echo docker_ok; else echo docker_no; fi
echo '##GPU'; nvidia-smi --query-gpu=index,uuid,name,memory.total,memory.used,utilization.gpu,temperature.gpu,compute_cap --format=csv,noheader,nounits 2>/dev/null
echo '##APPS'; nvidia-smi --query-compute-apps=gpu_uuid,pid,used_memory --format=csv,noheader,nounits 2>/dev/null
echo '##PS'; pids=$(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null | tr -d ' ' | paste -sd, -)
[ -n "$pids" ] && ps -o pid=,user:32=,etimes=,comm= -p "$pids" 2>/dev/null
echo '##END'
"""


def parse_probe(srv, out):
    sec, data = None, {"INFO": [], "GPU": [], "APPS": [], "PS": []}
    for line in out.splitlines():
        if line.startswith("##"):
            sec = line[2:]
            continue
        if sec in data and line.strip():
            data[sec].append(line.strip())
    info = data["INFO"]
    disk = info[5].split() if len(info) > 5 else []
    ps = {}
    for line in data["PS"]:
        parts = line.split(None, 3)
        if len(parts) >= 3:
            ps[parts[0]] = {"user": parts[1], "secs": int(parts[2]) if parts[2].isdigit() else None,
                            "cmd": parts[3] if len(parts) > 3 else ""}
    apps = {}
    for line in data["APPS"]:
        uuid_, pid, mem = [x.strip() for x in line.split(",")]
        apps.setdefault(uuid_, []).append({"pid": pid, "mem_mib": num(mem), **ps.get(pid, {"user": "?"})})
    gpus = []
    for line in data["GPU"]:
        idx, uuid_, name, total, used, util, temp, cap = [x.strip() for x in line.split(",")]
        procs = apps.get(uuid_, [])
        users = sorted({p["user"] for p in procs})
        mine = srv["user"] in users
        others = [u for u in users if u != srv["user"]]
        used_mib, util_pct = num(used) or 0, num(util) or 0
        if mine and others:
            status = "shared"
        elif mine:
            status = "mine"
        elif others or used_mib > 1024 or util_pct > 5:
            status = "busy"          # 别人在用（或看不到进程但显存/算力被占）
        else:
            status = "available"
        gpus.append({"index": int(idx), "name": name.replace("NVIDIA ", ""), "mem_total": num(total), "mem_used": used_mib,
                     "cc": num(cap),
                     "util": util_pct, "temp": num(temp), "status": status, "users": users, "procs": procs})
    return {"online": True, "error": None, "updated": time.time(), "gpus": gpus,
            "info": {"hostname": info[0] if info else None, "arch": info[1] if len(info) > 1 else None,
                     "cpus": int(info[2]) if len(info) > 2 and info[2].isdigit() else None,
                     "mem_total": int(info[3]) * 1024 if len(info) > 3 and info[3].isdigit() else None,
                     "mem_avail": int(info[4]) * 1024 if len(info) > 4 and info[4].isdigit() else None,
                     "disk_free": int(disk[3]) * 1024 if len(disk) > 3 and disk[3].isdigit() else None,
                     "docker": "docker_ok" in info}}


def poll_server(srv):
    try:
        poll_remote_deps(srv)
    except Exception:
        pass
    try:
        code, out, err = remote_run(srv, f"BASE={shlex.quote(srv['base'])}\n" + GPU_PROBE, timeout=25)
        if code != 0 or "##END" not in out:
            raise RuntimeError(err.splitlines()[-1] if err else f"ssh exit {code}")
        remote_state[srv["name"]] = parse_probe(srv, out)
    except Exception as e:
        old = remote_state.get(srv["name"], {})
        remote_state[srv["name"]] = {**old, "online": False, "error": str(e)[:200], "updated": time.time()}


def remote_poll_loop():
    while True:
        lst = servers()
        threads = [threading.Thread(target=poll_server, args=(srv,), daemon=True) for srv in lst]
        for t in threads:
            t.start()
        for t in threads:
            t.join(30)
        time.sleep(10)


def remote_gpu_kill(server, pid):
    srv = server_by_name(server)
    pid = str(int(pid))
    procs = [x for g in (remote_state.get(server, {}).get("gpus") or []) for x in g["procs"]]
    proc = next((x for x in procs if x["pid"] == pid), None)
    if not proc or proc.get("user") != srv["user"]:
        raise RuntimeError("only your own GPU processes on this server can be ended")
    remote_run(srv, f"kill {pid} 2>/dev/null; for i in 1 2 3 4 5; do kill -0 {pid} 2>/dev/null || exit 0; sleep 1; done; kill -9 {pid}",
               timeout=30)
    poll_server(srv)
    return {"ok": True}


def servers_view():
    out = []
    for srv in servers():
        st = remote_state.get(srv["name"], {"online": None})
        gpus = st.get("gpus") or []
        out.append({**srv, **st, "available": sum(1 for g in gpus if g["status"] == "available"),
                    "mine": sum(1 for g in gpus if g["status"] in ("mine", "shared")), "total": len(gpus)})
    return out


# ---------- Claude Code / Codex：本机与远程服务器上的网页终端会话 ----------
# 网页终端由 ttyd（用户服务 spark-term，/term/）提供，每次连接调用 agent_term.py，
# 在 tmux 会话里运行（关掉网页继续运行）。这里只负责探测版本/登录状态、列出和结束会话。

AGENT_LAUNCH = os.path.join(HERE, "agent-launch.sh")
AGENTS_FILE = os.path.join(CONF, "agents.json")  # 手动指定的程序路径 {目标: {"claude": 路径, "codex": 路径}}
agent_state = {}  # 目标 -> 最近一次探测结果
agent_busy = set()


def _agent_parse(out):
    line = next((x for x in out.splitlines() if x.startswith("@@SPARK@@")), None)
    if not line:
        raise RuntimeError("no status")
    return json.loads(line[len("@@SPARK@@"):])


def agent_probe(target):
    over = _read_json(AGENTS_FILE, {}).get(target) or {}
    args = ["status", over.get("claude", ""), over.get("codex", "")]
    try:
        if target == "local":
            r = subprocess.run(["bash", "-i", AGENT_LAUNCH, *args], capture_output=True, text=True, errors="replace", timeout=60,
                               stdin=subprocess.DEVNULL,
                               env={**os.environ, **USER_ENV, "PATH": f"{HOME}/.local/share/mise/command-wrappers/bin:"
                                    f"{HOME}/.local/share/mise/shims:{HOME}/.local/bin:/usr/local/bin:/usr/bin"})
        else:
            srv = server_by_name(target)
            with open(AGENT_LAUNCH) as f:
                r = subprocess.run(ssh_cmd(srv, "bash -i -s " + " ".join(shlex.quote(a) for a in args)),
                                   input=f.read(), capture_output=True, text=True, errors="replace", timeout=90)
        agent_state[target] = {**_agent_parse(r.stdout), "online": True, "error": None, "updated": time.time()}
    except Exception as e:
        agent_state[target] = {**agent_state.get(target, {}), "online": False, "error": str(e)[:200],
                               "updated": time.time()}
    finally:
        agent_busy.discard(target)


def agents_view(refresh=False):
    """立即返回缓存；超过 20 秒（或要求刷新）就在后台重新探测。"""
    out = []
    for t in ["local"] + [s["name"] for s in servers()]:
        st = agent_state.get(t)
        if (refresh or not st or time.time() - st["updated"] > 20) and t not in agent_busy:
            agent_busy.add(t)
            threading.Thread(target=agent_probe, args=(t,), daemon=True).start()
        out.append({"target": t, "paths": _read_json(AGENTS_FILE, {}).get(t) or {}, **(st or {"online": None})})
    return out


def agent_action(body):
    target = body.get("target") or ""
    if target != "local":
        srv = server_by_name(target)
    if body.get("action") == "kill":
        sess = body.get("session") or ""
        if not re.fullmatch(r"ag-[A-Za-z0-9_-]{1,40}", sess):
            raise RuntimeError("invalid session")
        cmd = f"tmux kill-session -t {shlex.quote(sess)}"
        if target == "local":
            subprocess.run(["sh", "-c", cmd], env={**os.environ, **USER_ENV}, capture_output=True, timeout=20)
        else:
            remote_run(srv, cmd, timeout=30)
    elif body.get("action") == "path":  # 手动指定程序路径（留空 = 自动检测）
        tool, path = body.get("tool"), (body.get("path") or "").strip()
        if tool not in ("claude", "codex") or (path and not re.fullmatch(r"/[\w./+@-]{1,300}", path)):
            raise RuntimeError("invalid path")
        cfg = _read_json(AGENTS_FILE, {})
        cfg.setdefault(target, {})[tool] = path
        if not path:
            cfg[target].pop(tool)
        _write_json(AGENTS_FILE, cfg)
    else:
        raise RuntimeError("unknown action")
    agent_probe(target)
    return agents_view()



# ---------- 远程部署（vLLM / Ollama）：自动安装、下载、启动、端口转发回本机 ----------
# 每个部署 = 远程 <base>/deploy/<id>/run.sh（setsid nohup 后台运行，SSH 断开、面板重启都不影响），
# 依次：按需安装 → 下载模型 → 启动服务，每步写 status.json。本机用 systemd-run 的 ssh -L 单元把端口转发回来。

REMOTE_FILE = os.path.join(CONF, "remote.json")
remote_live = {}  # 部署 id -> 最近一次远程探测结果


def remote_deps():
    return _read_json(REMOTE_FILE, [])


def save_remote_deps(lst):
    _write_json(REMOTE_FILE, lst)


def server_by_name(name):
    srv = next((x for x in servers() if x["name"] == name), None)
    if not srv:
        raise RuntimeError(f"unknown server {name}")
    return srv


def remote_put(srv, path, content, mode="600"):
    code, out, err = remote_run(srv, f"mkdir -p {shlex.quote(os.path.dirname(path))} && cat > {shlex.quote(path)} "
                                     f"<<'SPARK_EOF'\n{content}\nSPARK_EOF\nchmod {mode} {shlex.quote(path)}", timeout=60)
    if code != 0:
        raise RuntimeError(f"upload failed: {err}")


RUN_COMMON = r"""set -u
B=__BASE__; D=$B/deploy/__ID__
mkdir -p "$D" "$B/bin" "$B/cache/tmp"
cd "$D"
# 缓存全部放在 base 下，避免占用家目录配额
export UV_CACHE_DIR=$B/cache/uv UV_PYTHON_INSTALL_DIR=$B/python XDG_CACHE_HOME=$B/cache TMPDIR=$B/cache/tmp
export PIP_CACHE_DIR=$B/cache/pip HF_HOME=$B/hf
[ -f "$D/env" ] && . "$D/env"
st() { printf '{"step":"%s","detail":"%s","time":%s}\n' "$1" "${2:-}" "$(date +%s)" > "$D/status.json"; }
fail() { st failed "$1"; exit 1; }
if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]__RPORT__$"; then fail "port __RPORT__ is already in use on this server"; fi
"""

RUN_VLLM = r"""
if [ ! -x "$B/vllm-venv/bin/vllm" ]; then
  st installing "uv"
  [ -x "$B/bin/uv" ] || { curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="$B/bin" UV_NO_MODIFY_PATH=1 sh >> log 2>&1; } || fail "uv install failed"
  st installing "Python 3.12 + vLLM (several GB, first time only)"
  "$B/bin/uv" venv --python 3.12 "$B/vllm-venv" >> log 2>&1 || fail "venv creation failed"
  "$B/bin/uv" pip install --python "$B/vllm-venv/bin/python" vllm >> log 2>&1 || fail "pip install vllm failed (see log)"
fi
# vLLM 启动时编译内核要用 ninja（服务器上通常没有）；pip 版自带二进制，无需 root
if [ ! -x "$B/vllm-venv/bin/ninja" ]; then
  st installing "ninja"
  "$B/bin/uv" pip install --python "$B/vllm-venv/bin/python" ninja >> log 2>&1 || fail "pip install ninja failed (see log)"
fi
export PATH="$B/vllm-venv/bin:$PATH"
# 服务器通常没装 CUDA 开发包（无 nvcc），不能现场编译 FlashInfer 内核：先下载预编译内核，再关掉需要 JIT 的采样器
if [ ! -f "$B/vllm-venv/.kernels" ]; then
  st installing "prebuilt kernels"
  vllm download-kernels >> log 2>&1 && touch "$B/vllm-venv/.kernels"
fi
command -v nvcc >/dev/null || export VLLM_USE_FLASHINFER_SAMPLER=0
M=__MODEL_DIR__
if [ ! -f "$M/.spark-complete" ]; then
  st downloading ""
  SPARK_LOCAL_DIR="$M" python3 "$B/bin/hf_fetch.py" __REPO__ "$D/dl" >> log 2>&1 || fail "download failed (see log)"
fi
st starting ""
export CUDA_VISIBLE_DEVICES=__GPUS__
exec "$B/vllm-venv/bin/vllm" serve "$M" --served-model-name __REPO__ --host 127.0.0.1 --port __RPORT__ __ARGS__ >> log 2>&1
"""

RUN_OLLAMA = r"""
O=$B/ollama/bin/ollama
if [ ! -x "$O" ]; then
  st installing "Ollama (first time only)"
  a=amd64; [ "$(uname -m)" = aarch64 ] && a=arm64
  mkdir -p "$B/ollama"
  { curl -fsSL "https://ollama.com/download/ollama-linux-$a.tgz" | tar -xz -C "$B/ollama"; } >> log 2>&1 \
    || { curl -fsSL "https://ollama.com/download/ollama-linux-$a.tar.zst" | tar --zstd -x -C "$B/ollama"; } >> log 2>&1 \
    || fail "Ollama download failed (see log)"
  [ -x "$O" ] || fail "Ollama binary not found after install"
fi
export OLLAMA_HOST=127.0.0.1:__RPORT__ OLLAMA_MODELS=__MODEL_DIR__ OLLAMA_KEEP_ALIVE=-1 CUDA_VISIBLE_DEVICES=__GPUS__
# 关掉 Vulkan：CUDA_VISIBLE_DEVICES 管不住它，否则 Ollama 会把模型放到别的（可能是别人的）GPU 上
export GGML_VK_VISIBLE_DEVICES=-1 OLLAMA_VULKAN=0
mkdir -p "$OLLAMA_MODELS"
st starting "ollama serve"
"$O" serve >> log 2>&1 &
SP=$!
for i in $(seq 90); do curl -s "http://$OLLAMA_HOST/api/version" >/dev/null && break; sleep 1; done
st downloading ""
"$O" pull __REPO__ > pull.log 2>&1 || { kill $SP; fail "ollama pull failed (see log)"; }
st loading ""
curl -s "http://$OLLAMA_HOST/api/generate" -d '{"model":"'__REPO__'","keep_alive":-1}' >/dev/null
st serving ""
wait $SP
"""


def remote_deploy(body):
    srv = server_by_name(body["server"])
    engine = body.get("engine")
    if engine not in ("vllm", "ollama"):
        raise RuntimeError("remote engine must be vllm or ollama")
    model = body["model"].strip()
    if not re.fullmatch(r"[\w./:-]+", model):
        raise RuntimeError("invalid model name")
    gpus = sorted({int(g) for g in body.get("gpus") or []})
    if not gpus:
        raise RuntimeError("choose at least one GPU")
    rport = int(body.get("rport") or (8000 if engine == "vllm" else 11434))
    lport = int(body.get("lport") or rport)
    if not (1024 <= rport <= 65535 and 1024 <= lport <= 65535):
        raise RuntimeError("ports must be 1024–65535")
    if any(d["lport"] == lport for d in remote_deps()) or (port_open(lport) and not body.get("force_port")):
        raise RuntimeError(f"local port {lport} is already in use — pick another local port")
    folder = re.sub(r"[^\w.-]+", "--", model)
    default_dir = f"{srv['base']}/models/{folder}" if engine == "vllm" else f"{srv['base']}/ollama-models"
    model_dir = (body.get("dir") or default_dir).rstrip("/")
    if not re.fullmatch(r"/[\w./-]+", model_dir):
        raise RuntimeError("invalid model directory")
    did = f"{engine}-{folder.lower()[:40]}-{rport}"
    args = ""
    if engine == "vllm":
        extra = body.get("extra") or ""
        rec = vllm_recommend(model)
        task = vllm_model_task(model)  # 本机没下载时按模型名判断
        if task == "chat" and "--tool-call-parser" not in extra and rec.get("reasoning") and "--reasoning-parser" not in extra:
            extra = f"{extra} --reasoning-parser {rec['reasoning']}".strip()
        # 与本机部署相同的保证：聊天模型同时带 --enable-auto-tool-choice 和有效的 --tool-call-parser
        # （服务器上是 pip 装的最新 vLLM，解析器列表可能比本机镜像新：只补缺的，不替换用户填写的解析器）
        extra, _ = vllm_ensure_tools(extra, task, rec["tool"])
        args = (f"--tensor-parallel-size {len(gpus)} --gpu-memory-utilization {float(body.get('gpu_mem') or 0.9)} "
                + (f"--max-model-len {int(body['max_len'])} " if body.get("max_len") else "")
                + " ".join(shlex.quote(a) for a in shlex.split(extra)))
    script = (RUN_COMMON + (RUN_VLLM if engine == "vllm" else RUN_OLLAMA)) \
        .replace("__BASE__", shlex.quote(srv["base"])).replace("__ID__", did) \
        .replace("__RPORT__", str(rport)).replace("__MODEL_DIR__", shlex.quote(model_dir)) \
        .replace("__REPO__", shlex.quote(model)).replace("__GPUS__", ",".join(map(str, gpus))).replace("__ARGS__", args)
    d = f"{srv['base']}/deploy/{did}"
    remote_put(srv, f"{d}/run.sh", script, "700")
    if engine == "vllm":
        with open(os.path.join(HERE, "hf_fetch.py")) as f:
            remote_put(srv, f"{srv['base']}/bin/hf_fetch.py", f.read(), "700")
    token = read_file(HF_TOKEN_FILE)
    remote_put(srv, f"{d}/env", f"export HF_TOKEN={shlex.quote(token)}" if token else "", "600")
    rec = {"id": did, "server": srv["name"], "engine": engine, "model": model, "rport": rport, "lport": lport,
           "gpus": gpus, "dir": model_dir, "created": time.time(), "want": "running"}
    save_remote_deps([x for x in remote_deps() if x["id"] != did] + [rec])
    remote_start(rec)
    return rec


def remote_dir(rec):
    return f"{server_by_name(rec['server'])['base']}/deploy/{rec['id']}"


def remote_start(rec):
    srv = server_by_name(rec["server"])
    d = shlex.quote(remote_dir(rec))
    code, out, err = remote_run(srv, f"cd {d} && rm -f status.json && (setsid nohup bash run.sh > /dev/null 2>&1 < /dev/null & echo $! > pid)",
                                timeout=30)
    if code != 0:
        raise RuntimeError(err or "failed to start")


def remote_stop(rec):
    srv = server_by_name(rec["server"])
    d = shlex.quote(remote_dir(rec))
    remote_run(srv, f"p=$(cat {d}/pid 2>/dev/null) && kill -- -$p 2>/dev/null; sleep 1; kill -9 -- -$p 2>/dev/null; true", timeout=30)
    subprocess.run(["systemctl", "--user", "stop", f"spark-fwd-{rec['id']}"], env={**os.environ, **USER_ENV},
                   capture_output=True)


def remote_action(body):
    lst = remote_deps()
    rec = next((x for x in lst if x["id"] == body.get("id")), None)
    if not rec:
        raise RuntimeError("unknown deployment")
    act = body.get("action")
    if act == "stop":
        rec["want"] = "stopped"
        remote_stop(rec)
    elif act == "start":
        rec["want"] = "running"
        remote_start(rec)
    elif act == "remove":
        remote_stop(rec)
        lst = [x for x in lst if x["id"] != rec["id"]]
        remote_live.pop(rec["id"], None)
    else:
        raise RuntimeError("unknown action")
    save_remote_deps([x if x["id"] != rec["id"] else rec for x in lst])
    return {"ok": True}


def remote_logs(did):
    rec = next((x for x in remote_deps() if x["id"] == did), None)
    if not rec:
        raise RuntimeError("unknown deployment")
    d = shlex.quote(remote_dir(rec))
    code, out, err = remote_run(server_by_name(rec["server"]),
                                f"tail -n 200 {d}/log 2>/dev/null; [ -f {d}/pull.log ] && tail -c 2000 {d}/pull.log | tr '\\r' '\\n' | tail -n 5",
                                timeout=30)
    return re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", out)


def _fwd_alive(did):
    return subprocess.run(["systemctl", "--user", "is-active", f"spark-fwd-{did}"], capture_output=True, text=True,
                          env={**os.environ, **USER_ENV}).stdout.strip() in ("active", "activating")


def ensure_forward(rec, srv):
    if _fwd_alive(rec["id"]):
        return
    subprocess.run(["systemd-run", "--user", "--unit", f"spark-fwd-{rec['id']}", "--collect", "-q",
                    "-p", "Restart=always", "-p", "RestartSec=5",
                    "ssh", "-F", SSH_CFG, "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
                    "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ServerAliveInterval=15",
                    "-L", f"127.0.0.1:{rec['lport']}:127.0.0.1:{rec['rport']}", ssh_alias(srv)],
                   env={**os.environ, **USER_ENV}, capture_output=True, timeout=30)


def _local_ready(rec):
    path = "/v1/models" if rec["engine"] == "vllm" else "/api/ps"
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{rec['lport']}{path}", timeout=2) as r:
            data = json.load(r)
        if rec["engine"] == "ollama":
            return any(m.get("name", "").split(":")[0] == rec["model"].split(":")[0] for m in data.get("models", []))
        return True
    except Exception:
        return False


def poll_remote_deps(srv):
    """探测这台服务器上的所有部署：进程是否在、当前步骤、下载进度；在跑的确保端口转发。"""
    recs = [r for r in remote_deps() if r["server"] == srv["name"]]
    if not recs:
        return
    parts = []
    for r in recs:
        d = shlex.quote(f"{srv['base']}/deploy/{r['id']}")
        parts.append(f"echo '##DEP {r['id']}'; p=$(cat {d}/pid 2>/dev/null); "
                     f"if [ -n \"$p\" ] && kill -0 \"$p\" 2>/dev/null; then echo alive; else echo dead; fi; "
                     f"(cat {d}/status.json 2>/dev/null || echo '{{}}') | tr -d '\\n'; echo; "
                     f"(cat {d}/dl/state.json 2>/dev/null || echo '{{}}') | tr -d '\\n'; echo; "
                     f"tail -c 600 {d}/pull.log 2>/dev/null | tr '\\r' '\\n' | grep -v '^\\s*$' | tail -n 1; echo")
    code, out, err = remote_run(srv, "\n".join(parts), timeout=30)
    if code != 0:
        return
    for chunk in out.split("##DEP ")[1:]:
        lines = chunk.split("\n")
        did, alive = lines[0].strip(), lines[1].strip() == "alive"
        rec = next((r for r in recs if r["id"] == did), None)
        if not rec:
            continue
        def j(x):
            try:
                return json.loads(x)
            except ValueError:
                return {}
        status, dl = j(lines[2]), j(lines[3])
        pull = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", lines[4] if len(lines) > 4 else "").strip()
        if alive and rec.get("want") == "running" and status.get("step") in ("starting", "loading", "serving", "downloading"):
            ensure_forward(rec, srv)
        remote_live[did] = {"alive": alive, "step": status.get("step"), "detail": status.get("detail") or pull,
                            "dl": {k: dl.get(k) for k in ("completed", "total", "status", "last_error")} if dl else None,
                            "updated": time.time()}


def remote_suggest(server, engine):
    """部署对话框的默认值：该服务器上没被占用的远程端口、本机空闲端口、可用 GPU。"""
    srv = server_by_name(server)
    used_r = {d["rport"] for d in remote_deps() if d["server"] == server}
    used_l = {d["lport"] for d in remote_deps()}
    rport = next(p for p in range(8000 if engine == "vllm" else 11434, 65000) if p not in used_r)
    start_l = rport if engine == "vllm" else 21434  # 本机 11434 已被本地 Ollama 占用
    lport = next(p for p in range(start_l, 65000) if p not in used_l and not port_open(p))
    st = remote_state.get(server, {})
    return {"rport": rport, "lport": lport, "base": srv["base"], "gpus": st.get("gpus") or [],
            "arch": (st.get("info") or {}).get("arch"), "online": st.get("online")}


def remote_deployments_view():
    out = []
    for r in remote_deps():
        live = remote_live.get(r["id"], {})
        fwd = _fwd_alive(r["id"])
        ready = bool(fwd and live.get("alive") and _local_ready(r))
        if r.get("want") == "stopped":
            state = "stopped"
        elif ready:
            state = "ready"
        elif live.get("step") == "failed" or (live and not live.get("alive")):
            state = "failed"
        else:
            state = live.get("step") or "pending"
        out.append({**r, "state": state, "ready": ready, "forward": fwd, "detail": live.get("detail"), "dl": live.get("dl")})
    return out


# ---------- 模型路由器：把所有运行中的 LLM 服务汇总成一个 OpenAI 兼容入口 ----------
# Open WebUI / 其他客户端只需连 http://127.0.0.1:11020/v1：/v1/models 返回所有可用模型，
# 请求按 model 字段转发到对应端口（本机 vLLM / TensorFold，远程部署经转发后的本机端口）。
# 本机 Ollama 不在其中（Open WebUI 有原生 Ollama 连接）。

ROUTER_PORT = 11020
_routes = {"time": 0, "map": {}}  # 对外模型名 -> (后端 base url, 后端模型名, 来源)


def router_routes():
    if time.time() - _routes["time"] < 5:
        return _routes["map"]
    found = []
    try:
        for d in vllm_deployments():
            if d["state"] == "running" and d["ready"] and d["ports"]:
                found.append((f"http://127.0.0.1:{d['ports'][0]}", "spark", d["engine"]))
    except Exception:
        pass
    for r in remote_deployments_view():
        if r["ready"]:
            found.append((f"http://127.0.0.1:{r['lport']}", r["server"], r["engine"]))
    routes = {}
    for base, where, engine in found:
        for m in _openai_models(int(base.rsplit(":", 1)[1])):
            name = m["id"] if where == "spark" else f"{m['id']} @ {where}"
            if name in routes:
                name = f"{m['id']} @ {where}:{base.rsplit(':', 1)[1]}"
            routes[name] = (base, m["id"], f"{engine} @ {where}")
    _routes.update(time=time.time(), map=routes)
    return routes


# ---------- 视频输入：TensorFold 的原生 CUDA 引擎（至 v1.2.10）对 Flash Next 只收图片，video_url 会被 400 拒绝 ----------
# 路由器把 video_url 部分在本机用 ffmpeg 抽帧，展开成 Qwen-VL 视频的同一写法：每帧前写 "<t seconds>"，帧作为图片。
# 只接受 data: URL（不替客户端去抓远程地址，分享链接也走这里）。请求可带 video_fps / video_max_frames 覆盖默认值。
VIDEO_FPS, VIDEO_MAX_FRAMES, VIDEO_MAX_BYTES, VIDEO_MAX_IMAGES, VIDEO_EDGE = 2.0, 32, 512 << 20, 50, 896


class VideoError(Exception):
    pass


def _video_url(part):
    if not isinstance(part, dict):
        return None
    t = part.get("type")
    if t in ("video_url", "input_video"):
        v = part.get("video_url") or part.get("input_video") or {}
        return v.get("url") if isinstance(v, dict) else v
    if t == "video":
        v = part.get("video")
        return v.get("url") if isinstance(v, dict) else v
    return None


def _video_frames(url, fps, max_frames):
    if not isinstance(url, str) or not url.startswith("data:") or "," not in url:
        raise VideoError("video_url must be a data: URL (data:video/mp4;base64,...); remote video URLs are not fetched")
    head, data = url.split(",", 1)
    try:
        raw = base64.b64decode(data, validate=False) if ";base64" in head else urllib.parse.unquote_to_bytes(data)
    except Exception:
        raise VideoError("video_url: bad base64")
    if not raw or len(raw) > VIDEO_MAX_BYTES:
        raise VideoError(f"video is empty or larger than {VIDEO_MAX_BYTES >> 20} MiB")
    with tempfile.TemporaryDirectory(prefix="spark-video-") as d:
        src = os.path.join(d, "in")
        with open(src, "wb") as f:
            f.write(raw)
        p = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "format=duration:stream=duration",
                            "-of", "json", src], capture_output=True, text=True, timeout=60)
        try:
            info = json.loads(p.stdout or "{}")
            dur = float((info.get("streams") or [{}])[0].get("duration") or (info.get("format") or {}).get("duration") or 0)
        except (ValueError, TypeError):
            dur = 0
        if p.returncode != 0 or not (info.get("streams") or []):
            raise VideoError("video could not be decoded (no video stream)")
        n = max(1, min(max_frames, int(dur * fps) if dur > 0 else max_frames))
        rate = n / dur if dur > 0 else fps  # 太长的视频改为在全片上均匀取 max_frames 帧
        e = VIDEO_EDGE
        vf = f"fps={rate:.6f},scale='if(gte(iw,ih),min({e},iw),-2)':'if(gte(iw,ih),-2,min({e},ih))'"
        r = subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", src, "-an", "-vf", vf, "-frames:v", str(n),
                            "-q:v", "3", os.path.join(d, "f%04d.jpg")], capture_output=True, text=True, timeout=600)
        files = sorted(x for x in os.listdir(d) if x.endswith(".jpg"))
        if r.returncode != 0 or not files:
            raise VideoError("video could not be decoded: " + (r.stderr.strip().splitlines() or ["no frames"])[-1][:200])
        out = []
        for i, name in enumerate(files):
            with open(os.path.join(d, name), "rb") as f:
                out.append(((i + 0.5) / rate, base64.b64encode(f.read()).decode()))
        return dur, out


def expand_videos(body):
    """把消息里的视频部分展开成带时间戳的帧图片；返回展开的视频个数。"""
    msgs = body.get("messages")
    if not isinstance(msgs, list):
        return 0
    fps = float(body.pop("video_fps", None) or VIDEO_FPS)
    max_frames = int(body.pop("video_max_frames", None) or VIDEO_MAX_FRAMES)
    parts = [(m, i, p) for m in msgs if isinstance(m, dict) and isinstance(m.get("content"), list) for i, p in enumerate(m["content"])]
    videos = [x for x in parts if _video_url(x[2]) is not None]
    if not videos:
        return 0
    images = sum(1 for _, _, p in parts if isinstance(p, dict) and p.get("type") in ("image_url", "input_image", "image"))
    per = max(1, min(max_frames, (VIDEO_MAX_IMAGES - images) // len(videos)))
    if images + len(videos) > VIDEO_MAX_IMAGES:
        raise VideoError(f"too many images and videos in one request (at most {VIDEO_MAX_IMAGES} pictures after frame sampling)")
    repl = {}
    for m, i, p in videos:
        dur, frames = _video_frames(_video_url(p), max(0.05, min(fps, 8.0)), per)
        new = [{"type": "text", "text": f"<video: {dur:.1f} seconds, {len(frames)} frames>"}]
        for t, b64 in frames:
            new.append({"type": "text", "text": f"<{t:.1f} seconds>"})
            new.append({"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + b64}})
        repl[(id(m), i)] = new
    for m in msgs:
        if isinstance(m, dict) and isinstance(m.get("content"), list):
            c = []
            for i, p in enumerate(m["content"]):
                c.extend(repl.get((id(m), i), [p]))
            m["content"] = c
    return len(videos)


# vLLM 没开 --enable-auto-tool-choice / --tool-call-parser 时，带 tools 的请求会被 400 拒绝
AUTO_TOOL_ERR = b'tool choice requires --enable-auto-tool-choice and --tool-call-parser'  # 不含引号：JSON 里是 \"auto\"
TOOL_KEYS = ("tools", "tool_choice", "parallel_tool_calls")
_router_logged = {}


def _router_log(msg):
    """同一条提示每 10 分钟最多记一次（journalctl -u spark-dashboard 可见）。"""
    if time.time() - _router_logged.get(msg, 0) > 600:
        _router_logged[msg] = time.time()
        print(f"router: {msg}", file=sys.stderr, flush=True)


class RouterHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"  # 流式响应直接写到连接关闭

    def log_message(self, *a):
        pass

    def _send_json(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/") in ("/v1/models", "/models"):
            self._send_json({"object": "list", "data": [
                {"id": name, "object": "model", "created": 0, "owned_by": src}
                for name, (_, _, src) in sorted(router_routes().items())]})
        else:
            self._send_json({"error": {"message": "not found"}}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            return self._send_json({"error": {"message": "invalid JSON"}}, 400)
        routes = router_routes()
        target = routes.get(body.get("model"))
        if not target:
            _routes["time"] = 0  # 可能刚部署：刷新一次再找
            target = router_routes().get(body.get("model"))
        if not target:
            return self._send_json({"error": {"message": f"model {body.get('model')!r} is not running"}}, 404)
        base, real_id, src = target
        body["model"] = real_id
        if src.startswith("tensorfold"):
            try:
                expand_videos(body)
            except VideoError as e:
                return self._send_json({"error": {"message": str(e), "type": "invalid_request_error"}}, 400)
            except (subprocess.TimeoutExpired, OSError) as e:
                return self._send_json({"error": {"message": f"video decoding failed: {e}"}}, 400)
        host, port = base.split("//")[1].split(":")
        path = self.path if self.path.startswith("/v1/") else "/v1" + self.path
        conn = None
        try:
            conn, resp = self._backend(host, port, path, body)
            if resp.status == 400 and any(k in body for k in TOOL_KEYS):
                data = resp.read()
                if AUTO_TOOL_ERR in data:
                    # 后端没开工具调用（手动起的容器 / 旧部署）：去掉工具再请求一次，至少能正常聊天
                    conn.close()
                    _router_log(f"{body.get('model')} @ {base} was started without tool calling "
                                f"(--enable-auto-tool-choice --tool-call-parser); retried without tools")
                    conn, resp = self._backend(host, port, path, {k: v for k, v in body.items() if k not in TOOL_KEYS})
                else:
                    return self._relay_bytes(resp, data)
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() in ("content-type", "cache-control"):
                    self.send_header(k, v)
            self.end_headers()
            while chunk := resp.read1(65536):  # 边收边转发（SSE 流式输出）
                self.wfile.write(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:
            try:
                self._send_json({"error": {"message": f"backend error: {e}"}}, 502)
            except Exception:
                pass
        finally:
            if conn:
                conn.close()

    def _backend(self, host, port, path, body):
        conn = http.client.HTTPConnection(host, int(port), timeout=3600)
        conn.request("POST", path, body=json.dumps(body).encode(),
                     headers={"Content-Type": "application/json",
                              "Authorization": self.headers.get("Authorization", "Bearer none")})
        return conn, conn.getresponse()

    def _relay_bytes(self, resp, data):
        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() in ("content-type", "cache-control"):
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


# ---------- 系统 ----------

SCREEN_FLAG = os.path.join(CONF, "screen_off")


def screen_state():
    bl = (glob.glob("/sys/class/backlight/*") or [None])[0]
    lit = None
    if bl:
        lit = read_file(os.path.join(bl, "brightness"), "0") != "0" and read_file(os.path.join(bl, "bl_power"), "0") == "0"
    return {"off": os.path.exists(SCREEN_FLAG), "lit": lit, "service": run("systemctl", "is-active", "lid-backlight").strip() == "active"}


# ---------- 分享链接：Gradio 公网隧道（share_tunnel.py）→ 分享网关（share_gateway.py，用户服务 spark-share）----------
# 每个链接：权限（view 必选 + chat / manage / full）、有效期（最长 7 天）、可选密码（PBKDF2 加盐哈希），可随时作废。
# 网关逐个请求检查权限；经网关来的请求带 X-Spark-Share 头，不能访问这里的管理接口。

SHARES_FILE = os.path.join(CONF, "shares.json")
SHARE_STATE = os.path.join(HOME, ".local/share/spark/shares")
SHARE_PY = os.path.join(HOME, ".local/share/spark/share-venv/bin/python")
SHARE_PERMS = ("view", "chat", "manage", "full")
SHARE_SERVICES = ("webui", "opencode")  # 完全控制链接的附加隧道（这两个不支持子路径）
share_lock = threading.Lock()


def shares():
    return _read_json(SHARES_FILE, [])


def save_shares(lst):
    os.makedirs(CONF, exist_ok=True)
    tmp = SHARES_FILE + ".tmp"
    with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(lst, f)
    os.replace(tmp, SHARES_FILE)


def _share_unit(lid, svc=None):
    return f"spark-share-{lid}" + (f"-{svc}" if svc else "")


def _share_url_file(lid, svc=None):
    return os.path.join(SHARE_STATE, f"{lid}.{svc}.url" if svc else f"{lid}.url")


def share_tunnel_active(lid, svc=None):
    return subprocess.run(["systemctl", "--user", "is-active", _share_unit(lid, svc)], capture_output=True, text=True,
                          env={**os.environ, **USER_ENV}).stdout.strip() in ("active", "activating")


def share_start_tunnel(lid, svc=None):
    if share_tunnel_active(lid, svc):
        return
    try:
        os.remove(_share_url_file(lid, svc))
    except OSError:
        pass
    subprocess.run(["systemd-run", "--user", "--unit", _share_unit(lid, svc), "--collect", "-q",
                    "-p", "Restart=on-failure", "-p", "RestartSec=15",
                    SHARE_PY, os.path.join(HERE, "share_tunnel.py"), lid, *([svc] if svc else [])],
                   env={**os.environ, **USER_ENV}, capture_output=True, timeout=30)


def share_stop_tunnel(lid, svc="all"):
    for s in ((None, *SHARE_SERVICES) if svc == "all" else (svc,)):
        if share_tunnel_active(lid, s):
            subprocess.run(["systemctl", "--user", "stop", _share_unit(lid, s)], env={**os.environ, **USER_ENV},
                           capture_output=True, timeout=30)
        try:
            os.remove(_share_url_file(lid, s))
        except OSError:
            pass


def share_sync_services(rec):
    """完全控制的链接给 Open WebUI / opencode 各开一条隧道；没有完全控制就关掉。"""
    for s in SHARE_SERVICES:
        if "full" in rec.get("perms", []):
            share_start_tunnel(rec["id"], s)
        elif share_tunnel_active(rec["id"], s) or os.path.exists(_share_url_file(rec["id"], s)):
            share_stop_tunnel(rec["id"], s)


def share_view():
    now, out = time.time(), []
    for x in shares():
        url = read_file(os.path.join(SHARE_STATE, f"{x['id']}.url")).strip()
        stats = _read_json(os.path.join(SHARE_STATE, f"{x['id']}.stats"), {})
        status = "revoked" if x.get("revoked") else "expired" if now > x["expires"] else "active" if url and share_tunnel_active(x["id"]) else "starting"
        out.append({"id": x["id"], "name": x.get("name"), "created": x["created"], "expires": x["expires"], "perms": x["perms"],
                    "password": bool(x.get("pw")), "status": status, "url": url if status == "active" else None,
                    "visits": stats.get("visits", 0), "last": stats.get("last"), "ips": stats.get("ips", [])[-5:]})
    return sorted(out, key=lambda x: -x["created"])


def share_create(body):
    if not os.path.exists(SHARE_PY):
        raise RuntimeError("Gradio is not installed: python3 -m venv ~/.local/share/spark/share-venv && "
                           "~/.local/share/spark/share-venv/bin/pip install gradio")
    hours = float(body.get("hours") or 24)
    if not 0.25 <= hours <= 168:
        raise RuntimeError("the link can be valid for 15 minutes to 7 days")
    perms = sorted({"view", *[p for p in body.get("perms") or [] if p in SHARE_PERMS]}, key=SHARE_PERMS.index)
    name = re.sub(r"[\x00-\x1f<>]", "", (body.get("name") or "").strip())[:60]
    pw = body.get("password") or ""
    rec = {"id": secrets.token_hex(6), "name": name, "created": time.time(), "expires": time.time() + hours * 3600,
           "perms": perms, "pw": None, "revoked": False}
    if pw:
        rec["pw"] = _share_pw(pw)
    with share_lock:
        save_shares(shares() + [rec])
    ensure_share_gateway()
    share_start_tunnel(rec["id"])
    threading.Thread(target=share_sync_services, args=(rec,), daemon=True).start()
    for _ in range(40):  # 等隧道拿到公网地址
        if read_file(os.path.join(SHARE_STATE, f"{rec['id']}.url")).strip():
            break
        time.sleep(0.5)
    return next(x for x in share_view() if x["id"] == rec["id"])


def _share_pw(pw):
    if not 4 <= len(pw) <= 128:
        raise RuntimeError("password must be 4-128 characters")
    salt = secrets.token_bytes(16)
    return {"salt": salt.hex(), "iter": 200000, "hash": hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 200000).hex()}


def share_update(body):
    """修改有效链接：权限、剩余有效期（从现在起，最长 7 天）、密码（保持 / 设置新密码 / 去掉）、名称。
    网关每个请求都读最新配置，改完立即生效，地址不变；改密码会让已登录的访问者重新输入。"""
    with share_lock:
        lst = shares()
        rec = next((x for x in lst if x["id"] == body.get("id")), None)
        if not rec or rec.get("revoked") or time.time() > rec["expires"]:
            raise RuntimeError("this link is no longer active")
        if body.get("perms") is not None:
            rec["perms"] = sorted({"view", *[p for p in body["perms"] if p in SHARE_PERMS]}, key=SHARE_PERMS.index)
        if body.get("hours") is not None:
            hours = float(body["hours"])
            if not 0.25 <= hours <= 168:
                raise RuntimeError("the link can be valid for 15 minutes to 7 days")
            rec["expires"] = time.time() + hours * 3600
        mode = body.get("password_mode") or "keep"
        if mode == "set":
            rec["pw"] = _share_pw(body.get("password") or "")
        elif mode == "clear":
            rec["pw"] = None
        if body.get("name") is not None:
            rec["name"] = re.sub(r"[\x00-\x1f<>]", "", body["name"].strip())[:60]
        save_shares(lst)
    threading.Thread(target=share_sync_services, args=(dict(rec),), daemon=True).start()
    return next(x for x in share_view() if x["id"] == rec["id"])


def share_revoke(lid, remove=False):
    with share_lock:
        lst = shares()
        rec = next((x for x in lst if x["id"] == lid), None)
        if not rec:
            raise RuntimeError("unknown link")
        rec["revoked"] = True
        if remove:
            lst = [x for x in lst if x["id"] != lid]
        save_shares(lst)
    share_stop_tunnel(lid)
    if remove:
        try:
            os.remove(os.path.join(SHARE_STATE, f"{lid}.stats"))
        except OSError:
            pass
    return share_view()


def ensure_share_gateway():
    subprocess.run(["systemctl", "--user", "start", "spark-share"], env={**os.environ, **USER_ENV}, capture_output=True, timeout=30)


def share_loop():
    """到期就关隧道；有效链接的隧道不在（如重启后）就重新建立（地址会变）。"""
    while True:
        clean_local_uploads()  # 顺便清理超过 24 小时的上传文件
        try:
            now = time.time()
            for x in shares():
                live = not x.get("revoked") and now < x["expires"]
                if live:
                    ensure_share_gateway()
                    share_start_tunnel(x["id"])
                    share_sync_services(x)
                elif share_tunnel_active(x["id"]) or any(share_tunnel_active(x["id"], s) for s in SHARE_SERVICES):
                    share_stop_tunnel(x["id"])
        except Exception:
            pass
        time.sleep(30)


PL1_OFF_FLAG = os.path.join(CONF, "pl1_boost_off")


def boost_state():
    """GPU 性能保持（spark-pl1d，root 服务）：读它写的状态文件；用户目录下的开关文件控制启停。"""
    try:
        with open("/run/spark-pl1.json") as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    fresh = bool(st) and time.time() - st.get("time", 0) < 30
    return {"service": fresh, "on": not os.path.exists(PL1_OFF_FLAG), "pl1_w": st.get("pl1_w"), "soc_c": st.get("soc_c"),
            "resets": st.get("resets"), "action": st.get("action"), "error": st.get("error")}


def desktop_state():
    return {"active": run("systemctl", "is-active", "display-manager").strip() == "active",
            "default": run("systemctl", "get-default").strip(),
            "control": os.path.exists(SPARK_CTL) and subprocess.run(
                ["sudo", "-n", "-l", SPARK_CTL], capture_output=True).returncode == 0}


def network():
    links = []
    for a in json.loads(run("ip", "-j", "addr") or "[]"):
        if a["ifname"] == "lo" or a["ifname"].startswith(("veth", "br-")):
            continue
        v4 = [f'{x["local"]}/{x["prefixlen"]}' for x in a.get("addr_info", []) if x["family"] == "inet"]
        v6 = [x["local"] for x in a.get("addr_info", []) if x["family"] == "inet6" and x.get("scope") == "global"]
        links.append({"name": a["ifname"], "up": a.get("operstate") == "UP", "mac": a.get("address"),
                      "ipv4": v4, "ipv6": v6})
    route = (json.loads(run("ip", "-j", "route", "show", "default") or "[]") or [{}])[0]
    wifi = None
    for line in run("nmcli", "-t", "-f", "ACTIVE,SSID,SIGNAL,FREQ,SECURITY", "dev", "wifi").splitlines():
        parts = re.split(r"(?<!\\):", line)
        if parts[0] == "yes":
            wifi = {"ssid": parts[1].replace("\\:", ":"), "signal": int(parts[2] or 0),
                    "freq": parts[3], "security": parts[4]}
            break
    if wifi and route.get("dev"):
        link = run("iw", "dev", route["dev"], "link")
        m = re.search(r"signal:\s*(-?\d+)", link)
        r = re.search(r"rx bitrate:\s*([\d.]+ \S+)", link)
        wifi.update(dbm=int(m.group(1)) if m else None, rate=r.group(1) if r else None)
    dns = []
    if route.get("dev"):
        dns = re.findall(r"IP4\.DNS\[\d+\]:(\S+)", run("nmcli", "-t", "-f", "IP4.DNS", "dev", "show", route["dev"]))
    return {"links": links, "gateway": route.get("gateway"), "dev": route.get("dev"), "wifi": wifi, "dns": dns}


def port_open(port):
    with socket.socket() as s:
        s.settimeout(1)
        return s.connect_ex(("127.0.0.1", port)) == 0


def internet_check():
    t = time.time()
    try:
        with socket.create_connection(("1.1.1.1", 443), timeout=3):
            return {"ok": True, "latency": round((time.time() - t) * 1000)}
    except OSError:
        return {"ok": False, "latency": None}


def proc_owner(pid):
    """进程属主，以及它是否在某个 Docker 容器里（容器内进程以 root 运行，要通过停止容器来结束）。"""
    out = {"user": None, "container": None}
    try:
        with open(f"/proc/{pid}/status") as f:
            uid = int(next(l for l in f if l.startswith("Uid:")).split()[1])
        out["user"] = pwd.getpwuid(uid).pw_name
        out["own"] = uid == os.getuid()
        with open(f"/proc/{pid}/cgroup") as f:
            m = re.search(r"docker[-/]([0-9a-f]{64})", f.read())
        if m:
            out["container"] = m.group(1)[:12]
    except (OSError, StopIteration, KeyError, ValueError):
        pass
    return out


def ollama_force_stop(pid):
    """Ollama 的模型进程属于 ollama 用户：先用 API 卸载所有模型；卸不掉（比如卡在加载中）就重启 Ollama 服务。"""
    for m in (try_ollama("/api/ps") or {}).get("models", []):
        try:
            ollama("/api/generate", {"model": m["name"], "keep_alive": 0}, timeout=30)
        except Exception:
            pass
    for _ in range(10):
        if not os.path.exists(f"/proc/{pid}"):
            return {"ok": True, "how": "unloaded"}
        time.sleep(0.5)
    if not desktop_state()["control"]:
        raise RuntimeError("NO_CONTROL")
    subprocess.run(["sudo", "-n", SPARK_CTL, "restart-ollama"], capture_output=True, timeout=60)
    return {"ok": True, "how": "restarted"}


def gpu_kill(pid):
    """只允许结束当前在用 GPU 的进程：自己的计算进程发 SIGTERM（5 秒后仍在则 SIGKILL）；容器内进程停止容器。"""
    app = next((a for a in ((sampler.data.get("gpu") or {}).get("apps") or []) if a["pid"] == str(pid)), None)
    if not app:
        raise RuntimeError("not a current GPU process")
    if app.get("container"):
        docker("POST", f"/containers/{app['container']}/stop?t=30", timeout=60)
        return {"ok": True, "stopped_container": app["container"]}
    if app.get("user") == "ollama":
        return ollama_force_stop(pid)
    if not app.get("own") or "C" not in (app.get("type") or ""):
        raise RuntimeError("only your own compute processes can be ended here")
    pid = int(pid)
    # 属于 Restart=always 的 systemd 用户服务时，直接杀进程会被立刻拉起，改为停止整个服务
    try:
        m = re.search(r"/user@\d+\.service/(?:[^/]+\.slice/)*([^/]+\.service)$", open(f"/proc/{pid}/cgroup").read().strip())
    except OSError:
        m = None
    if m:
        unit = m.group(1)
        r = subprocess.run(["systemctl", "--user", "stop", unit], env={**os.environ, **USER_ENV},
                           capture_output=True, text=True, timeout=60)
        if r.returncode:
            raise RuntimeError(r.stderr.strip() or f"failed to stop {unit}")
        return {"ok": True, "stopped_service": unit}
    os.kill(pid, signal.SIGTERM)

    def force():
        time.sleep(5)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    threading.Thread(target=force, daemon=True).start()
    return {"ok": True}


class Sampler:
    """后台每秒采样一次，请求直接读缓存。"""

    def __init__(self):
        self.data, self.slow, self.updates, self.internet = {}, {}, None, None
        self._cpu = self._net = self._disk = None
        for fn in (self._loop, self._slow_loop, self._updates_loop, self._internet_loop):
            threading.Thread(target=fn, daemon=True).start()

    def _cpu_pct(self):
        with open("/proc/stat") as f:
            rows = [l.split() for l in f if l.startswith("cpu")]
        cur = [(int(r[4]) + int(r[5]), sum(map(int, r[1:9]))) for r in rows]
        prev, self._cpu = self._cpu, cur
        if not prev:
            return 0, []
        pct = [100 * (1 - (i - pi) / max(t - pt, 1)) for (i, t), (pi, pt) in zip(cur, prev)]
        return pct[0], pct[1:]

    def _rate(self, attr, rx, tx):
        now, prev = time.time(), getattr(self, attr)
        setattr(self, attr, (now, rx, tx))
        if not prev:
            return 0, 0
        dt = now - prev[0]
        return max(rx - prev[1], 0) / dt, max(tx - prev[2], 0) / dt

    def _net_rate(self):
        rx = tx = 0
        with open("/proc/net/dev") as f:
            for line in list(f)[2:]:
                name, vals = line.split(":", 1)
                if name.strip() == "lo" or name.strip().startswith(("docker", "veth", "br-")):
                    continue
                v = vals.split()
                rx, tx = rx + int(v[0]), tx + int(v[8])
        return self._rate("_net", rx, tx)

    def _disk_rate(self):
        rd = wr = 0
        with open("/proc/diskstats") as f:
            for line in f:
                v = line.split()
                if re.fullmatch(r"nvme\d+n\d+|sd[a-z]+|vd[a-z]+|mmcblk\d+", v[2]):
                    rd, wr = rd + int(v[5]) * 512, wr + int(v[9]) * 512
        return self._rate("_disk", rd, wr)

    def _gpu(self):
        out = run("nvidia-smi", "--query-gpu=name,utilization.gpu,temperature.gpu,power.draw,"
                  "clocks.gr,clocks.max.gr,driver_version", "--format=csv,noheader,nounits")
        if not out.strip():
            return None
        name, util, temp, power, clk, clkmax, drv = [x.strip() for x in out.splitlines()[0].split(",")]
        apps = []
        try:
            root = ET.fromstring(run("nvidia-smi", "-q", "-x"))
            for p in root.iter("process_info"):
                mem = (p.findtext("used_memory") or "").split()
                pid = p.findtext("pid")
                apps.append({"pid": pid, "type": p.findtext("type"),
                             "name": os.path.basename(p.findtext("process_name") or ""),
                             "mem_mib": num(mem[0]) if mem else None, **proc_owner(pid)})
        except ET.ParseError:
            pass
        return {"name": name, "util": num(util), "temp": num(temp), "power": num(power),
                "clock": num(clk), "clock_max": num(clkmax), "driver": drv, "apps": apps}

    def _mem(self):
        info = {}
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":")
                info[k] = int(v.split()[0]) * 1024
        return {"total": info["MemTotal"], "used": info["MemTotal"] - info["MemAvailable"],
                "cached": info.get("Cached", 0), "swap_total": info["SwapTotal"],
                "swap_used": info["SwapTotal"] - info["SwapFree"]}

    def _temp(self):
        temps = []
        for z in sorted(os.listdir("/sys/class/thermal")):
            try:
                with open(f"/sys/class/thermal/{z}/temp") as f:
                    temps.append(int(f.read()) / 1000)
            except OSError:
                pass
        return max(temps) if temps else None

    def _loop(self):
        while True:
            cpu, cores = self._cpu_pct()
            rx, tx = self._net_rate()
            rd, wr = self._disk_rate()
            disk = shutil.disk_usage("/")
            self.data = {"time": time.time(), "gpu": self._gpu(), "mem": self._mem(),
                         "cpu": {"util": cpu, "cores": cores, "temp": self._temp(), "load": os.getloadavg(),
                                 "count": os.cpu_count()},
                         "disk": {"total": disk.total, "used": disk.used, "read": rd, "write": wr},
                         "net": {"rx": rx, "tx": tx, "internet": self.internet, **self.slow.get("net", {})},
                         **{k: v for k, v in self.slow.items() if k != "net"}, "updates": self.updates}
            time.sleep(1)

    @staticmethod
    def _http_ok(url):
        try:
            with urllib.request.urlopen(url, timeout=2):
                return True
        except Exception:
            return False

    def _slow_loop(self):
        while True:
            ps = try_ollama("/api/ps") or {}
            tags = try_ollama("/api/tags")
            try:
                ctrs, docker_ok = containers(), True
            except Exception:
                ctrs, docker_ok = [], False
            try:
                net = network()
            except Exception:
                net = {}
            self.slow = {
                "services": [
                    {"name": "Ollama", "ok": tags is not None, "tab": "models"},
                    {"name": "Docker", "ok": docker_ok, "tab": "docker"},
                    {"name": "Open WebUI", "ok": self._http_ok("http://127.0.0.1:8080/health"), "open": "webui"},
                    {"name": "JupyterLab", "ok": self._http_ok("http://127.0.0.1:11001/jupyter/api"), "open": "jupyter"},
                    {"name": "VS Code", "ok": port_open(11002), "open": "code"},
                    {"name": "opencode", "ok": port_open(OPENCODE_PORT), "open": "opencode"},
                ],
                "containers": [{k: v for k, v in c.items() if k != "labels"} for c in ctrs],
                "models_loaded": [{"name": m["name"], "size": m.get("size_vram") or m.get("size")}
                                  for m in ps.get("models", [])],
                "vllm": [{"name": c["name"], "model": c["labels"].get("spark.model"),
                          "engine": c["labels"].get("spark.engine") or "vllm",
                          "ports": [model_port(c)] if model_port(c) else []}
                         for c in ctrs if is_model_container(c) and c["state"] == "running"],
                "desktop": desktop_state(),
                "screen": screen_state(),
                "boost": boost_state(),
                "tailscale": ts_brief(),
                "net": net,
                "hostname": os.uname().nodename,
                "uptime": float(open("/proc/uptime").read().split()[0]),
            }
            prune_jobs()
            try:
                reconcile_jobs()
            except Exception:
                pass
            self._oc_tick = getattr(self, "_oc_tick", 0) + 1
            if self._oc_tick % 5 == 1:
                try:
                    opencode_sync()
                except Exception:
                    pass
            time.sleep(3)

    def _updates_loop(self):
        while True:
            self.updates = len(run("checkupdates", timeout=120).splitlines())
            time.sleep(1800)

    def _internet_loop(self):
        while True:
            self.internet = internet_check()
            time.sleep(15)


sampler = None  # 作为服务运行时才启动后台采样 / 轮询（import 本文件做测试时不产生副作用）


# ---------- HTTP ----------

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _json(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _stream_start(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

    def _stream_line(self, obj):
        self.wfile.write((json.dumps(obj) + "\n").encode())
        self.wfile.flush()

    def _host_ok(self):
        if ALLOWED_HOST.match(self.headers.get("Host", "")):
            return True
        self.send_error(403)
        return False

    def do_GET(self):
        if not self._host_ok():
            return
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        p = url.path
        try:
            if p == "/api/stats":
                self._json(sampler.data)
            elif p == "/api/agents/file":
                agent_file(self, q)  # 分享链接：网关只放行“完全控制”
            elif p == "/api/jobs":
                self._json(list_jobs())
            elif p == "/api/ollama/models":
                tags = ollama("/api/tags").get("models", [])
                loaded = {m["name"]: m for m in ollama("/api/ps").get("models", [])}
                self._json([{"name": m["name"], "size": m["size"], "modified": m["modified_at"],
                             "params": m["details"].get("parameter_size"),
                             "quant": m["details"].get("quantization_level"),
                             "family": m["details"].get("family"),
                             "loaded": m["name"] in loaded,
                             "vram": loaded.get(m["name"], {}).get("size_vram")} for m in tags])
            elif p == "/api/ollama/search":
                query, page = q.get("q", ""), int(q.get("page", "1"))
                self._json(cached(("os", query, page), 600, lambda: ollama_search(query, page)))
            elif p == "/api/ollama/tags":
                name = q["name"]
                self._json(cached(("ot", name), 600, lambda: ollama_tags(name)))
            elif p == "/api/hf/search":
                query, task = q.get("q", ""), q.get("task", "llm")
                self._json(cached(("hf", query, task), 300, lambda: hf_search(query, task)))
            elif p == "/api/share":
                if self.headers.get("X-Spark-Share"):
                    return self._json({"error": "not allowed from a shared link"}, 403)
                self._json(share_view())
            elif p == "/api/agents":
                self._json(agents_view(refresh=q.get("refresh") == "1"))
            elif p == "/api/servers":
                self._json(servers_view())
            elif p == "/api/remote":
                self._json(remote_deployments_view())
            elif p == "/api/remote/suggest":
                self._json(remote_suggest(q["server"], q.get("engine", "vllm")))
            elif p == "/api/remote/logs":
                self._json({"logs": remote_logs(q["id"])})
            elif p == "/api/opencode":
                self._json(opencode_status())
            elif p == "/api/tailscale/status":
                self._json(ts_status())
            elif p == "/api/tailscale/netcheck":
                self._json(cached(("netcheck",), 60, ts_netcheck) if q.get("fresh") != "1" else ts_netcheck())
            elif p == "/api/tf/status":
                self._json(tf_status())
            elif p == "/api/tf/search":
                query = q.get("q", "")
                self._json(cached(("tf", query), 300, lambda: tf_search(query)))
            elif p == "/api/hf/local":
                self._json(hf_local())
            elif p == "/api/hf/token":
                self._json({"set": bool(read_file(HF_TOKEN_FILE))})
            elif p == "/api/vllm/profile":
                self._json(vllm_profile(q["model"]))
            elif p == "/api/vllm/recipe":
                self._json(vllm_recipe_view(_repo_ok(q["model"]), q.get("replace")))
            elif p == "/api/vllm/recommend":
                self._json(vllm_recommend(q["model"]))
            elif p == "/api/vllm/status":
                image, present = vllm_image()
                self._json({"image": image, "present": present, "deployments": vllm_deployments()})
            elif p == "/api/docker/containers":
                self._json([{k: v for k, v in c.items() if k != "labels"} for c in containers()])
            elif p == "/api/docker/images":
                self._json(images())
            elif p == "/api/docker/volumes":
                self._json(volumes())
            elif p == "/api/docker/logs":
                cid, tail = q["id"], int(q.get("tail", "300"))
                data = docker("GET", f"/containers/{quote(cid)}/logs?stdout=1&stderr=1&timestamps=0&tail={tail}",
                              raw=True)
                self._json({"logs": demux_logs(data)})
            elif p == "/open/opencode":
                # 用密码向 opencode 申请一次性配对码，再让浏览器走 /auth/connect/<code>：
                # opencode 会设置 30 天的会话 cookie 并跳到首页，无需手动输入地址和密码
                import base64
                token = read_file(os.path.join(CONF, "opencode_token"))
                req = urllib.request.Request(f"http://127.0.0.1:{OPENCODE_PORT}/api/pair", data=b"{}", method="POST",
                                             headers={"Content-Type": "application/json", "Authorization": "Basic " +
                                                      base64.b64encode(f"opencode:{token}".encode()).decode()})
                with urllib.request.urlopen(req, timeout=10) as r:
                    code = json.load(r)["code"]
                host = self.headers.get("Host", "localhost")
                hostname = host.rsplit(":", 1)[0]
                if hostname.endswith(".ts.net"):  # 通过 tailnet 分享访问：opencode 在 :10000
                    target = f"https://{hostname}:10000"
                else:
                    target = f"http://opencode.localhost:{host.rsplit(':', 1)[1] if ':' in host else '80'}"
                self.send_response(302)
                self.send_header("Location", f"{target}/auth/connect/{quote(code, safe='')}")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
            elif p == "/open/code":
                folder = f"&folder={quote(q['folder'])}" if q.get("folder") else ""
                self.send_response(302)
                self.send_header("Location", f"/code/?tkn={read_file(VSCODE_TOKEN_FILE)}{folder}")
                self.end_headers()
            elif p == "/open/jupyter":
                self.send_response(302)
                self.send_header("Location", f"/jupyter/lab?token={read_file(TOKEN_FILE)}")
                self.end_headers()
            elif p == "/":
                with open(os.path.join(HERE, "index.html"), "rb") as f:
                    body = f.read()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
            else:
                self.send_error(404)
        except Exception as e:
            self._json({"error": str(e)}, 500)

    def do_POST(self):
        # 自定义请求头挡住跨站请求（其他网页无法不经 CORS 预检就带上它）
        if not self._host_ok():
            return
        if self.path.startswith("/api/share") and self.headers.get("X-Spark-Share"):
            return self._json({"error": "not allowed from a shared link"}, 403)
        if self.headers.get("X-Spark") != "1":
            return self.send_error(403)
        length = int(self.headers.get("Content-Length") or 0)
        if urlparse(self.path).path == "/api/agents/upload":  # 原始文件字节，不是 JSON
            try:
                return agent_upload(self, {k: v[0] for k, v in parse_qs(urlparse(self.path).query).items()}, length)
            except Exception as e:
                return self._json({"error": str(e)}, 500)
        body = json.loads(self.rfile.read(length) or b"{}")
        path = urlparse(self.path).path
        try:
            if path == "/api/ollama/pull":
                return self._json(start_download("ollama", body["name"].strip()))
            if path == "/api/hf/download":
                return self._json(start_download("hf", body["repo"].strip()))
            if path == "/api/remote/deploy":
                return self._json(remote_deploy(body))
            if path == "/api/remote/action":
                return self._json(remote_action(body))
            if path == "/api/gpu/kill":
                return self._json(gpu_kill(body["pid"]))
            if path == "/api/servers/kill":
                return self._json(remote_gpu_kill(body["server"], body["pid"]))
            if path == "/api/servers/add":
                return self._json(server_add(body))
            if path == "/api/servers/remove":
                server_remove(body["name"])
                return self._json({"ok": True})
            if path == "/api/agents/action":
                return self._json(agent_action(body))
            if path == "/api/servers/refresh":
                for srv in servers():
                    if not body.get("name") or srv["name"] == body["name"]:
                        poll_server(srv)
                return self._json(servers_view())
            if path == "/api/opencode/sync":
                opencode_sync(force=True)
                return self._json(opencode_status())
            if path == "/api/tailscale":
                return self._json(ts_action(body))
            if path == "/api/tf/prepare":
                return self._json(start_download("image", TF_PREBUILT))
            if path == "/api/tf/deploy":
                return self._json(tf_deploy(body))
            if path == "/api/vllm/pull-image":
                job = new_job("image", body.get("image") or vllm_image()[0])
                threading.Thread(target=vllm_image_pull, args=(job,), daemon=True).start()
                return self._json(job)
            if path == "/api/jobs/pause":
                pause_job(body["id"])
            elif path == "/api/jobs/resume":
                resume_job(body["id"])
            elif path == "/api/jobs/remove":
                remove_job(body["id"])
            elif path == "/api/vllm/deploy":
                return self._json(vllm_deploy(body))
            elif path == "/api/vllm/recipe":
                repo = _repo_ok(body.get("model"))
                if body.get("reset"):
                    recipe_reset(repo)
                else:
                    recipe_save(repo, body.get("recipe") or {})
                return self._json(vllm_recipe_view(repo, body.get("replace")))
            elif path == "/api/vllm/redeploy":
                return self._json(vllm_redeploy(body["id"], body.get("recipe"), save=bool(body.get("recipe"))))
            elif path == "/api/hf/delete":
                for j in disk_jobs():
                    if j["kind"] == "hf" and j["name"] == body["repo"]:
                        remove_job(j["id"])
                d = hf_repo_dir(body["repo"])
                if os.path.dirname(d) != os.path.join(HF_CACHE, "hub"):
                    return self._json({"error": "bad repo"}, 400)
                shutil.rmtree(d, ignore_errors=True)
            elif path == "/api/hf/token":
                write_secret(HF_TOKEN_FILE, body.get("token", "").strip())
            elif path == "/api/ollama/delete":
                req = urllib.request.Request(OLLAMA + "/api/delete", method="DELETE",
                                             data=json.dumps({"model": body["name"]}).encode())
                urllib.request.urlopen(req, timeout=30).read()
            elif path == "/api/ollama/load":
                ollama("/api/generate", {"model": body["name"], "keep_alive": -1}, timeout=600)
            elif path == "/api/ollama/unload":
                ollama("/api/generate", {"model": body["name"], "keep_alive": 0}, timeout=60)
            elif path == "/api/screen":
                # 由 root 运行的 lid-backlight 服务读取这个开关文件并控制背光
                if body.get("off"):
                    open(SCREEN_FLAG, "w").close()
                elif os.path.exists(SCREEN_FLAG):
                    os.remove(SCREEN_FLAG)
            elif path == "/api/share/create":
                return self._json(share_create(body))
            elif path == "/api/share/update":
                return self._json(share_update(body))
            elif path == "/api/share/revoke":
                return self._json(share_revoke(body.get("id"), remove=bool(body.get("remove"))))
            elif path == "/api/boost":
                # 由 root 运行的 spark-pl1d 读取这个开关文件
                if body.get("on"):
                    if os.path.exists(PL1_OFF_FLAG):
                        os.remove(PL1_OFF_FLAG)
                else:
                    open(PL1_OFF_FLAG, "w").close()
            elif path == "/api/system":
                action = body.get("action")
                if action not in ("desktop-on", "desktop-off", "reboot", "poweroff"):
                    return self._json({"error": "unknown action"}, 400)
                if not desktop_state()["control"]:
                    return self._json({"error": "NO_CONTROL"}, 403)
                subprocess.Popen(["sudo", "-n", SPARK_CTL, action], start_new_session=True)
            elif path == "/api/docker/action":
                cid, act = quote(body.get("id", "")), body.get("action")
                if not cid:
                    return self._json({"error": "missing container id"}, 400)
                if act in ("start", "stop", "restart"):
                    docker("POST", f"/containers/{cid}/{act}", timeout=60)
                elif act == "remove":
                    docker("DELETE", f"/containers/{cid}?force=1")
                else:
                    return self._json({"error": "unknown action"}, 400)
                _opencode_soon()  # 模型部署的启停 / 删除：opencode 的模型列表随之更新
            elif path == "/api/docker/run":
                return self._json(docker_run(body))
            elif path == "/api/docker/pull":
                return self._docker_pull(body["image"].strip())
            elif path == "/api/docker/image-remove":
                docker("DELETE", f"/images/{quote(body['id'])}?force=1")
            elif path == "/api/docker/volume-remove":
                docker("DELETE", f"/volumes/{quote(body['name'])}")
            elif path == "/api/docker/prune":
                docker("POST", "/images/prune?filters=" + quote('{"dangling":["true"]}'), timeout=300)
            else:
                return self.send_error(404)
            self._json({"ok": True})
        except Exception as e:
            self._json({"error": str(e)}, 500)

    def _docker_pull(self, image):
        self._stream_start()
        img, tag = split_image(image)
        conn = DockerConn(timeout=3600)
        try:
            conn.request("POST", f"/images/create?fromImage={quote(img)}&tag={quote(tag)}")
            resp = conn.getresponse()
            if resp.status >= 400:
                return self._stream_line({"error": json.loads(resp.read()).get("message")})
            layers = {}
            while line := resp.readline():
                ev = json.loads(line)
                if "error" in ev:
                    return self._stream_line({"error": ev["error"]})
                d = ev.get("progressDetail") or {}
                if ev.get("id") and d.get("total"):
                    layers[ev["id"]] = (d.get("current", 0), d["total"])
                done = sum(c for c, _ in layers.values())
                total = sum(t for _, t in layers.values())
                self._stream_line({"status": ev.get("status"), "completed": done, "total": total})
            self._stream_line({"status": "success"})
        except Exception as e:
            self._stream_line({"error": str(e)})


if __name__ == "__main__":
    sampler = Sampler()
    if os.path.exists(SERVERS_FILE):
        write_ssh_config(servers())
    threading.Thread(target=remote_poll_loop, daemon=True).start()
    threading.Thread(target=share_loop, daemon=True).start()
    threading.Thread(target=ThreadingHTTPServer(("127.0.0.1", ROUTER_PORT), RouterHandler).serve_forever,
                     daemon=True).start()
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
