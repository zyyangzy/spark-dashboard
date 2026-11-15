#!/usr/bin/env python3
"""ttyd 每个网页终端连接调用一次：agent_term.py <target> <tool> <session> [cwd]

target = local 或 servers.json 里的服务器名；tool = claude | codex | codex-login。
参数来自网址（ttyd --url-arg），这里严格校验后才执行；会话放在 tmux 里，关掉网页继续运行。
"""
import json, os, re, shlex, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
CONF = os.path.expanduser("~/.config/spark")
LAUNCH = os.path.join(HERE, "agent-launch.sh")
TOOLS = ("claude", "codex", "codex-login", "claude-resume", "codex-resume", "shell")


def die(msg):
    print(f"\r\n{msg}\r\n")
    input("Press Enter to close.")
    sys.exit(1)


def load(name, default):
    try:
        with open(os.path.join(CONF, name)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def main():
    args = sys.argv[1:]
    if len(args) < 3:
        die("Open Claude Code / Codex from the Spark Dashboard (Agents tab).")
    target, tool, sess = args[:3]
    cwd = args[3] if len(args) > 3 and args[3] else "~"
    if tool not in TOOLS:
        die(f"unknown tool {tool!r}")
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", sess):
        die("invalid session name (letters, digits, - and _ only)")
    if not re.fullmatch(r"~?[\w./ +@-]{0,300}", cwd) or "\n" in cwd:
        die("invalid folder")
    binpath = (load("agents.json", {}).get(target) or {}).get(tool.split("-")[0], "")
    run = ["run", tool, sess, cwd, binpath]
    if target == "local":
        os.execvp("bash", ["bash", "-i", LAUNCH, *run])
    srv = next((s for s in load("servers.json", []) if s["name"] == target), None)
    if not srv:
        die(f"unknown server {target!r}")
    ssh = ["ssh", "-F", os.path.join(CONF, "ssh_config"), f"spark-{target}"]
    remote = f"{srv['base']}/agents/agent-launch.sh"
    # 每次连接都同步一份启动器（经 ControlMaster 复用连接，很快）
    with open(LAUNCH, "rb") as f:
        r = subprocess.run([*ssh, "-o", "BatchMode=yes", f"mkdir -p {shlex.quote(os.path.dirname(remote))} && "
                            f"cat > {shlex.quote(remote)} && chmod 700 {shlex.quote(remote)}"],
                           stdin=f, capture_output=True, text=False, timeout=60)
    if r.returncode:
        die(f"cannot reach {target}: {r.stderr.decode(errors='replace').strip()[-300:]}")
    os.execvp("ssh", [*ssh, "-t", "bash -i " + " ".join(shlex.quote(x) for x in [remote, *run])])


if __name__ == "__main__":
    main()
