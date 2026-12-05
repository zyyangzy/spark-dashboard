"""vLLM 部署：配方来源、镜像选择、失败原因判断与自动修正、硬件规则（纯函数，不碰 Docker / 网络）。

运行：python3 -m unittest discover -s tests -v
"""
import json
import os
import sys
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "dashboard"))
import server as S  # noqa: E402

FIX = os.path.join(HERE, "fixtures")
GIB = 2 ** 30


def fixture(name):
    with open(os.path.join(FIX, name)) as f:
        return f.read()


QWEN4_REPO = "Qwen/Qwen4-35B-A3B-FP8"
QWEN4_CFG = {"architectures": ["Qwen4MoeForConditionalGeneration"], "model_type": "qwen4_moe",
             "text_config": {"layer_types": ["linear_attention"] * 3 + ["full_attention"], "num_attention_heads": 16,
                             "num_key_value_heads": 2, "head_dim": 256, "num_hidden_layers": 40,
                             "mtp_num_hidden_layers": 1, "max_position_embeddings": 1048576},
             "quantization_config": {"quant_method": "fp8"}}
QWEN3_CFG = {"architectures": ["Qwen3ForCausalLM"], "model_type": "qwen3"}

# 两个镜像能力的子集（真实探测结果里的条目）
NGC_CAPS = {"archs": ["Qwen3ForCausalLM", "Qwen3_5MoeForConditionalGeneration", "LlamaForCausalLM"],
            "tool": ["hermes", "qwen3_coder", "llama3_json"], "reasoning": ["qwen3", "deepseek_r1"],
            "model_types": ["qwen3", "llama", "mystery"],
            "args": ["--kv-cache-dtype", "--enable-prefix-caching", "--no-enable-prefix-caching", "--trust-remote-code",
                     "--tool-call-parser", "--enable-auto-tool-choice", "--reasoning-parser", "--speculative-config",
                     "--attention-config", "--max-num-seqs"]}
Q4_CAPS = {"archs": NGC_CAPS["archs"] + ["Qwen4MoeForConditionalGeneration", "Qwen4ExpMTP"],
           "tool": NGC_CAPS["tool"] + ["qwen4"], "reasoning": NGC_CAPS["reasoning"] + ["qwen4"],
           "model_types": NGC_CAPS["model_types"], "args": NGC_CAPS["args"] + ["--disable-flashinfer-autotune"]}
NGC = {"ref": "nvcr.io/nvidia/vllm:26.10-py3", "tags": ["nvcr.io/nvidia/vllm:26.10-py3"], "id": "sha256:ngc",
       "created": 1792611729, "ngc": True, "size": 1}
Q4 = {"ref": "vllm/vllm-openai:qwen4", "tags": ["vllm/vllm-openai:qwen4"], "id": "sha256:q4",
      "created": 1796301484, "ngc": False, "size": 1}
CAPS = {"sha256:ngc": NGC_CAPS, "sha256:q4": Q4_CAPS}


def caps_of(im):
    return CAPS.get(im["id"])


def pick(cfg, imgs=(NGC, Q4), **kw):
    with mock.patch.object(S, "image_inspect", return_value=None):
        return S.vllm_pick_image(cfg, imgs=list(imgs), caps_of=caps_of, **kw)


# ---- 真实日志里的行（今天 Qwen4 部署失败的三次 + 成功启动的日志） ----
LOG_ARCH = """(APIServer pid=1) INFO 12-04 03:10:02 [utils.py:300] non-default args: {'model_tag': 'Qwen/Qwen4-35B-A3B-FP8'}
(APIServer pid=1) Traceback (most recent call last):
(APIServer pid=1)   File "/usr/local/lib/python3.12/dist-packages/transformers/models/auto/configuration_auto.py", line 1360, in from_pretrained
(APIServer pid=1)     config_class = CONFIG_MAPPING[config_dict["model_type"]]
(APIServer pid=1) KeyError: 'qwen4_moe'
(APIServer pid=1) During handling of the above exception, another exception occurred:
(APIServer pid=1) ValueError: The checkpoint you are trying to load has model type `qwen4_moe` but Transformers does not recognize this architecture. This could be because of an issue with the checkpoint, or because your version of Transformers is out of date.
"""
LOG_KERNEL = """\x1b[0;36m(EngineCore pid=206)\x1b[0m \x1b[32mINFO\x1b[0m 12-04 05:20:01 [model_runner.py:422] Loading model from scratch...
(EngineCore pid=206) ERROR 12-04 05:21:12 [core.py:1102] EngineCore failed to start.
(EngineCore pid=206) ERROR 12-04 05:21:12 [core.py:1102] RuntimeError: QSA NVFP4 on SM12x requires cake_qsa_nvfp4 kernel sources
(MainProcess pid=1) RuntimeError: Engine core initialization failed. See root cause above. Failed core proc(s): {}
"""
LOG_MEMORY = """(EngineCore pid=206) INFO 12-04 05:40:15 [gpu_worker.py:1233] Free memory on device (107.20/120.22 GiB) on startup. Desired GPU memory utilization is (0.6, 72.13 GiB). Actual usage is 71.89 GiB for consumed memory (weights + non-torch), 1.56 GiB for peak activation.
(EngineCore pid=206) ERROR 12-04 05:40:17 [core.py:1102] ValueError: Cannot auto-fit max_model_len: not enough GPU memory available to serve even a single token. Try to increase it with `--gpu-memory-utilization`.
(MainProcess pid=1) RuntimeError: Engine core initialization failed. See root cause above. Failed core proc(s): {}
"""
LOG_OK = """(EngineCore pid=206) INFO 12-04 05:59:32 [default_loader.py:570] Loading weights took 131.72 seconds
Loading safetensors checkpoint shards:  42% Completed | 14/33 [00:12<00:40,  2.13s/it]
(EngineCore pid=206) INFO 12-04 06:02:15 [gpu_worker.py:1233] Free memory on device (107.55/120.22 GiB) on startup. Desired GPU memory utilization is (0.8, 96.17 GiB). Actual usage is 71.89 GiB for consumed memory (weights + non-torch), 1.56 GiB for peak activation.
(EngineCore pid=206) INFO 12-04 06:02:17 [kv_cache_utils.py:1218] GPU KV cache size: 1,937,900 tokens
"""


class OfficialRecipe(unittest.TestCase):
    def setUp(self):
        self.readme = fixture("qwen4-35b-a3b-fp8.README.md")
        self.base = json.loads(fixture("recipes.vllm.ai-Qwen4-35B-A3B.json"))
        self.hw = json.loads(fixture("recipes.vllm.ai-Qwen4-35B-A3B-hw-rtx_pro_6000.json"))
        self.calls = []

    def get(self, path):
        self.calls.append(path)
        if path.startswith("/Qwen/Qwen4-35B-A3B.json?hardware=rtx_pro_6000&variant=default"):
            return self.hw
        return None

    def test_readme_has_no_serve_command(self):
        toks, env, src, _ = S._readme_serve(self.readme)
        self.assertEqual((toks, src), ([], None))

    def test_ids_follow_readme_link_then_repo_and_base(self):
        ids = S.official_ids(QWEN4_REPO, self.readme)
        self.assertEqual(ids[0], "Qwen/Qwen4-35B-A3B")
        self.assertIn(QWEN4_REPO, ids)
        self.assertEqual(S.official_ids("RedHatAI/Foo-27B-FP8-dynamic")[-1], "RedHatAI/Foo-27B")

    def test_pick_fp8_variant_single_gpu_blackwell(self):
        r = S.official_pick(self.base, QWEN4_REPO, QWEN4_CFG, self.get)
        self.assertEqual((r["variant"], r["exact"], r["hardware"]), ("default", True, "rtx_pro_6000"))
        self.assertEqual(r["image"], "vllm/vllm-openai:qwen4")
        self.assertEqual(r["env"], {"VLLM_USE_RUST_FRONTEND": "1"})
        self.assertEqual((r["tool"], r["reasoning"]), ("qwen4", "qwen4"))
        items = S.args_items(r["argv"])
        self.assertEqual(S.arg_get(items, "--kv-cache-dtype"), "nvfp4")
        self.assertIs(S.arg_get(items, "--trust-remote-code"), True)
        self.assertIn("mtp", S.arg_get(items, "--speculative-config"))
        self.assertNotIn(QWEN4_REPO, r["argv"])  # vllm serve <模型> 已去掉
        self.assertNotIn("dgx_spark_gb10", " ".join(self.calls))  # 这个配方没列 DGX Spark：不去问

    def test_pick_bf16_variant_by_repo(self):
        asked = []

        def get(path):
            asked.append(path)
            return {**self.hw, "variant": "bf16", "argv": ["vllm", "serve", "Qwen/Qwen4-35B-A3B", "--trust-remote-code"]}
        r = S.official_pick(self.base, "Qwen/Qwen4-35B-A3B", {}, get)
        self.assertEqual((r["variant"], r["exact"], r["argv"]), ("bf16", True, ["--trust-remote-code"]))
        self.assertIn("variant=bf16", asked[0])

    def test_precision_match_when_repo_is_not_a_listed_variant(self):
        cfg = {"quantization_config": {"quant_method": "fp8"}}
        self.assertEqual(S.model_precision(cfg, "someone/Qwen4-35B-A3B-FP8-requant"), "fp8")
        self.assertEqual(S.model_precision({}, "x/Model-NVFP4"), "nvfp4")
        self.assertEqual(S.model_precision({}, "x/Model"), "bf16")


class ImageChoice(unittest.TestCase):
    def test_registry_support_wins(self):
        r = pick(QWEN4_CFG)
        self.assertEqual((r["image"], r["why"], r["local"]), (Q4["ref"], "registry", True))

    def test_ngc_preferred_when_both_support(self):
        self.assertEqual(pick(QWEN3_CFG)["image"], NGC["ref"])

    def test_tool_parser_breaks_ties(self):
        r = pick({"architectures": ["Qwen3ForCausalLM"]}, want_tool="qwen4")
        self.assertEqual(r["image"], Q4["ref"])

    def test_official_image_when_nothing_local_supports_it(self):
        r = pick({"architectures": ["Qwen5ForCausalLM"]}, official={"image": "vllm/vllm-openai:qwen5"})
        self.assertEqual((r["image"], r["why"], r["local"]), ("vllm/vllm-openai:qwen5", "official", False))

    def test_third_party_official_image_is_not_used_automatically(self):
        r = pick({"architectures": ["Qwen5ForCausalLM"]}, official={"image": "someone/custom-vllm:1"})
        self.assertEqual(r["image"], S.VLLM_LATEST)
        self.assertTrue(any("not an official vLLM image" in n for n in r["notes"]))

    def test_readme_image(self):
        r = pick({"architectures": ["Qwen5ForCausalLM"]}, readme_text="docker run vllm/vllm-openai:v0.40.0 ...")
        self.assertEqual((r["image"], r["why"]), ("vllm/vllm-openai:v0.40.0", "readme"))

    def test_latest_fallback(self):
        r = pick({"architectures": ["Qwen5ForCausalLM"]})
        self.assertEqual((r["image"], r["why"]), (S.VLLM_LATEST, "latest"))

    def test_transformers_backend_level(self):
        r = pick({"architectures": ["MysteryForCausalLM"], "model_type": "mystery"})
        self.assertEqual((r["image"], r["why"]), (NGC["ref"], "transformers"))

    def test_exclude_tried_images(self):
        r = pick(QWEN4_CFG, exclude={Q4["ref"]})
        self.assertNotEqual(r["image"], Q4["ref"])

    def test_explicit_recipe_image_is_kept_but_warned(self):
        r = pick(QWEN4_CFG, image=NGC["ref"])
        self.assertEqual((r["image"], r["why"]), (NGC["ref"], "recipe"))
        self.assertTrue(any(n.startswith("warn:") for n in r["notes"]))

    def test_no_local_images(self):
        r = pick(QWEN4_CFG, imgs=())
        self.assertEqual((r["why"], r["local"]), ("default", False))


class Classify(unittest.TestCase):
    def test_arch(self):
        self.assertEqual(S.classify_failure(LOG_ARCH)[0], "arch")

    def test_kernel_root_cause_not_generic_line(self):
        code, line = S.classify_failure(LOG_KERNEL)
        self.assertEqual(code, "kernel")
        self.assertIn("QSA NVFP4 on SM12x", line)
        self.assertFalse(line.startswith("(EngineCore"))

    def test_memory(self):
        self.assertEqual(S.classify_failure(LOG_MEMORY)[0], "memory")

    def test_successful_log_is_not_an_error(self):
        self.assertEqual(S.classify_failure(LOG_OK)[0], "unknown")

    def test_argparse_errors(self):
        self.assertEqual(S.classify_failure("vllm serve: error: unrecognized arguments: --disable-flashinfer-autotune")[0], "bad_arg")
        log = "vllm serve: error: argument --tool-call-parser: invalid choice: 'qwen4' (choose from hermes, qwen3_coder)"
        self.assertEqual(S.classify_failure(log)[0], "bad_choice")

    def test_util_high_and_oom(self):
        log = "ValueError: Free memory on device (10.2/120.22 GiB) on startup is less than desired GPU memory utilization (0.8, 96.17 GiB)."
        self.assertEqual(S.classify_failure(log)[0], "util_high")
        self.assertEqual(S.classify_failure("", {"OOMKilled": True})[0], "oom")

    def test_mem_report_and_phase(self):
        rep = S.parse_mem_report(LOG_OK)
        self.assertAlmostEqual(rep["non_kv"], 73.45, places=2)
        self.assertEqual((rep["free"], rep["total"]), (107.55, 120.22))
        self.assertEqual(S.log_phase(LOG_OK.split("\n")[1]), ("loading", 42))
        self.assertEqual(S.log_phase(LOG_OK)[0], "warmup")


def state(args, gpu_mem=0.6, **kw):
    return {"model": QWEN4_REPO, "name": "vllm-x", "image": Q4["ref"], "tried": [], "task": "chat",
            "recipe": {"gpu_mem": gpu_mem, "args": args, "max_len": None, "max_num_seqs": 8, **kw}}


class Fixes(unittest.TestCase):
    MEM = (int(120.22 * GIB), int(110 * GIB))  # 失败的容器退出后：可用 110 GiB

    def test_memory_raises_budget_to_measured_need(self):
        st = state("--kv-cache-dtype fp8")
        code, line = S.classify_failure(LOG_MEMORY)
        out = S.deploy_fix(code, line, LOG_MEMORY, st, Q4_CAPS, QWEN4_CFG, mem=self.MEM)
        self.assertEqual(out["fix"]["code"], "gpu_mem")
        self.assertGreater(st["recipe"]["gpu_mem"], (71.89 + 1.56) / 120.22)
        self.assertLessEqual(st["recipe"]["gpu_mem"], 0.8)

    def test_memory_explains_when_impossible(self):
        st = state("", gpu_mem=0.6)
        with mock.patch.object(S, "mem_users", return_value=["Qwen/Other"]):
            out = S.deploy_fix("memory", "Cannot auto-fit", LOG_MEMORY, st, Q4_CAPS, QWEN4_CFG,
                               mem=(int(120.22 * GIB), int(60 * GIB)))
        self.assertNotIn("fix", out)
        self.assertEqual(out["info"]["kind"], "memory")
        self.assertGreaterEqual(out["info"]["need_gb"], 74)
        self.assertEqual(out["info"]["using"], ["Qwen/Other"])

    def test_util_high_lowers_budget(self):
        log = "ValueError: Free memory on device (80.0/120.0 GiB) on startup is less than desired GPU memory utilization (0.8, 96 GiB)."
        st = state("", gpu_mem=0.8)
        out = S.deploy_fix("util_high", log, log, st, Q4_CAPS, QWEN4_CFG, mem=(120 * GIB, 100 * GIB))
        self.assertEqual(out["fix"]["code"], "gpu_mem")
        self.assertLess(st["recipe"]["gpu_mem"], 80 / 120)

    def test_kernel_switches_nvfp4_kv_to_fp8(self):
        st = state("--kv-cache-dtype nvfp4 --attention-config.indexer_kv_dtype fp8")
        code, line = S.classify_failure(LOG_KERNEL)
        out = S.deploy_fix(code, line, LOG_KERNEL, st, Q4_CAPS, QWEN4_CFG)
        self.assertEqual(out["fix"], {"code": "kv_dtype", "from": "nvfp4", "to": "fp8"})
        self.assertIn("--kv-cache-dtype fp8", st["recipe"]["args"])
        self.assertIn("--attention-config.indexer_kv_dtype fp8", st["recipe"]["args"])

    def test_unrecognized_flag_dropped_but_tool_flags_kept(self):
        st = state("--disable-flashinfer-autotune --enable-auto-tool-choice --tool-call-parser qwen4")
        line = "vllm serve: error: unrecognized arguments: --disable-flashinfer-autotune --enable-auto-tool-choice"
        out = S.deploy_fix("bad_arg", line, line, st, NGC_CAPS, QWEN4_CFG)
        self.assertEqual(out["fix"], {"code": "drop", "flag": "--disable-flashinfer-autotune"})
        self.assertIn("--enable-auto-tool-choice --tool-call-parser qwen4", st["recipe"]["args"])

    def test_bad_tool_parser_replaced_not_dropped(self):
        st = state("--enable-auto-tool-choice --tool-call-parser qwen4")
        line = "error: argument --tool-call-parser: invalid choice: 'qwen4' (choose from hermes, qwen3_coder)"
        with mock.patch.object(S, "vllm_tool_parser", return_value="qwen3_coder") as vtp:
            out = S.deploy_fix("bad_choice", line, line, st, NGC_CAPS, QWEN4_CFG)
        self.assertEqual(vtp.call_args.kwargs["avoid"], {"qwen4"})
        self.assertEqual(out["fix"], {"code": "tool_parser", "from": "qwen4", "to": "qwen3_coder"})
        self.assertIn("--enable-auto-tool-choice", st["recipe"]["args"])

    def test_arch_switches_image(self):
        st = state("")
        st["image"] = NGC["ref"]
        with mock.patch.object(S, "_next_image", return_value=Q4["ref"]):
            out = S.deploy_fix("arch", "", LOG_ARCH, st, NGC_CAPS, QWEN4_CFG)
        self.assertEqual(out["fix"], {"code": "image", "from": NGC["ref"], "to": Q4["ref"]})
        self.assertEqual((st["image"], st["tried"]), (Q4["ref"], [NGC["ref"]]))

    def test_arch_without_alternative_explains(self):
        with mock.patch.object(S, "_next_image", return_value=None), \
                mock.patch.object(S, "official_recipe", return_value={"image": "vllm/vllm-openai:qwen4"}):
            out = S.deploy_fix("arch", "", LOG_ARCH, state(""), NGC_CAPS, QWEN4_CFG)
        self.assertEqual(out["info"], {"kind": "arch", "arch": "Qwen4MoeForConditionalGeneration", "image": "vllm/vllm-openai:qwen4"})

    def test_remote_code_needs_owner_consent(self):
        # 执行模型自带代码必须由所有者在配方里打开，自愈不会替你加 --trust-remote-code
        st = state("")
        self.assertIsNone(S.deploy_fix("remote_code", "", "", st, Q4_CAPS, QWEN4_CFG))
        self.assertNotIn("--trust-remote-code", " ".join(str(x) for x in st.get("args") or []))

    def test_replace_commits_after_health_check(self):
        # 新容器通过健康检查后，即使记录实测内存失败，也只记提醒：旧容器删掉、新容器保留，不回滚
        st = state("", fixes=[])
        st.update(cid="new-ctr", fixes=[], replace={"id": "old-ctr", "moved": True, "old_name": "vllm-x-old-1"})
        with mock.patch.object(S, "docker"), mock.patch.object(S, "_remove_ctr") as rm, \
                mock.patch.object(S, "_deploys_save"), mock.patch.object(S, "parse_mem_report", return_value={"non_kv": 3.0}), \
                mock.patch.object(S, "_write_json", side_effect=OSError("disk full")), mock.patch.object(S, "_read_json", return_value={}):
            S._deploy_ready(st, "")
            S._deploy_failed(st, "error", "late bookkeeping error")
        rm.assert_called_once_with("old-ctr")
        self.assertEqual((st["step"], st["cid"], st["committed"]), ("ready", "new-ctr", True))
        self.assertTrue(any("memory record" in w for w in st["warnings"]))

    def test_start_failure_rollback_frees_name_and_restores_old(self):
        # 新容器建好、启动失败：id 已登记，回滚删掉它、旧容器改回原名并重新启动
        st = state("", fixes=[])
        st.update(cid=None, replace={"id": "old-ctr", "moved": True, "old_name": "vllm-x-old-1", "was_running": True})
        calls = []

        def docker(method, path, body=None, timeout=None):
            calls.append((method, path))
            if path.startswith("/containers/create"):
                return {"Id": "new-ctr"}
            if path == "/containers/new-ctr/start":
                raise RuntimeError("port is already allocated")
            if path == "/containers/vllm-x/json":
                return {"Id": "new-ctr"}
            if path == "/containers/old-ctr/json":
                return {"State": {"Running": True}}
            return {}
        with mock.patch.object(S, "docker", side_effect=docker), mock.patch.object(S, "_deploys_save"):
            with self.assertRaises(RuntimeError):
                S._create_named({}, "vllm-x", created=lambda i: S._dset(st, cid=i))
            self.assertEqual(st["cid"], "new-ctr")
            S._replace_restore(st)
        self.assertIn(("DELETE", "/containers/new-ctr?force=1"), calls)
        self.assertIn(("POST", "/containers/old-ctr/rename?name=vllm-x"), calls)
        self.assertTrue(st["replace"].get("restored"))
        self.assertNotIn("restore_error", st["replace"])

    def test_restore_failure_is_reported(self):
        st = state("", fixes=[])
        st.update(cid=None, name="vllm-x", replace={"id": "old-ctr", "moved": True, "old_name": "vllm-x-old-1", "was_running": True})

        def docker(method, path, body=None, timeout=None):
            if "rename" in path:
                raise RuntimeError("Conflict: name in use")
            raise RuntimeError("no such container")
        with mock.patch.object(S, "docker", side_effect=docker):
            S._replace_restore(st)
        v = S.deploy_view(st)
        self.assertIn("Conflict", v["restore_error"])
        self.assertEqual(v["old_name"], "vllm-x-old-1")

    def test_active_deploys_reserve_ports(self):
        # 部署甲还在拉镜像（端口 8000 还没有容器）：乙不能再拿到 8000
        with mock.patch.dict(S._deploys, {"vllm-a": {"step": "pulling", "port": 8000}}, clear=True), \
                mock.patch.object(S, "containers", return_value=[]), mock.patch("socket.socket") as sk:
            sk.return_value.__enter__.return_value.connect_ex.return_value = 1
            self.assertEqual(S.free_port(), 8001)
            with mock.patch.object(S, "_deploys_save"), mock.patch.object(S.threading, "Thread"):
                st = S.deploy_start("org/b", "vllm-b", 8000, {"args": ""}, {"image": {"image": "img", "why": "x"}, "task": "chat"})
            self.assertEqual(st["port"], 8001)
            S._deploys["vllm-a"]["step"] = "failed"  # 结束了：端口释放
            self.assertEqual(S.free_port(), 8000)

    def test_read_only_share_gets_no_deploy_logs(self):
        data = [{"name": "m", "deploy": {"step": "failed", "error": {"code": "oom", "detail": "x", "log": "secret line"}}}]
        out = S.scrub_logs(data)
        self.assertEqual(out[0]["deploy"]["error"], {"code": "oom", "detail": "x"})
        self.assertIn("log", data[0]["deploy"]["error"])  # 原对象不变
        with mock.patch.object(S, "shares", return_value=[{"id": "ro", "perms": ["view"]}, {"id": "mg", "perms": ["view", "manage"]}]):
            self.assertEqual((S.share_can_see_logs("ro"), S.share_can_see_logs("mg"), S.share_can_see_logs("gone")), (False, True, False))

    def test_unknown_has_no_fix(self):
        self.assertIsNone(S.deploy_fix("unknown", "boom", "boom", state(""), Q4_CAPS, QWEN4_CFG))


class HardwareAndImageRules(unittest.TestCase):
    def test_nvfp4_kv_on_sm12x(self):
        items = S.args_items("--kv-cache-dtype nvfp4 --attention-backend FLASHMLA")
        fixes = S.hw_adapt(items, (12, 1))
        self.assertEqual(S.items_text(items), "--kv-cache-dtype fp8")
        self.assertEqual([f["flag"] for f in fixes], ["--kv-cache-dtype", "--attention-backend"])

    def test_other_gpus_unchanged(self):
        items = S.args_items("--kv-cache-dtype nvfp4")
        self.assertEqual(S.hw_adapt(items, (10, 0)), [])
        self.assertEqual(S.items_text(items), "--kv-cache-dtype nvfp4")

    def test_image_adapt_drops_unknown_flags_and_parsers(self):
        items = S.args_items("--disable-flashinfer-autotune --no-enable-prefix-caching --enable-auto-tool-choice "
                             "--tool-call-parser qwen4 --reasoning-parser qwen4")
        fixes = S.image_adapt(items, NGC_CAPS, "chat")
        self.assertEqual(S.items_text(items), "--no-enable-prefix-caching --enable-auto-tool-choice --tool-call-parser qwen4")
        self.assertEqual([f["flag"] for f in fixes], ["--disable-flashinfer-autotune", "--reasoning-parser"])

    def test_unknown_caps_means_no_checks(self):
        items = S.args_items("--anything 1")
        self.assertEqual(S.image_adapt(items, None, "chat"), [])

    def test_tool_guarantee_with_image_lacking_parser(self):
        with mock.patch.object(S, "vllm_tool_parser", return_value="hermes"), mock.patch.object(S, "gpu_cc", return_value=(12, 1)):
            eff, fixes = S.deploy_args(QWEN4_REPO, {"args": "--tool-call-parser qwen4 --kv-cache-dtype nvfp4"}, "chat", NGC_CAPS)
        items = S.args_items(eff["args"])
        self.assertEqual(S.arg_get(items, "--tool-call-parser"), "hermes")
        self.assertIs(S.arg_get(items, "--enable-auto-tool-choice"), True)
        self.assertEqual(S.arg_get(items, "--kv-cache-dtype"), "fp8")
        self.assertEqual(S.cmd_tools_ok(eff["args"].split(), "chat", set(NGC_CAPS["tool"]))[0], True)

    def test_guess_rules(self):
        self.assertEqual(S.guess_rule("Qwen/Qwen4-35B-A3B-FP8"), ("qwen4", "qwen4"))
        self.assertEqual(S.guess_rule("someone/my-finetune", "qwen4_moe"), ("qwen4", "qwen4"))
        self.assertIsNone(S.guess_rule("someone/my-finetune", "brandnew"))
        self.assertEqual(S._guess_flags("someone/my-finetune"), ("hermes", None))


class Entrypoints(unittest.TestCase):
    def test_serve_cmd(self):
        self.assertEqual(S.serve_cmd(["vllm", "serve"], ["m", "--x"]), {"Cmd": ["m", "--x"]})
        self.assertEqual(S.serve_cmd(["/opt/nvidia/nvidia_entrypoint.sh"], ["m"]), {"Cmd": ["vllm", "serve", "m"]})
        self.assertEqual(S.serve_cmd([], ["m"]), {"Cmd": ["vllm", "serve", "m"]})
        self.assertEqual(S.serve_cmd(["/bin/bash", "-c"], ["m"]), {"Entrypoint": ["vllm", "serve"], "Cmd": ["m"]})

    def test_serve_split_both_forms(self):
        hand = ["Qwen/Qwen4-35B-A3B-FP8", "--host", "0.0.0.0", "--served-model-name", "Qwen/Qwen4-35B-A3B-FP8"]
        model, rest = S.serve_split(hand, ["vllm", "serve"])
        self.assertEqual(model, QWEN4_REPO)
        self.assertEqual(S.arg_get(S.args_items(rest), "--served-model-name"), QWEN4_REPO)
        self.assertEqual(S.serve_split(["vllm", "serve", "a/b", "--port", "8000"], ["/opt/nvidia/nvidia_entrypoint.sh"])[0], "a/b")
        self.assertEqual(S.serve_split(["--model", "a/b"], ["vllm", "serve"])[0], "a/b")
        self.assertEqual(S.serve_split(["vllm serve a/b --x"])[0], "a/b")

    def test_body_restart_policy_and_entrypoint(self):
        body = S._vllm_body("a/b", {"gpu_mem": 0.5, "args": "--trust-remote-code"}, 8001, "vllm/vllm-openai:x",
                            entry=["vllm", "serve"])
        self.assertEqual(body["HostConfig"]["RestartPolicy"], {"Name": "no"})
        self.assertEqual(body["Cmd"][0], "a/b")
        self.assertNotIn("Entrypoint", body)


if __name__ == "__main__":
    unittest.main()
