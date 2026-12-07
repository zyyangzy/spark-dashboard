#!/usr/bin/env python3
"""README 截图：用仓库里的界面文件 + 下面的示例数据，不连接任何正在运行的服务（所有请求都在浏览器里拦下来回答）。

    uv run --with playwright python scripts/screenshots.py [输出目录] [只截哪几张…]

名字、地址、数字全是虚构的；不要把真实接口的返回贴进来。需要 ImageMagick（转 WebP）。
"""
import json, math, os, subprocess, sys, time
from urllib.parse import urlsplit, parse_qs
from playwright.sync_api import sync_playwright

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "docs/screenshots")
ONLY = sys.argv[2:]
ORIGIN = "http://spark.example"
NOW, G = time.time(), 2 ** 30
HOME = "/home/robin"
P = f"{HOME}/bird-calls"

# ---------------------------------------------------------------- 面板
def ctr(i, name, image, state, status, ports, model=None):
    d = {"id": f"{i:012x}", "name": name, "image": image, "image_id": f"sha256:{i:064x}", "state": state, "status": status, "created": NOW - 2e5 * i, "command": "", "ports": ports}
    if model:
        d.update(labels={"spark.model": model, "spark.vllm": "1"}, engine="vllm", model=model, ready=state == "running", tools_ok=True, tools_why="", deploy=None, problem=None)
    return d

QWEN = "Qwen/Qwen3.6-35B-A3B-FP8"
VLLM = [ctr(1, "vllm-qwen3-6-35b-a3b", "nvcr.io/nvidia/vllm:26.10-py3", "running", "Up 2 days", [8000], QWEN),
        ctr(2, "vllm-qwen3-8-27b", "vllm/vllm-openai:latest", "running", "Up 2 minutes", [8001], "Qwen/Qwen3.8-27B-FP8"),
        ctr(3, "vllm-qwen3-asr-1-7b", "nvcr.io/nvidia/vllm:26.10-py3", "exited", "Exited (0) 3 days ago", [], "Qwen/Qwen3-ASR-1.7B")]
VLLM[1].update(ready=False, deploy={"active": True, "step": "loading", "attempt": 3, "max_attempts": 4, "image": "vllm/vllm-openai:latest", "image_why": "registry", "progress": {"pct": 64},
    "fixes": [{"code": "image", "from": "nvcr.io/nvidia/vllm:26.10-py3", "to": "vllm/vllm-openai:latest"}, {"code": "gpu_mem", "from": .36, "to": .42}]})
CONTAINERS = [*VLLM, ctr(4, "open-webui", "ghcr.io/open-webui/open-webui:main", "running", "Up 9 days (healthy)", [8080]), ctr(5, "comfyui", "comfyui:latest", "running", "Up 4 hours", [8188]), ctr(6, "postgres", "postgres:18", "exited", "Exited (0) 2 weeks ago", [])]

def stats(n=[0]):
    n[0] += 1; k = n[0]; w = lambda a, b, p: a + b * math.sin(k / p) + b * .4 * math.sin(k * 1.7)
    return {"time": NOW + k * 2, "hostname": "spark", "uptime": 813000, "updates": 0,
        "gpu": {"name": "NVIDIA RTX Spark N1X (6144-core Blackwell RTX GPU)", "util": round(w(72, 14, 4)), "temp": 64, "power": w(68, 6, 4), "clock": 2340, "clock_max": 3003, "driver": "615.78.08",
                "apps": [{"pid": "4121", "type": "C", "name": "VLLM::EngineCore", "mem_mib": 41200, "user": "root", "container": VLLM[0]["id"], "own": False}, {"pid": "5310", "type": "C", "name": "python embed.py", "mem_mib": 6100, "user": "robin", "container": None, "own": True}]},
        "mem": {"total": 120.2 * G, "used": 66.4 * G, "cached": 31 * G, "swap_total": 120 * G, "swap_used": 0},
        "cpu": {"util": w(24, 9, 3), "cores": [max(2, min(96, w(26, 22, 2 + i % 5) + (i * 37 % 23))) for i in range(20)], "temp": 58, "load": [4.12, 3.87, 3.5], "count": 20},
        "disk": {"total": 1.82 * 2 ** 40, "used": .74 * 2 ** 40, "read": abs(w(9e7, 8e7, 3)), "write": abs(w(3e7, 2e7, 2))},
        "net": {"rx": abs(w(4.6e7, 2.4e7, 3)), "tx": abs(w(6e6, 3e6, 2)), "internet": {"ok": True, "latency": 9}, "links": [{"name": "wlan0", "up": True, "mac": "02:00:00:00:00:01", "ipv4": ["192.0.2.24/24"], "ipv6": []}], "gateway": "192.0.2.1", "dev": "wlan0",
                "wifi": {"ssid": "Studio", "signal": 88, "freq": "6135 MHz", "security": "WPA3", "dbm": -44, "rate": "2402.0 MBit/s"}, "dns": ["192.0.2.1"]},
        "services": [{"name": "Ollama", "ok": True, "tab": "models"}, {"name": "Docker", "ok": True, "tab": "docker"}, {"name": "Open WebUI", "ok": True, "open": "webui"}, {"name": "JupyterLab", "ok": True, "open": "jupyter"}, {"name": "VS Code", "ok": True, "open": "code"}, {"name": "opencode", "ok": True, "open": "opencode"}],
        "containers": CONTAINERS, "models_loaded": [], "vllm": [{"name": VLLM[0]["name"], "model": QWEN, "engine": "vllm", "ports": [8000]}],
        "desktop": {"active": False, "default": "multi-user.target", "control": True}, "screen": {"off": True, "lit": False, "service": True}, "boost": {"service": True, "on": True, "pl1_w": 77.5, "soc_c": 63.0, "resets": 0, "action": None, "error": None},
        "tailscale": {"installed": True, "state": "Running", "ip": "100.64.0.1", "online": 4, "peers": 5, "auth_url": None}}

def server(name, gpu, gb, spec, cpus, mem):
    gpus = []
    for i, (st, used, util, user, cmd) in enumerate(spec):
        gpus.append({"index": i, "name": gpu, "mem_total": gb * 1024, "mem_used": used * 1024 or 1, "cc": 8.9, "util": util, "temp": round(31 + util * .42), "status": st, "users": [user] if user else [],
                     "procs": [{"pid": str(7000 + i), "mem_mib": used * 1024, "user": user, "secs": 15300 + i * 60, "cmd": cmd}] if user else []})
    c = lambda s: sum(g["status"] == s for g in gpus)
    return {"name": name, "host": f"{name}.example.org", "user": "robin", "port": 22, "base": "/scratch/robin/spark", "online": True, "error": None, "updated": NOW, "gpus": gpus, "available": c("available"), "mine": c("mine"), "total": len(gpus),
            "info": {"hostname": name, "arch": "x86_64", "cpus": cpus, "mem_total": mem * G, "mem_avail": mem * .7 * G, "disk_free": 5.2 * 2 ** 40, "docker": False}}

FREE = ("available", 0, 0, None, None)
SERVERS = [server("lab-server", "RTX 6000 Ada", 48, [("mine", 41, 92, "robin", "python train.py"), ("mine", 41, 90, "robin", "python train.py"), ("busy", 46, 100, "mira", "python sweep.py"), FREE, FREE, ("busy", 33, 87, "jonas", "vllm serve"), FREE, FREE], 96, 512),
           server("render-box", "RTX 4090", 24, [("busy", 21, 98, "mira", "blender"), FREE, FREE, ("mine", 9, 34, "robin", "encode.sh")], 32, 128)]

def port(srv, n, title, kind="web", url=None, auto=False, engine=None, cmd=""):
    return {"server": srv, "port": n, "pid": 4000 + n, "start": "1", "kind": kind, "title": title, "engine": engine, "container": None, "cmd": cmd, "cwd": P, "system": False, "minor": False, "url": url, "forwarded": bool(url), "auto": auto, "can_end": True, "can_forward": True}
TS = "spark.example.ts.net"
PORTS = {"host": TS, "servers": ["local", "lab-server", "render-box"], "errors": {}, "ports": [
    port("lab-server", 8420, "Bird-call review", url=f"https://{TS}:8420/", auto=True, cmd="python review.py --port 8420"), port("lab-server", 6006, "TensorBoard", url=f"https://{TS}:6006/", cmd="tensorboard --logdir runs"),
    port("local", 8000, "Qwen3.6-35B-A3B-FP8", "model", engine="vLLM"), port("local", 8188, "ComfyUI", cmd="python main.py"), port("render-box", 9000, "Render queue", cmd="node queue.js")]}

hf = lambda i, gb, done=True, **k: {"id": i, "size": gb * 1e9, "complete": done, "job": None, "engine": "vllm", "downloading": False, "recipe": False, "modified": NOW - gb * 9000, **k}
HF = [hf(QWEN, 37.5, recipe=True), hf("Qwen/Qwen3.8-27B-FP8", 30.8), hf("nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4", 69.9), hf("Qwen/Qwen3-ASR-1.7B", 4.7), hf("laion/CLIP-ViT-B-32-laion2B-s34B-b79K", .6)]
IMAGES = [{"ref": r, "tags": [r], "id": f"{i:012x}", "created": NOW - 1e6 * i, "ngc": "nvcr" in r, "size": 38e9, "vllm": v, "transformers": tf, "archs": a, "probing": False, "error": None} for i, (r, v, tf, a) in enumerate([("vllm/vllm-openai:latest", "0.32.0", "5.24.1", 436), ("nvcr.io/nvidia/vllm:26.10-py3", "0.31.0", "5.17.0", 387)], 1)]
A = {"gpu_mem": .38, "image": None, "max_len": None, "max_num_seqs": 8, "args": "--enable-auto-tool-choice --tool-call-parser qwen3_coder --reasoning-parser qwen3", "env": {}}
RECIPE = {"model": "Qwen/Qwen3.8-27B-FP8", "task": "chat", "recommended": A, "saved": None, "effective": A, "fixes": [], "adapt": [], "warn": None, "source": "official", "images": [x["ref"] for x in IMAGES],
    "schema": {"task": "chat", "max_pos": 262144, "hybrid": True, "tools": {"parsers": ["hermes", "qwen3_coder", "qwen3_xml"], "recommended": "qwen3_coder", "why": "official"}, "reasoning": {"parsers": ["deepseek_r1", "qwen3"], "recommended": "qwen3"}, "thinking": {"why": "template"},
               "multimodal": {"modalities": ["image", "video"], "limits": True}, "kv_dtypes": ["auto", "fp8"], "prefix_caching": True, "speculative": {"config": '{"method":"mtp","num_speculative_tokens":2}', "why": "config", "default": False}, "gpu_mem_text_only": .36},
    "image": {"image": IMAGES[1]["ref"], "why": "registry", "local": True, "vllm": "0.31.0", "transformers": "5.17.0", "checked": True}, "official": None,
    "plan": {"weights_gb": 28.7, "draft_gb": 0, "kv_gb": 8, "overhead_gb": 8.3, "need_gb": 45, "total_gb": 120.2, "avail_gb": 53.8, "mm_gb": 2.9, "mm_weights_gb": .9, "mm_overhead_gb": 2, "tables_gb": 0, "spec_gb": 0, "measured": False, "kv_tokens": 131072, "kv_per_token": 65536, "kv_fp8": False},
    "notes": ["info:official vLLM recipe, fp8 variant", "auto:--max-num-seqs 8 — hybrid model: each concurrent request needs its own state cache"]}

def peer(i, host, os_, online=True, addr="", relay="nyc", ex=False):
    return {"id": f"n{i}", "host": host, "dns": f"{host}.example.ts.net", "ips": [f"100.64.0.{i}"], "os": os_, "online": online, "last_seen": "2026-12-06T09:00:00Z", "exit_node": False, "exit_option": ex, "relay": relay, "cur_addr": addr, "rx": 4.1e8 / i, "tx": 9e8 / i, "active": bool(addr), "user": "robin@example.com"}
TAIL = {"installed": True, "state": "Running", "auth_url": None, "version": "1.104.1", "tailnet": "robin@example.com", "magic_dns": True, "suffix": "example.ts.net", "self": peer(1, "spark", "linux"), "health": [], "serving": True, "serve_pending": False, "serve_enable_url": None, "serve_error": None,
        "peers": [peer(2, "lab-server", "linux", addr="198.51.100.7:41641", ex=True), peer(3, "macbook", "macOS", addr="192.0.2.31:41641"), peer(4, "iphone", "iOS"), peer(5, "render-box", "linux", addr="198.51.100.9:41641"), peer(6, "ipad", "iOS", online=False)],
        "prefs": {"accept_routes": False, "accept_dns": True, "ssh": True, "shields_up": False, "hostname": "spark", "exit_node_id": "", "advertise_exit": False, "operator": "robin"}, "user": "robin", "operator_ok": True}
tool = lambda v: {"path": f"{HOME}/.local/bin/x", "version": v, "logged_in": True}
TARGETS = [{"target": x, "paths": {}, "arch": a, "home": HOME, "claude": tool("2.1.337 (Claude Code)"), "codex": tool("codex-cli 0.174.0"), "sessions": [], "online": True, "error": None, "updated": NOW} for x, a in (("local", "aarch64"), ("lab-server", "x86_64"), ("render-box", "x86_64"))]

# ---------------------------------------------------------------- Spark Agents
T_ = "lab-server"
cid = lambda i: f"00000000-0000-4000-8000-{i:012d}"
def chat(i, title, engs, age, active=False, **k):
    m = [{"engine": e, "account": e, "id": cid(i * 10 + j), "sid": "s1" if active and j == 0 else None, "title": title, "mtime": NOW - age, "active": active and j == 0, "status": "idle" if active and j == 0 else None, "movable": True, "joined": j} for j, e in enumerate(engs)]
    return {**m[0], "cwd": P, "unfiled": False, "archived": False, "size": 90000, **({"members": m, "thread": f"t{i}"} if len(m) > 1 else {}), **k}
CC, CX, AG = "claude", "codex", "antigravity"
CHATS = [chat(1, "Bird-call classifier", [CC, CX, AG], 40, True), chat(2, "The data loader is slow", [CX, CC], 8e3), chat(3, "Thrushes get mixed up", [CC], 2.6e4), chat(4, "A page to check unsure clips", [AG], 9e4), chat(5, "Keyboard shortcuts for review", [CX], 1.8e5), chat(6, "Import the May recordings", [AG, CX], 2.7e5)]
proj = lambda name, chats, path, shared=True: {"path": path, "name": name, "named": True, "added": True, "shared": shared, "report": False, "aliases": [], "mtime": NOW, "chats": chats}
def sidebar(q):
    return {"target": T_, "engine": q.get("engine", CC), "account": "a", "home": HOME, "archived": 0, "unfiled": [],
            "projects": [proj("bird-calls", CHATS, P), proj("field-notes", [chat(7, "Notes into a table", [CC, AG], 3e5), chat(8, "Fix the map export", [CX], 4e5)], f"{HOME}/field-notes"), proj("website", [chat(9, "Rewrite the home page", [CC], 6e5)], f"{HOME}/website", False)]}
SESSION = {"id": "s1", "engine": CC, "target": T_, "cwd": P, "model": "claude-opus-5-5", "effort": "high", "mode": "default", "title": "Bird-call classifier", "created": NOW - 9000, "updated": NOW - 40, "status": "idle", "native_id": cid(10), "error": None, "pending": 0, "acct": "", "account": CC}
def events():
    n, out = 0, ["event: hello\ndata: " + json.dumps({**SESSION, "n": 11, "since": 0})]
    say = lambda i, *c: {"type": "assistant", "message": {"id": f"m{i}", "role": "assistant", "model": "claude-opus-5-5", "content": list(c)}}
    use = lambda i, name, **inp: {"type": "tool_use", "id": i, "name": name, "input": inp}
    res = lambda i, text: {"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": i, "content": text}]}}
    txt = lambda s: {"type": "text", "text": s}
    for e in ({"type": "spark_user", "text": "Train the classifier on the new recordings.", "time": NOW - 9000},
              say(1, use("u1", "Read", file_path=f"{P}/train.py")), res("u1", "ok"), say(2, use("u2", "Bash", command="nohup python train.py > train.log &")), res("u2", "started"),
              say(3, txt("Training is done, at **94% accuracy**. It still mixes up wood thrush and hermit thrush.")), {"type": "result", "subtype": "success", "result": "", "duration_ms": 4100000},
              {"type": "spark_user", "text": "I’ve checked all 37. Train it again with my answers.", "time": NOW - 300},
              say(4, use("u3", "Bash", command="nohup python train.py --labels answers.csv --clip 5 > train2.log &")), res("u3", "started"),
              say(5, txt("Training again with your 37 answers from the review page, and the 5-second clips Codex switched to. It needs about 25 minutes; progress is in **Jobs**.")), {"type": "result", "subtype": "success", "result": "", "duration_ms": 42000}):
        n += 1; out.append(f"id: {n}\ndata: " + json.dumps({**e, "spark_history": True}))
    return "\n\n".join(["retry: 3600000", *out, f"event: caught\ndata: {json.dumps({'n': n})}"]) + "\n\n"
turn = lambda e, u, *p: {"engine": e, "key": f"{e}:{e}:x", "u": u, "parts": [{"text": x} for x in p], "ts": NOW - 4000}
THREAD = {"thread": "t1", "key": f"{CC}:{CC}:{cid(10)}", "own": 2, "behind": 0, "errors": {}, "members": CHATS[0]["members"], "segments": [{"before": 1, "before_text": "I’ve checked all 37. Train it again with my answers.", "turns": [
    turn(CX, "Why does it mix up those two?", "The clips are cut at 3 seconds, which drops the end of the hermit thrush’s song. I’ve changed `loader.py` to keep 5."),
    turn(AG, "Make me a page to check the ones it isn’t sure about.", "The page is ready, with 37 clips: http://127.0.0.1:8420/\n\nEach one plays for 5 seconds, to match the change Codex made.")]}]}
def trk(i, e, title, view, state="running", target=T_, age=1500):
    return {"id": f"k{i}", "target": target, "engine": e, "acct": "", "chat": cid(10), "sid": "s1", "cwd": P, "ask": "", "lang": "en", "title": title, "state": state, "created": NOW - age, "started": NOW - age, "auto": True, "updated": NOW, "polled": NOW, "finished": NOW - 600 if state == "done" else None,
            "view": {"line": "", "failed": 0, **view}, "tools": [], "tool": "", "command": "", "commands": [], "source": {}, "lines": [], "log_mtime": NOW, "fail_line": None, "bars": [], "values": {}}
TRACKERS = [trk(1, CC, "Train with the checked answers", {"tpl": "train", "label": "epoch", "cur": 7, "total": 10, "pct": .64, "eta": 1500, "metric": {"label": "loss", "value": .229}}),
            trk(2, CX, "Encode the May recordings", {"tpl": "batch", "label": "files", "cur": 3120, "total": 8400, "pct": .371, "eta": 2400}), trk(3, AG, "Review page", {"tpl": "service"}, age=5400), trk(4, CC, "First training run", {"tpl": "train", "label": "epoch", "cur": 10, "total": 10, "pct": 1, "metric": {"label": "loss", "value": .118}}, "done", age=9000)]
win = lambda t, p, h: {"title": t, "group": "session" if h < 9 else "weekly", "percent": p, "resetsAt": NOW + h * 3600, "severity": "normal", "detail": None}
ACCTS = {"target": T_, "home": HOME, "installed": {CC: True, CX: True, AG: True}, "at": NOW, "accounts": [{"engine": e, "dir": "", "path": "~/." + e, "default": True, "loggedIn": True, "email": "robin@example.com", "name": "Robin", "org": None, "plan": pl, "tier": None, "method": "", "usage": {"windows": [win("Current session", 22, 3), win("This week", 41, 90)], "credits": None, "at": NOW},
         "installed": True, "id": e, "target": T_, "label": None, "managed": False, "hidden": False, "active": True} for e, pl in ((CC, "max"), (CX, "plus"), (AG, "pro"))]}
def merge_job():
    seg = lambda i, t, ok=True, why="": {"id": i, "title": t, "relevant": ok, "category": "method" if ok else "environment", "reason": why}
    parts = [[seg("a1", "First model"), seg("a2", "Clean the clips"), seg("a3", "Set up CUDA", False, "Environment setup")], [seg("b1", "Faster loading"), seg("b2", "Batch size")], [seg("c1", "Why it happens"), seg("c2", "5-second clips")], [seg("d1", "Page layout"), seg("d2", "Update Node", False, "Tooling")], [seg("e1", "Shortcuts"), seg("e2", "Confidence score")], [seg("f1", "Import May"), seg("f2", "Export answers")]]
    st = lambda k, s="done", d="": {"key": k, "status": s, "detail": d}
    tp = lambda t, k, *s: {"title": t, "kind": k, "segments": list(s)}
    return {"id": "j1", "kind": "merge", "target": T_, "state": "running", "created": NOW - 412, "updated": NOW, "error": None, "params": {"path": P, "name": "bird-calls", "mode": "merge", "worker": {"engine": CC}, "instructions": "Keep the recordings and the model in separate chats."},
            "steps": [st("compact", d="6/6"), st("split", d="13"), st("filter", d="11/13"), st("extract", d="11/11"), st("cluster", d="3"), st("check", d="3/3"), st("write", "running", "2/3"), st("create", "pending"), st("index", "pending"), st("archive", "pending")],
            "chats": [{"key": f"{c['engine']}:{c['id']}", "id": c["id"], "engine": c["engine"], "title": c["title"], "status": "done", "relevant": True, "segments": s, "members": c.get("members")} for c, s in zip(CHATS, parts)],
            "plan": {"topics": [tp("Recordings and clip length", "data", "a2", "b1", "c2", "f1"), tp("Model and experiments", "experiments", "a1", "b2", "c1", "e2"), tp("Review page", "other", "d1", "e1", "f2")], "parts": []},
            "check": {"repaired": False, "items": [{"key": "count", "label": "One chat per topic", "ok": True, "detail": "3 topics"}, {"key": "cover", "label": "Every part is in exactly one topic", "ok": True, "detail": ""}, {"key": "r1", "label": "Recordings and model in separate chats", "ok": True, "detail": ""}]}, "result": None}
JOBS = []
MODELS = [{"id": "", "name": "Default", "description": "", "resolved": "claude-opus-5-5", "efforts": ["low", "medium", "high"]}]
SEARCH = [("qwen3.5", "Multimodal models for everyday use, with tools and thinking", ["vision", "tools", "thinking"], ["4b", "9b", "27b"]), ("gemma4", "Compact open models that run on a single GPU", ["vision", "tools"], ["4b", "12b", "27b"]), ("nomic-embed-text", "A text embedding model with a large context window", ["embedding"], []), ("gpt-oss", "Open-weight models for reasoning and agentic tasks", ["tools", "thinking"], ["20b", "120b"])]
OLLAMA = [{"name": n, "size": s * 1e9, "modified": "2026-12-01T10:00:00Z", "params": p, "quant": "Q4_K_M", "loaded": l, "vram": s * 1e9 if l else 0, "family": ""} for n, s, p, l in (("qwen3.5:9b", 6.6, "9B", True), ("gemma4:12b", 8.1, "12B", False), ("nomic-embed-text:latest", .27, "137M", False))]

API = {"/api/stats": lambda q: stats(), "/api/servers": SERVERS, "/api/ports": PORTS, "/api/ports/links": [{"server": T_, "port": 8420, "url": f"https://{TS}:8420/", "hosts": []}], "/api/remote": [], "/api/jobs": [], "/api/share": [],
       "/api/vllm/status": {"image": IMAGES[1]["ref"], "present": True, "images": IMAGES, "deployments": VLLM}, "/api/vllm/recipe": RECIPE, "/api/hf/local": HF, "/api/ollama/models": OLLAMA,
       "/api/ollama/search": {"results": [{"name": n, "desc": d, "caps": c, "sizes": s, "downloads": None, "updated": "1mo", "tags": None} for n, d, c, s in SEARCH], "more": False},
       "/api/docker/containers": CONTAINERS, "/api/docker/images": [], "/api/docker/volumes": [], "/api/tailscale/status": TAIL, "/api/tailscale/netcheck": {"udp": True, "ipv4": True, "ipv6": True, "global_v4": "198.51.100.24:41641", "nat_varies": False, "upnp": False, "pmp": False, "pcp": False, "derp": 1, "derp_ms": 9, "regions": 16},
       "/api/agents": TARGETS, "/agents/api/sessions": [SESSION], "/agents/api/sidebar": sidebar, "/agents/api/trackers": TRACKERS, "/agents/api/models": MODELS, "/agents/api/accounts": ACCTS, "/agents/api/schedules": [], "/agents/api/jobs": lambda q: JOBS, "/agents/api/jobs/j1": lambda q: JOBS[0], "/agents/api/threads/view": THREAD,
       "/agents/api/projects/chats": {"chats": [m for c in CHATS for m in [{**c, **x, "active": False, "members": None} for x in c.get("members") or [c]]], "originals": [], "excluded_last": {}}}
missing = set()

def answer(route):
    u = urlsplit(route.request.url)
    if f"{u.scheme}://{u.netloc}" != ORIGIN:
        return route.abort()
    page = {"/": "index.html", "/agents/": "agents.html"}.get(u.path) or (u.path.split("/")[-1] if u.path.endswith(".js") else None)
    if u.path == "/inter.woff2":
        return route.fulfill(path=os.path.join(ROOT, "docs/site/inter.woff2"), content_type="font/woff2")
    if page:
        body = open(os.path.join(ROOT, "dashboard", page), encoding="utf-8").read()
        if page.endswith(".html"):   # Linux 上没有苹果系统字体，用 Inter 代替
            body = body.replace("-apple-system", "Inter").replace('ui-rounded, "SF Pro Rounded"', "Inter").replace("</head>", "<style>@font-face{font-family:Inter;src:url(/inter.woff2);font-weight:100 900}</style></head>", 1)
        return route.fulfill(body=body, content_type="text/javascript" if page.endswith(".js") else "text/html; charset=utf-8")
    if u.path.endswith("/events"):
        return route.fulfill(body=events(), content_type="text/event-stream")
    if route.request.method == "GET" and u.path in API:
        v = API[u.path]
        return route.fulfill(json=v({k: x[0] for k, x in parse_qs(u.query).items()}) if callable(v) else v)
    missing.add(f"{route.request.method} {u.path}")
    route.fulfill(status=404, json={"error": "not in the sample data"})

# ---------------------------------------------------------------- 截图：名字 -> (页面, 外观, 高度, 截图前做什么)
tab = lambda t: lambda g: (g.evaluate(f"document.querySelector('[data-tab={t}]').click()"), g.wait_for_timeout(1500))
def models(sub):
    return lambda g: (tab("models")(g), g.get_by_role("tab", name=sub).or_(g.get_by_role("button", name=sub, exact=True)).first.click(), g.wait_for_timeout(1200))
def ports(g):
    g.evaluate("[...document.querySelectorAll('.card')].find(c => c.offsetParent && /^\\s*Ports/.test(c.innerText)).scrollIntoView({block: 'center'})"); g.wait_for_timeout(800)
def panel(p):
    return lambda g: (g.evaluate(f"document.getElementById('app').classList.contains('panel-on') || document.getElementById('panel-btn').click(); document.querySelector('[data-p={p}]').click()"), g.wait_for_timeout(900))
def merging(g):
    JOBS.append(merge_job()); g.evaluate("mergeSheet(S.side[sideKey()].projects[0])"); g.wait_for_timeout(1500)

SHOTS = {"01-overview": ("/", "light", 1180, None), "02-overview-dark": ("/", "dark", 1180, None), "03-servers": ("/", "light", 1000, tab("servers")),
         "04-agents-shared": ("/agents/#s=s1", "light", 900, None), "05-agents-jobs": ("/agents/#s=s1", "dark", 900, panel("tasks")), "06-split-merge": ("/agents/#s=s1", "light", 1000, merging),
         "07-ports": ("/", "light", 900, ports), "08-models-vllm": ("/", "light", 1000, models("vLLM")), "09-vllm-recipe": ("/", "light", 1000, lambda g: (models("vLLM")(g), g.evaluate("openDeploy('Qwen/Qwen3.8-27B-FP8')"), g.wait_for_timeout(900))),
         "10-models-ollama": ("/", "dark", 900, models("Ollama")), "11-docker": ("/", "light", 760, tab("docker")), "12-network": ("/", "light", 1000, tab("network"))}

with sync_playwright() as p:
    exe = next((x for x in ("/usr/bin/chromium", "/usr/bin/google-chrome") if os.path.exists(x)), None)
    b = p.chromium.launch(executable_path=exe)
    for name, (path, theme, h, act) in SHOTS.items():
        if ONLY and not any(o in name for o in ONLY):
            continue
        c = b.new_context(viewport={"width": 1440, "height": h}, device_scale_factor=2, color_scheme=theme, locale="en-US")
        c.route("**/*", answer); g = c.new_page(); g.on("pageerror", lambda e, n=name: print(n, "ERROR", e))
        g.goto(ORIGIN + path); g.wait_for_timeout(3000 if "agents" in path else 2500)
        if path == "/" and not act:
            g.wait_for_timeout(45000)   # 让曲线长出来
        if act:
            act(g)
        png = os.path.join(OUT, name + ".png"); g.screenshot(path=png); c.close()
        subprocess.run(["magick", png, "-strip", "-quality", "88", png[:-3] + "webp"], check=True); os.remove(png); print(name)
    b.close()
if missing:
    print("no sample data for:", *sorted(missing), sep="\n  ")
