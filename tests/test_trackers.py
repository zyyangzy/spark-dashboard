"""后台任务自动追踪：从命令里认任务、从输出里认进度、合并成卡片（会起几个几秒钟的小进程，不联网、不用模型）。

运行：python3 -m unittest discover -s tests -v
"""
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp(prefix="spark-trk-")
os.environ["SPARK_AGENTS_STATE"] = os.path.join(TMP, "state")
os.environ["SPARK_TRK_GRACE"] = "0.3"
os.makedirs(os.environ["SPARK_AGENTS_STATE"], exist_ok=True)
sys.path.insert(0, os.path.join(HERE, "..", "dashboard"))
import agent_hist as H  # noqa: E402
import agents_server as A  # noqa: E402


def tearDownModule():
    shutil.rmtree(TMP, ignore_errors=True)


class Find(unittest.TestCase):
    def one(self, cmd, out="", **kw):
        js = A.trk_find(cmd, out, "/w", **kw)
        self.assertEqual(len(js), 1, js)
        return js[0]

    def test_sources(self):
        j = self.one("cd /x && nohup python train.py --lr 1 > logs/a.log 2>&1 & echo $!", "4321\n")
        self.assertEqual((j["log"], j["pid"], j["title"]), ("/x/logs/a.log", 4321, "train.py"))
        self.assertEqual(self.one("sbatch run.sh", "Submitted batch job 77")["slurm"], "77")
        self.assertEqual(self.one("tmux new-session -d -s exp1 'python a.py'")["tmux"], "exp1")
        self.assertEqual(self.one("docker run -d --name dl img hf download x", "a" * 64)["docker"], "dl")
        j = self.one("python t.py | tee r.txt", "Command running in background with ID: b1. Output is being written to: /t/b1.output. You", bg=True, desc="Run it")
        self.assertEqual((j["out"], j["log"], j["title"]), ("/t/b1.output", "/w/r.txt", "Run it"))
        self.assertEqual(self.one("/usr/bin/bash -lc 'python a.py > a.log 2>&1 &'")["log"], "/w/a.log")   # Codex 的写法

    def test_several(self):
        js = A.trk_find("for s in 1 2 3; do python t.py --seed $s > s$s.log 2>&1 & done", "", "/w")
        self.assertEqual([j["log"] for j in js], ["/w/s1.log", "/w/s2.log", "/w/s3.log"])
        js = A.trk_find("for a in x y; do systemd-run --user --unit=r-$a ./go $a; done", "Running as unit: r-x.service; invocation ID: 1\nRunning as unit: r-y.service; invocation ID: 2", "/w")
        self.assertEqual([j["unit"] for j in js], ["r-x.service", "r-y.service"])

    def test_not_jobs(self):
        for c in ("make 2>&1 | tail -3", "a && b", "echo 'x &'", "cat <<EOF\nfoo &\nEOF", "a & b & wait", "git commit -m \"R & D\" &>/dev/null",
                  "systemd-run --user --on-active=90 systemctl restart x"):
            self.assertEqual(A.trk_find(c, "", "/w"), [], c)

    def test_wait_and_service(self):
        out = "Output is being written to: /t/o"
        for c in ("until grep -q done a.log; do sleep 5; done", "while ! curl -s x; do sleep 1; done", "tail -f a.log", "docker wait dl",
                  "for i in $(seq 60); do curl x && break; sleep 5; done"):
            self.assertTrue(self.one(c, out, bg=True).get("wait"), c)
        self.assertFalse(self.one("for f in *.wav; do ./conv $f; done", out, bg=True).get("wait"))
        for c in ("python -m http.server 80", "npm run dev", "ssh -N -L 1:a:1 h", "uvicorn app:x", "python agents_server.py"):
            self.assertTrue(self.one(c, out, bg=True).get("service"), c)
        self.assertFalse(self.one("python train.py", out, bg=True).get("service"))


class Auto(unittest.TestCase):
    def test_progress(self):
        a = H._auto
        x = a("Epoch 3/10 loss: 0.52\n 50%|#####     | 100/200 [00:01<00:01]\n")
        self.assertEqual((x["kind"], x["label"], x["cur"], x["total"], x["pct"], x["metric"]["value"]), ("train", "epoch", 3, 10, .25, .52))
        x = a("[12/48] Building CXX object\n")
        self.assertEqual((x["kind"], x["pct"]), ("batch", .25))
        self.assertEqual(a("processed 30 of 60 files\n")["pct"], .5)
        x = a("Downloading model  37.5% 3.1MB/s\n")
        self.assertEqual((x["kind"], x["pct"]), ("percent", .375))

    def test_not_progress(self):
        for t in ("2026/12/07 started\n", "GPU util 97%\n", "see /a/1/2\n", "listening on 127.0.0.1/8\n", "HTTP 200\n", "", "ratio 16/9\n"):
            self.assertIsNone(H._auto(t).get("pct"), t)


class Session:
    ephemeral, target, engine, acct, model = False, "local", "claude", "", None

    def __init__(self):
        self.id = uuid.uuid4().hex[:12]
        self.native_id, self.cwd = "n" + self.id, TMP
        self.procs = []
        A.sessions[self.id] = self

    def say(self, text):
        A.trk_observe(self, {"type": "spark_user", "text": text})

    def bash(self, cmd, desc="", hist=False):
        """像 Claude 的 run_in_background 一样真的跑起来，并发出同样的事件。"""
        tid = "toolu_" + uuid.uuid4().hex[:8]
        out = os.path.join(TMP, tid + ".output")
        with open(out, "w") as f:
            p = subprocess.Popen(["bash", "-c", cmd], stdout=f, stderr=f, cwd=TMP, start_new_session=True)
        self.procs.append(p)
        h = {"spark_history": True} if hist else {}
        A.trk_observe(self, {**h, "type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash", "id": tid, "input": {"command": cmd, "description": desc, "run_in_background": True}}]}})
        A.trk_observe(self, {**h, "type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": tid, "content": f"Command running in background with ID: x. Output is being written to: {out}. You will"}]}})
        return tid, p

    def cards(self):
        return [A.trk_public(t) for t in A.trackers.values() if t["sid"] == self.id]


class Cards(unittest.TestCase):
    def setUp(self):
        A.trackers.clear(), A.trk_pending.clear(), A.trk_muted.clear()
        self.s = Session()

    def tearDown(self):
        for p in self.s.procs:
            if p.poll() is None:
                os.killpg(p.pid, 9)
            p.wait()

    def settle(self):
        time.sleep(.5)
        A.trk_admit()

    def test_one_request_one_card(self):
        self.s.say("训练三个模型")
        self.s.bash("echo Epoch 2/4 loss=0.5; sleep 30", "Train alpha")
        self.settle()
        self.s.bash("echo '[5/10] x'; sleep 30", "Encode beta")
        self.s.bash("until false; do sleep 1; done", "Wait for alpha")
        self.s.bash("true", "Quick thing")
        self.s.bash("python3 -m http.server 0", "Preview")
        self.settle()
        cs = self.s.cards()
        self.assertEqual(len(cs), 1)
        v = cs[0]["view"]
        self.assertEqual((v["tpl"], v["cur"], v["total"], v["pct"]), ("group", 0, 2, .375))
        self.assertEqual(sorted(r["title"] for r in v["rows"]), ["Encode beta", "Preview", "Train alpha"])
        self.assertEqual(cs[0]["bars"][0]["kind"], "percent")   # 旧版 app 也能画

    def test_unrelated_request_new_card(self):
        self.s.say("train alpha")
        self.s.bash("sleep 30 # resnet50", "Train resnet50 classifier")
        self.settle()
        self.s.say("继续")
        self.s.bash("sleep 31 # resnet50", "Evaluate resnet50")
        self.settle()
        self.assertEqual(len(self.s.cards()), 1)
        self.s.say("另外帮我下载字幕")
        self.s.bash("cat <(sleep 32)", "Fetch movie subtitles")
        self.settle()
        self.assertEqual(len(self.s.cards()), 2)

    def test_generic_and_result(self):
        self.s.say("x")
        tid, p = self.s.bash("echo hello there; sleep 1.2; echo bye; exit 3", "Odd job")
        self.settle()
        c = self.s.cards()[0]
        self.assertEqual((c["state"], c["view"]["tpl"], c["view"]["line"], c["title"]), ("running", "run", "hello there", "Odd job"))
        p.wait()
        A.trk_observe(self.s, {"type": "system", "subtype": "task_notification", "tool_use_id": tid, "status": "failed"})
        time.sleep(1)
        self.assertEqual(self.s.cards()[0]["state"], "failed")

    def test_history_and_old_app(self):
        self.s.say("x")
        self.s.bash("sleep 30", "Old", hist=True)
        self.settle()
        self.assertEqual(self.s.cards(), [])
        tid, _ = self.s.bash("sleep 30", "New")
        for _ in range(3):   # 还没更新的 app 点了"追踪"：不重复建
            A.track_start({"sid": self.s.id, "tool": tid, "command": "sleep 30"})
        self.settle()
        self.assertEqual(len(self.s.cards()), 1)

    def test_stop_tracking_sticks(self):
        self.s.say("x")
        self.s.bash("sleep 30", "A")
        self.settle()
        A.track_edit(self.s.cards()[0]["id"], "remove")
        self.s.bash("sleep 30", "B")
        self.settle()
        self.assertEqual(self.s.cards(), [])

    def test_shell_background(self):
        self.s.say("x")
        log = os.path.join(TMP, "plain.log")
        cmd = f"(echo 1/8 files; sleep 30) > {log} 2>&1 &"
        self.s.procs.append(subprocess.Popen(["bash", "-c", cmd + " wait"], start_new_session=True))
        A.trk_observe(self.s, {"method": "item/completed", "params": {"item": {"type": "commandExecution", "id": "c1", "status": "completed", "exitCode": 0,
                                                                              "command": f"/bin/bash -lc '{cmd}'", "aggregatedOutput": "", "cwd": TMP}}})
        self.settle()
        c = self.s.cards()[0]
        self.assertEqual((c["state"], c["view"]["pct"]), ("running", .125))
        os.killpg(self.s.procs[-1].pid, 9)
        time.sleep(.2)
        A.trk_poll(list(A.trackers.values()))
        self.assertEqual(self.s.cards()[0]["state"], "ended")

    def test_migrate(self):
        t = A.trk_migrate({"id": "a", "target": "local", "cwd": "/w", "state": "done", "title": "T", "created": 1, "source": {"log": "/x"},
                           "bars": [{"id": f"b{i}", "kind": k, "label": k, "regex": "x"} for i, k in enumerate(["metric", "fraction", "fraction", "alive"])],
                           "values": {"b1": {"cur": 4, "total": 4}, "b0": {"value": 2}}})
        p = A.trk_public(t)
        self.assertEqual((p["state"], p["view"]["pct"], p["view"]["metric"]["value"], len(t["jobs"][0]["bars"])), ("done", 1, 2, 2))


if __name__ == "__main__":
    unittest.main()
