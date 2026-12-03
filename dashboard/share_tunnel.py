#!/usr/bin/env python3
"""一个分享链接的 Gradio 公网隧道：share_tunnel.py <链接 id> [webui|opencode]

把 https://<随机>.gradio.live 转到本机分享网关（127.0.0.1:11030），地址写到 ~/.local/share/spark/shares/<id>.url；
frpc 进程退出（隧道断开 / Gradio 一周到期）时以失败退出，由 systemd 重启生成新地址。用 share-venv 里的 Python 运行。
"""
import os, secrets, sys, time
from gradio import networking
from gradio.tunneling import Tunnel

lid = sys.argv[1]
svc = sys.argv[2] if len(sys.argv) > 2 else None  # 完全控制链接的附加隧道（Open WebUI / opencode 不支持子路径）
name = f"{lid}.{svc}" if svc else lid
state = os.path.expanduser("~/.local/share/spark/shares")
os.makedirs(state, exist_ok=True)

started = []
_orig = Tunnel.start_tunnel


def _start(self):  # 记下隧道对象，用来监控 frpc 进程
    started.append(self)
    return _orig(self)


Tunnel.start_tunnel = _start
url = networking.setup_tunnel("127.0.0.1", 11030, secrets.token_urlsafe(32), None, None)
tmp = os.path.join(state, f"{name}.url.tmp")
with open(tmp, "w") as f:
    f.write(url)
os.replace(tmp, os.path.join(state, f"{name}.url"))
print(f"share {name}: {url}", flush=True)

while all(t.proc is not None and t.proc.poll() is None for t in started):
    time.sleep(5)
print(f"share {name}: tunnel closed", flush=True)
sys.exit(1)
