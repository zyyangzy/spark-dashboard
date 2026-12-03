#!/usr/bin/env python3
"""Claude Code 历史对话（本机与远程共用，远程放在 <base>/agents/）。

  agent_hist.py list [limit]   最近的对话：[{id, cwd, title, mtime, size}]（一行 JSON）
  agent_hist.py read <id>      该对话的消息，每行一条（user / assistant，跳过子代理与内部消息）
  agent_hist.py delete <id>    删除该对话的记录文件
"""
import glob, json, os, sys

_set = os.environ.get("SPARK_SET", "")  # 选用的账户（见 agent-launch.sh）
if _set.startswith("CLAUDE_CONFIG_DIR="):
    os.environ["CLAUDE_CONFIG_DIR"] = os.path.expanduser(_set.split("=", 1)[1])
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


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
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
    elif cmd == "delete":
        sid = sys.argv[2]
        for p in files:
            if os.path.basename(p) == sid + ".jsonl":
                os.remove(p)
                print("deleted")
    elif cmd == "read":
        sid = sys.argv[2]
        path = next((p for p in files if os.path.basename(p) == sid + ".jsonl"), None)
        if not path:
            sys.exit("not found")
        with open(path, errors="replace") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if d.get("type") in ("user", "assistant") and not d.get("isSidechain") and not d.get("isMeta"):
                    if d["type"] == "user" and isinstance(d.get("message", {}).get("content"), str) \
                            and not real_prompt(d["message"]["content"]):
                        continue
                    print(json.dumps({k: d[k] for k in ("type", "message", "uuid", "timestamp", "toolUseResult") if k in d}))


if __name__ == "__main__":
    main()
