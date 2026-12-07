"""文件管理：列目录、新建文件夹、改名、复制 / 移动、移到废纸篓、按名字找、上传、Office 预览。

操作在文件所在的机器上跑（本机直接跑；服务器经 ssh 跑 python3 -，只用标准库），输入输出都是 JSON。
删除一律先进废纸篓（freedesktop 规范，能撤销）；从不覆盖已有文件（重名自动加 " 2"）。
"""
import hashlib, json, os, shlex, shutil, subprocess, tempfile, threading, time

OPS = r'''
import json, os, shutil, stat, sys, time, urllib.parse
q = json.loads(%REQ%)
HOME = os.path.expanduser("~")
class Err(Exception): pass
def ab(p, cwd=None):
    p = os.path.expanduser(p or "~")
    return os.path.normpath(p if os.path.isabs(p) else os.path.join(os.path.expanduser(cwd or "~"), p))
def free(d, name):
    if not os.path.lexists(os.path.join(d, name)): return os.path.join(d, name)
    b, e = os.path.splitext(name)
    if b.endswith(".tar"): b, e = b[:-4], ".tar" + e
    i = 2
    while os.path.lexists(os.path.join(d, "%s %d%s" % (b, i, e))): i += 1
    return os.path.join(d, "%s %d%s" % (b, i, e))
def good(n):
    n = (n or "").strip()
    if not n or n in (".", "..") or "/" in n or "\0" in n or len(n.encode()) > 255: raise Err("That name can’t be used")
    return n
def info(p, name=None):
    l = os.lstat(p); e = {"name": name or os.path.basename(p), "size": l.st_size, "mtime": l.st_mtime}
    if stat.S_ISLNK(l.st_mode):
        e["link"] = True
        try: l = os.stat(p); e["size"] = l.st_size
        except OSError: e["broken"] = True
    e["dir"] = stat.S_ISDIR(l.st_mode)
    if not e["dir"] and not stat.S_ISREG(l.st_mode): e["special"] = True
    return e
def top(p):
    """p 所在文件系统里能用的废纸篓目录"""
    d = os.path.dirname(p); dev = os.lstat(p).st_dev
    h = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.join(HOME, ".local/share"), "Trash")
    os.makedirs(h, 0o700, exist_ok=True)
    if os.stat(h).st_dev == dev: return h, None
    while os.path.dirname(d) != d and os.stat(os.path.dirname(d)).st_dev == dev: d = os.path.dirname(d)
    t = os.path.join(d, ".Trash-%d" % os.getuid())
    try: os.makedirs(t, 0o700, exist_ok=True)
    except OSError: raise Err("NO_TRASH")
    return t, d
def trash(p):
    if p in ("/", HOME) or HOME.startswith(p + "/"): raise Err("This folder can’t be deleted")
    t, root = top(p)
    for x in ("files", "info"): os.makedirs(os.path.join(t, x), 0o700, exist_ok=True)
    n, i = os.path.basename(p), 2
    while True:
        try: fd = os.open(os.path.join(t, "info", n + ".trashinfo"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600); break
        except FileExistsError: n = "%s.%d" % (os.path.basename(p), i); i += 1
    with os.fdopen(fd, "w") as f: f.write("[Trash Info]\nPath=%s\nDeletionDate=%s\n" % (urllib.parse.quote(os.path.relpath(p, root) if root else p), time.strftime("%Y-%m-%dT%H:%M:%S")))
    try: os.rename(p, os.path.join(t, "files", n))
    except OSError: os.unlink(os.path.join(t, "info", n + ".trashinfo")); raise
    return {"path": p, "trash": t, "name": n}
def inside(a, b): return a == b or a.startswith(b.rstrip("/") + "/")
def run():
    op = q["op"]
    if op == "list":
        p, sel, miss = ab(q.get("path"), q.get("cwd")), None, None
        if not os.path.lexists(p): miss = p
        while not os.path.isdir(p):
            if os.path.lexists(p) and not miss: sel = os.path.basename(p)
            p = os.path.dirname(p)
        out, n = [], 0
        with os.scandir(p) as it:
            for x in it:
                n += 1
                if n > 5000: break
                try: out.append(info(x.path, x.name))
                except OSError: pass
        return {"path": p, "home": HOME, "entries": out, "select": sel, "missing": miss, "more": n > 5000, "writable": os.access(p, os.W_OK)}
    if op == "find":
        p, w, out, end = ab(q["path"]), q["q"].lower(), [], time.time() + 6
        for d, ds, fs in os.walk(p):
            ds[:] = sorted(x for x in ds if x not in (".git", "node_modules", "__pycache__", ".venv") and (q.get("hidden") or not x.startswith(".")))
            for x in ds + fs:
                if w in x.lower() and (q.get("hidden") or not x.startswith(".")):
                    try: out.append({**info(os.path.join(d, x)), "rel": os.path.relpath(os.path.join(d, x), p)})
                    except OSError: pass
            if len(out) >= 200 or time.time() > end: return {"entries": out[:200], "more": True}
        return {"entries": out}
    if op == "mkdir":
        d = ab(q["path"]); p = free(d, good(q.get("name"))); os.mkdir(p); return {"path": p}
    if op == "rename":
        p = ab(q["path"]); t = os.path.join(os.path.dirname(p), good(q["name"]))
        if t == p: return {"path": p}
        if os.path.lexists(t) and not (os.path.exists(p) and os.path.samefile(p, t)): raise Err("There’s already an item named “%s”" % q["name"])
        os.rename(p, t); return {"path": t}
    if op in ("copy", "move"):
        d, done = ab(q["to"]), []
        for s in q["paths"]:
            s = ab(s)
            if os.path.isdir(s) and not os.path.islink(s) and inside(d, s): raise Err("A folder can’t be put inside itself")
            if op == "move" and os.path.dirname(s) == d: continue
            t = free(d, os.path.basename(s))
            if op == "move": shutil.move(s, t)
            elif os.path.isdir(s) and not os.path.islink(s): shutil.copytree(s, t, symlinks=True)
            else: shutil.copy2(s, t, follow_symlinks=False)
            done.append(t)
        return {"paths": done}
    if op == "trash": return {"items": [trash(ab(p)) for p in q["paths"]]}
    if op == "restore":
        for x in q["items"]:
            t = os.path.realpath(x["trash"]); n = x["name"]
            if "/" in n or not (t.endswith("/Trash") or os.path.basename(t) == ".Trash-%d" % os.getuid()): raise Err("not in the Trash")
            if os.path.lexists(x["path"]): raise Err("There’s already an item named “%s”" % os.path.basename(x["path"]))
            os.rename(os.path.join(t, "files", n), x["path"]); os.unlink(os.path.join(t, "info", n + ".trashinfo"))
        return {"ok": True}
    if op == "delete":   # 没有废纸篓可用时，用户再次确认后才用
        for p in q["paths"]:
            p = ab(p)
            if p in ("/", HOME) or HOME.startswith(p + "/"): raise Err("This folder can’t be deleted")
            shutil.rmtree(p) if os.path.isdir(p) and not os.path.islink(p) else os.unlink(p)
        return {"ok": True}
    raise Err("unknown action")
try: r = run()
except Err as e: r = {"error": str(e)}
except PermissionError as e: r = {"error": "You don’t have permission to do that here"}
except OSError as e: r = {"error": e.strerror or str(e)}
except shutil.Error as e: r = {"error": str(e)[:300]}
print("@@SPARK@@" + json.dumps(r))
'''
READ, WRITE = {"list", "find"}, {"mkdir", "rename", "copy", "move", "trash", "restore", "delete"}
OFFICE = (".pptx", ".ppt", ".odp", ".key", ".docx", ".doc", ".odt", ".rtf", ".xlsx", ".xls", ".ods")
CACHE = os.path.expanduser("~/.cache/spark/preview")
_office = threading.Lock()


def run(target, req, ssh):
    """在文件所在的机器上执行一步操作。ssh(target, cmd) 给出命令行（未知服务器抛 ValueError）。"""
    if req.get("op") not in READ | WRITE:
        raise ValueError("unknown action")
    code = OPS.replace("%REQ%", repr(json.dumps(req)))
    cmd = ["python3", "-I", "-"] if target == "local" else ssh(target, "python3 -I -")
    try:
        r = subprocess.run(cmd, input=code, capture_output=True, text=True, errors="replace", timeout=30 if req["op"] in READ else 1800)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{target} did not answer")
    line = next((x for x in r.stdout.splitlines() if x.startswith("@@SPARK@@")), None)
    if not line:
        raise RuntimeError((r.stderr.strip().splitlines() or ["no answer"])[-1][:200])
    d = json.loads(line[9:])
    if d.get("error"):
        raise ValueError(d["error"])
    return d


def upload_script(folder, name):
    """服务器上：先写到同目录的临时文件，收完整了再改成正式名字（不覆盖已有的）。"""
    q = shlex.quote
    return (f'd={q(folder)}; n={q(name)}; cd -- "$d" || exit 1; t=$(mktemp ./.spark-upload.XXXXXX) || exit 1; trap \'rm -f -- "$t"\' EXIT; '
            f'cat > "$t" && [ "$(stat -c %s -- "$t")" = "$1" ] || exit 1; b="${{n%.*}}"; e="${{n##*.}}"; case "$n" in ?*.*) e=".$e";; *) b="$n"; e="";; esac; '
            'f="$n"; i=2; while ! ln -- "$t" "$f" 2>/dev/null; do [ -e "$f" ] || [ -L "$f" ] || { mv -n -- "$t" "$f"; break; }; f="$b $i$e"; i=$((i+1)); done; chmod "$(printf %o $((0666 & ~$(umask))))" -- "$f"; printf "%s/%s\\n" "$(pwd -P)" "$f"')


def office_pdf(name, size, mtime, key, fetch):
    """Office 文件转成 PDF 预览（本机 LibreOffice；结果按 文件 + 大小 + 修改时间 缓存）。fetch(路径) 把原文件写到本机。"""
    exe = shutil.which("soffice") or shutil.which("libreoffice")
    if not exe:
        raise RuntimeError("LibreOffice is not installed on this Spark")
    if size > 200 << 20:
        raise ValueError("too large to preview")
    os.makedirs(CACHE, mode=0o700, exist_ok=True)
    out = os.path.join(CACHE, hashlib.sha256(f"{key}|{size}|{mtime}".encode()).hexdigest()[:32] + ".pdf")
    with _office:
        if os.path.exists(out):
            return out
        for f in os.scandir(CACHE):
            if time.time() - f.stat().st_mtime > 7 * 86400 and f.is_file():
                os.unlink(f.path)
        with tempfile.TemporaryDirectory(dir=CACHE) as d:
            src = os.path.join(d, "doc" + os.path.splitext(name)[1].lower())
            fetch(src)
            r = subprocess.run([exe, f"-env:UserInstallation=file://{d}/profile", "--headless", "--norestore", "--convert-to", "pdf", "--outdir", d, src],
                               capture_output=True, text=True, timeout=180, env={**os.environ, "HOME": d})
            pdf = os.path.join(d, "doc.pdf")
            if not os.path.exists(pdf):
                raise RuntimeError("couldn’t make a preview" + (f": {r.stderr.strip()[-200:]}" if r.stderr.strip() else ""))
            os.replace(pdf, out)
    return out
