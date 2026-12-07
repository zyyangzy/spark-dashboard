"""文件管理（spark_files）：都在临时目录里跑，废纸篓也指到临时目录。"""
import os, subprocess, sys, tempfile, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "dashboard"))
import spark_files as f


class Files(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.TemporaryDirectory(dir=os.path.expanduser("~/.cache")); self.d = os.path.realpath(self.t.name)
        self.env = os.environ.get("XDG_DATA_HOME"); os.environ["XDG_DATA_HOME"] = self.d + "/.data"
        os.makedirs(self.d + "/p/sub"); self.w("p/a.txt", "one"); self.w("p/.h", ""); self.w("p/sub/b 'x'.tar.gz", "zz")

    def tearDown(self):
        os.environ.pop("XDG_DATA_HOME") if self.env is None else os.environ.__setitem__("XDG_DATA_HOME", self.env)
        self.t.cleanup()

    def w(self, p, s):
        with open(os.path.join(self.d, p), "w") as h: h.write(s)

    def op(self, op, **k): return f.run("local", {"op": op, **k}, None)
    def names(self, p="p"): return sorted(os.listdir(os.path.join(self.d, p)))

    def test_list_locates_file_and_missing(self):
        r = self.op("list", path="p/a.txt", cwd=self.d)
        self.assertEqual((r["path"], r["select"], r["missing"]), (self.d + "/p", "a.txt", None))
        r = self.op("list", path="p/gone/x.pptx", cwd=self.d)
        self.assertEqual((r["path"], r["select"], r["missing"]), (self.d + "/p", None, self.d + "/p/gone/x.pptx"))

    def test_never_overwrites(self):
        self.op("copy", paths=[self.d + "/p/a.txt"], to=self.d + "/p")
        self.op("copy", paths=[self.d + "/p/sub/b 'x'.tar.gz"], to=self.d + "/p/sub")
        self.assertIn("a 2.txt", self.names()); self.assertIn("b 'x' 2.tar.gz", self.names("p/sub"))
        with self.assertRaises(ValueError): self.op("rename", path=self.d + "/p/a.txt", name="sub")
        with self.assertRaises(ValueError): self.op("rename", path=self.d + "/p/a.txt", name="../x")
        with self.assertRaises(ValueError): self.op("move", paths=[self.d + "/p"], to=self.d + "/p/sub")

    def test_trash_and_restore(self):
        for _ in range(2):
            self.w("p/a.txt", "one"); r = self.op("trash", paths=[self.d + "/p/a.txt", self.d + "/p/sub"] if not _ else [self.d + "/p/a.txt"]); r0 = r if not _ else r0
        self.assertEqual(self.names(), [".h"])
        self.op("restore", items=r0["items"]); self.assertEqual(self.names(), [".h", "a.txt", "sub"])
        with self.assertRaises(ValueError): self.op("restore", items=r["items"])     # 原位置已有同名文件
        with self.assertRaises(ValueError): self.op("restore", items=[{"trash": self.d, "name": "p", "path": "/tmp/x"}])
        for p in ("/", "~", os.path.dirname(os.path.expanduser("~"))):
            with self.assertRaises(ValueError): self.op("trash", paths=[p])
            with self.assertRaises(ValueError): self.op("delete", paths=[p])

    def test_find(self):
        self.assertEqual([x["rel"] for x in self.op("find", path=self.d + "/p", q="TAR")["entries"]], ["sub/b 'x'.tar.gz"])

    def test_upload_script(self):
        for n in (1, 2):
            r = subprocess.run(["bash", "-c", f.upload_script(self.d + "/p", "a.txt"), "x", "5"], input=b"newer", capture_output=True)
            self.assertEqual(r.stdout.decode().strip(), f"{self.d}/p/a {n + 1}.txt", r.stderr)
        self.assertNotEqual(subprocess.run(["bash", "-c", f.upload_script(self.d + "/p", "cut"), "x", "9"], input=b"newer", capture_output=True).returncode, 0)
        self.assertEqual(self.names(), [".h", "a 2.txt", "a 3.txt", "a.txt", "sub"]); self.assertEqual(os.path.getsize(self.d + "/p/a.txt"), 3)


if __name__ == "__main__":
    unittest.main()
