// 主页：中英文切换 + 几个能点的产品窗口。没有 JS 时页面是完整的英文版（窗口停在最后的状态）。
const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => [...r.querySelectorAll(s)];
const still = matchMedia("(prefers-reduced-motion: reduce)");
document.documentElement.classList.add("js");

// ---- 语言：英文写在页面里，中文在 data-zh
let zh = false;
const T = (en, cn) => zh ? cn : en;
function setLang(on) {
  zh = on; document.documentElement.lang = zh ? "zh-CN" : "en";
  $$("[data-zh]").forEach(e => { e._en ??= e.innerHTML; e.innerHTML = zh ? e.dataset.zh : e._en; });
  $$("[data-zh-label]").forEach(e => { e._enl ??= e.getAttribute("aria-label"); e.setAttribute("aria-label", zh ? e.dataset.zhLabel : e._enl); });
  document.title = T("Spark: all your AI servers, in one place", "Spark：所有 AI 服务器，一个终端管好");
  $("#lang").textContent = zh ? "English" : "中文"; $("#lang").lang = zh ? "en" : "zh-CN";
  $$("[data-live]").forEach(e => e._draw?.());
}
$("#lang").onclick = () => { setLang(!zh); try { localStorage.setItem("spark-site-lang", zh ? "zh" : "en"); } catch {} hero.end(); };

// ---- Agents 窗口：请求发出去，计划一步步完成
const hero = {
  run: 0, steps: $$("#hero .h"), plan: $$("#hero .plan li"), box: $("#hero .in"),
  mark(n) { this.plan.forEach((l, i) => { l.className = i < n ? "done" : i === n ? "now" : ""; }); $("#pn").textContent = n; },
  idle() { this.box.classList.remove("on"); this.box.textContent = T("Ask anything, or describe a task…", "随便问，或者描述一个任务…"); },
  end() { this.run++; this.steps.forEach(e => e.classList.add("in")); this.mark(2); this.idle(); },
  async play() {
    if (still.matches) return this.end();
    const me = ++this.run, wait = ms => new Promise(r => setTimeout(r, ms)), ok = () => me === this.run;
    this.steps.forEach(e => e.classList.remove("in")); this.mark(-1); $("#pn").textContent = 0;
    const s = $("#hero .bub").textContent.trim(), n = zh ? 1 : 3; this.box.classList.add("on");
    for (let i = 0; i <= s.length; i += n) { if (!ok()) return; this.box.textContent = s.slice(0, i + n); await wait(zh ? 42 : 34); }
    await wait(350); if (!ok()) return; this.idle();
    const at = { 2: 0, 4: 1, 5: 2 };
    for (let i = 0; i < this.steps.length; i++) { if (!ok()) return; this.steps[i].classList.add("in"); if (i in at) this.mark(at[i]); await wait(i ? 720 : 500); }
    if (ok()) this.mark(2);
  }
};
$("#again").onclick = () => hero.play();
$$(".eng button").forEach(b => b.onclick = () => { $$(".eng button").forEach(x => x.setAttribute("aria-pressed", x === b)); $("#model").textContent = b.dataset.m; });

// ---- 审批
$$("[data-ask]").forEach(w => { const a = $(".acts", w), r = $(".res", w); let v = null;
  w._draw = () => { a.hidden = !!v; r.hidden = !v; if (v) $("span", r).textContent = v === "y" ? T("Allowed. The agent carries on.", "已允许，智能体继续干活。") : T("Denied. The agent looks for another way.", "已拒绝，智能体会换个办法。"); };
  a.onclick = e => { const b = e.target.closest("[data-a]"); if (b) { v = b.dataset.a; w._draw(); $("button", r).focus(); } }; $("button", r).onclick = () => { v = null; w._draw(); $("button", a).focus(); }; });

// ---- 任务：看得见的时候才往前走
{ const w = $("#job"); let p = 64, on = false;
  w._draw = () => { const ep = Math.min(10, Math.floor(p / 10) + 1); $$(".jp").forEach(e => e.textContent = p + "%"); $$(".jb").forEach(e => e.style.width = p + "%"); $$(".je").forEach(e => e.textContent = `${ep} / 10`); $("#jl").textContent = (.92 * Math.exp(-p / 46)).toFixed(3); const m = Math.max(1, Math.round((100 - p) * .7)); $$(".jt").forEach(e => e.textContent = T(`${m} min`, `${m} 分钟`)); };
  new IntersectionObserver(x => { on = x[0].isIntersecting; }, { threshold: .4 }).observe(w);
  setInterval(() => { if (on && !still.matches && !document.hidden && p < 97) { p++; w._draw(); } }, 1600); }

// ---- 端口：点 Forward 得到链接
$$("[data-fwd]").forEach(b => b.onclick = () => { const s = b.parentElement; b.hidden = true; $(".got", s).hidden = false; $(".got .pill", s).focus(); });
$$("[data-show]").forEach(b => b.onclick = () => page(+b.dataset.show));
const bars = (n, seed) => Array.from({ length: n }, (_, i) => `<i style="--v:${Math.round(10 + 84 * Math.abs(Math.sin(i * .41 + seed) * Math.sin(i * .13 + seed * 2)))}"></i>`).join("");
const pages = { 0: ["8420", () => review()], 1: ["8000", () => `<h3>Qwen3.6-35B-A3B</h3><p class="mut" style="margin:0">${T("An OpenAI-compatible endpoint. Point any client at this address.", "兼容 OpenAI 的接口，任何客户端填上这个地址就能用。")}</p><code>/v1/chat/completions</code>`], 2: ["6006", () => `<h3>TensorBoard</h3><svg class="sp" viewBox="0 0 100 40" preserveAspectRatio="none" style="width:100%;height:140px"><path d="M0 4C12 22 22 27 36 30S70 35 100 36"/></svg>`] };
let clip = 0, cur = 0, said = 0;
const review = () => `<h3>${T("Which bird is this?", "这是哪种鸟？")}</h3><div class="wave" aria-hidden="true">${bars(44, 1 + clip * .7)}</div><div class="two-b"><button data-v>${T("Wood thrush", "棕林鸫")}</button><button data-v>${T("Hermit thrush", "隐夜鸫")}</button></div><span class="mut num" aria-live="polite">${T(`${37 - said} clips left to check`, `还有 ${37 - said} 段要确认`)}</span>`;
function page(n) { cur = n; $("#wp").textContent = pages[n][0]; $("#rev").innerHTML = pages[n][1](); }
$("#rev")._draw = () => page(cur);
$("#rev").onclick = e => { const b = e.target.closest("[data-v]"); if (b) { const i = $$("[data-v]").indexOf(b); clip++; said = (said + 1) % 37; page(0); $$("[data-v]")[i].focus(); } };
$$("[data-copy]").forEach(b => b.onclick = async () => { try { await navigator.clipboard.writeText(b.dataset.copy); } catch { return; } const u = $("use", b), o = u.getAttribute("href"); u.setAttribute("href", "#i-check"); $("#say").textContent = T("Copied", "已拷贝"); setTimeout(() => { u.setAttribute("href", o); $("#say").textContent = ""; }, 1500); });

// ---- 文件：点地址定位，下面是预览
const looks = {
  deck: () => `<h4>${T("Accuracy by species", "各鸟种准确率")}</h4><div class="bars">${[[T("Wood thrush", "棕林鸫"), 96], [T("Veery", "棕夜鸫"), 93], [T("Hermit thrush", "隐夜鸫"), 88], [T("Robin", "旅鸫"), 97]].map(([n, v]) => `<div><span>${n}</span><span class="bar"><i style="width:${v}%"></i></span><span class="num">${v}%</span></div>`).join("")}</div>`,
  csv: () => `<pre>clip,guess,score\n0412.wav,wood_thrush,0.51\n0977.wav,hermit_thrush,0.54\n1203.wav,veery,0.49</pre>`,
  wav: () => `<div class="wave">${bars(40, 2.2)}</div>`, py: () => `<pre>model = BirdNet(classes=48)\nfor epoch in range(10):\n    loss = train(model, clips)\n    print(f"Epoch {epoch+1}/10")</pre>` };
function pick(k) { $$(".fr[data-k]").forEach(b => b.setAttribute("aria-pressed", b.dataset.k === k)); $("#look")._k = k; $("#look").innerHTML = looks[k](); }
$("#look")._draw = () => pick($("#look")._k || "deck"); $$("[data-k]").forEach(b => b.onclick = () => pick(b.dataset.k)); $$("[data-go]").forEach(b => b.onclick = () => pick(b.dataset.go));

// ---- 服务器：每块显卡的状态。m = 我的，u = 别人在用，f = 空闲
const ico = n => `<svg class="i" aria-hidden="true"><use href="#i-${n}"/></svg>`;
const SV = {
  lab: { n: "lab-server", g: "RTX 6000 Ada", gb: 48, c: [["m", 92, 41, "train.py"], ["m", 90, 41, "train.py"], ["u", 100, 46, "mira"], ["f", 0, 0], ["f", 0, 0], ["u", 87, 33, "jonas"], ["f", 0, 0], ["f", 0, 0]] },
  render: { n: "render-box", g: "RTX 4090", gb: 24, c: [["u", 98, 21, "blender"], ["f", 0, 0], ["f", 0, 0], ["m", 34, 9, "export.py"]] },
  attic: { n: "attic-pc", g: "RTX 3090", gb: 24, c: [["f", 0, 0], ["m", 61, 18, "embed.py"]] } };
const word = k => ({ m: T("Mine", "我的"), u: T("In use", "占用"), f: T("Available", "空闲") })[k], free = s => s.c.filter(c => c[0] === "f").length;
const avail = s => `<span class="chip ok num">${T(`${free(s)} of ${s.c.length} available`, `${s.c.length} 块中 ${free(s)} 块空闲`)}</span>`;
$("#hgp")._draw = () => { $("#hgp").innerHTML = [SV.lab, SV.render].map(s => `<div class="hs"><div class="row"><b>${s.n}</b>${avail(s)}</div><div class="gp n${s.c.length}">${s.c.map((c, i) => `<div class="${c[0]}"><small>GPU ${i}</small><b>${word(c[0])}</b><small class="num">${c[1]}%</small></div>`).join("")}</div></div>`).join(""); };
let sv = "lab";
$("#sv")._draw = () => { const s = SV[sv], mine = s.c.map((c, i) => [...c, i]).filter(c => c[0] === "m"); $("#svi").textContent = `${s.c.length} × ${s.g}`;
  $("#sv").innerHTML = `<div class="gc">${s.c.map((c, i) => `<div class="${c[0]}"><div class="row"><b class="grow">GPU ${i}</b><span class="st">${word(c[0])}</span></div><div class="bar"><i style="width:${c[2] / s.gb * 100}%"></i></div><div class="row num"><span class="grow">${c[2]} / ${s.gb} GB</span><span>${c[1]}%</span></div></div>`).join("")}</div><div class="pr"><b>${T("My processes", "我的进程")}</b>${mine.map(c => `<div class="row"><code>${c[3]}</code><span class="grow mut num">GPU ${c[4]} · ${c[2]} GB</span><button type="button" class="pill" data-end="${c[4]}" aria-label="${T("End", "结束")} ${c[3]}, GPU ${c[4]}">${T("End", "结束")}</button></div>`).join("") || `<div class="row mut">${T("Nothing of yours is running here.", "这台机器上没有你的进程。")}</div>`}</div>`; };
$("#svs").onclick = e => { const b = e.target.closest("button"); if (!b) return; sv = b.dataset.s; press("#svs", b); $("#sv")._draw(); };
$("#sv").onclick = e => { const b = e.target.closest("[data-end]"); if (!b) return; SV[sv].c[b.dataset.end] = ["f", 0, 0]; $("#sv")._draw(); $("#hgp")._draw(); ($("#sv [data-end]") || $("#svs [aria-pressed=true]")).focus(); };
function press(g, b) { $$("button", $(g)).forEach(x => x.setAttribute("aria-pressed", x === b)); }

// 首屏数字轻轻跳动（看得见时）
{ let on = false; new IntersectionObserver(x => { on = x[0].isIntersecting; }).observe($("#ovw")); const j = (id, v, d) => { $(id).textContent = Math.round(v + (Math.random() - .5) * d); };
  setInterval(() => { if (on && !still.matches && !document.hidden) { j("#lg", 78, 8); j("#lw", 71, 6); j("#lc", 21, 8); j("#ln", 48, 14); } }, 2000); }

// ---- 添加服务器
{ const w = $("#add"); let st = 0, run = 0;
  w._draw = () => { $("#addm").innerHTML = [T("Uses SSH. No root needed.", "走 SSH，不需要 root。"), T("Setting up a key…", "正在安装密钥…"), T("Looking for GPUs…", "正在查找显卡…"), `<span class="okt">${ico("check")}${T("Connected. 8 GPUs found.", "已连接，找到 8 块显卡。")}</span>`][st]; $("#addb").textContent = st === 3 ? T("Start Over", "重来") : T("Connect", "连接"); $("#addb").disabled = st === 1 || st === 2; };
  $("#addb").onclick = async () => { const me = ++run; if (st === 3) { st = 0; return w._draw(); } for (const n of [1, 2, 3]) { st = n; w._draw(); if (n < 3) await new Promise(r => setTimeout(r, still.matches ? 300 : 1000)); if (me !== run) return; } $("#addb").focus(); }; }

// ---- 快捷操作：关桌面，内存让出来
{ const w = $("#qa"), q = { d: true, s: false };
  w._draw = () => { $$(".tog", w).forEach(b => b.setAttribute("aria-checked", q[b.dataset.q])); $("#qd").textContent = q.d ? T("On", "已打开") : T("Off. Models get the memory.", "已关闭，内存让给模型"); $("#qs").textContent = q.s ? T("On", "已打开") : T("Off. The machine keeps running.", "已熄屏，机器照常运行"); const f = q.d ? 82 : 86; $("#qf").textContent = f + " GB"; $("#qb").style.width = f / 1.2 + "%"; };
  w.onclick = e => { const b = e.target.closest("[data-q]"); if (b) { q[b.dataset.q] = !q[b.dataset.q]; w._draw(); } }; }

// ---- 部署：选机器、算内存、上线后出现在右边（示意数值）
{ const w = $("#dep"), r = $("#ctx"), C = [[32, 2], [64, 4], [128, 8], [256, 16]], W = [["This Spark", 82, "这台机器"], ["lab-server · GPU 3", 48, "lab-server · GPU 3"], ["render-box · GPU 1", 24, "render-box · GPU 1"]];
  let at = 0, prog = -1, run = 0; const list = [["Qwen3.6-35B-A3B", 0]];
  const there = () => list.some(x => x[0] === "Qwen3.8-27B" && x[1] === at);
  w._draw = () => { const [k, g] = C[r.value], cap = W[at][1], used = 29 + g + 6, fits = used <= cap, big = Math.max(cap, used), name = T(W[at][0], W[at][2]);
    $("#ck").textContent = k + "K"; r.setAttribute("aria-valuetext", k + "K"); r.style.setProperty("--p", r.value / 3 * 100 + "%"); $("#kg").textContent = g + " GB";
    const m = $(".mem", w).children; [29, g, 6].forEach((v, i) => { m[i].style.width = v / big * 100 + "%"; });
    $("#fit").className = "grow num " + (fits ? "okt" : "badt"); $("#fit").innerHTML = prog >= 0 ? T(`Starting on ${name}…`, `正在 ${name} 上启动…`) : there() ? ico("check") + T(`Running on ${name}`, `正在 ${name} 上运行`) : fits ? ico("check") + T(`Fits. Uses ${used} of ${cap} GB.`, `放得下，占用 ${used} / ${cap} GB。`) : at === 1 ? T(`Needs ${used} GB, but this GPU has ${cap} GB. Try a shorter context.`, `需要 ${used} GB，这块显卡只有 ${cap} GB，把上下文调短一点。`) : T(`Needs ${used} GB, but this GPU has ${cap} GB. Try another machine.`, `需要 ${used} GB，这块显卡只有 ${cap} GB，换一台机器试试。`);
    $("#depb").disabled = !fits || prog >= 0; $("#depb").textContent = there() ? T("Stop", "停止") : T("Deploy", "部署"); r.disabled = prog >= 0; $$("#where button").forEach(b => { b.disabled = prog >= 0; });
    $("#rtl").innerHTML = list.map(([n, a]) => `<div class="row sw"><i class="dot"></i><span class="grow"><b>${n}</b><small>${T(W[a][0], W[a][2])}</small></span><span class="tag">vLLM</span></div>`).join("") + (prog >= 0 ? `<div class="row sw"><i class="spin"></i><span class="grow"><b>Qwen3.8-27B</b><small>${T("Loading weights", "正在载入权重")} · ${prog}%</small></span></div>` : ""); };
  r.oninput = w._draw; $("#where").onclick = e => { const b = e.target.closest("button"); if (b) { at = +b.dataset.w; press("#where", b); w._draw(); } };
  $("#depb").onclick = async () => { if (there()) { list.splice(list.findIndex(x => x[0] === "Qwen3.8-27B" && x[1] === at), 1); return w._draw(); } for (prog = 0; prog < 100; prog += 10) { w._draw(); await new Promise(f => setTimeout(f, still.matches ? 60 : 220)); } prog = -1; list.push(["Qwen3.8-27B", at]); w._draw(); $("#depb").focus(); }; }

// ---- 三种引擎
{ const w = $("#eng3"); let e = 0; const L = () => [[["qwen3.5:9b", "6.6 GB", T("Loaded", "已载入")], ["gemma4:12b", "8.1 GB", T("Ready", "就绪")], ["nomic-embed-text", "274 MB", T("Ready", "就绪")]], [["Qwen3.6-35B-A3B", "21.9 GB", T("Running", "运行中")], ["Qwen3.8-27B", "28.7 GB", T("Downloaded", "已下载")], ["Qwen3-ASR-1.7B", "4.1 GB", T("Downloaded", "已下载")]], [["Qwen3.8-Flash-Next", T("Built for one Spark", "为单台 Spark 优化"), T("Ready", "就绪")]]][e];
  w._draw = () => { $("#el").innerHTML = L().map(([n, s, t]) => `<div class="row sw">${ico("layers")}<span class="grow"><b>${n}</b><small class="num">${s}</small></span><span class="mut">${t}</span></div>`).join(""); };
  w.onclick = x => { const b = x.target.closest("[data-e]"); if (b) { e = +b.dataset.e; press("#eng3 .seg", b); w._draw(); } }; }

// ---- 断点续传
{ const w = $("#dl"); let p = 58, net = true, on = false;
  w._draw = () => { $("#dp").textContent = p + "%"; $("#db").style.width = p + "%"; $("#dg").textContent = `${(.699 * p).toFixed(1)} / 69.9 GB`; $("#dm").textContent = p >= 100 ? T("Done", "已完成") : net ? T("Downloading", "正在下载") : T("No network. Progress is kept.", "网络断开，进度已保留"); $("#dx").textContent = p >= 100 ? T("Start Over", "重来") : net ? T("Cut the Network", "断开网络") : T("Reconnect", "恢复网络"); };
  $("#dx").onclick = () => { if (p >= 100) { p = 12; net = true; } else net = !net; w._draw(); };
  new IntersectionObserver(x => { on = x[0].isIntersecting; }, { threshold: .4 }).observe(w); setInterval(() => { if (on && net && p < 100 && !still.matches && !document.hidden) { p++; w._draw(); } }, 900); }

// ---- 容器
$("#dk")._draw = () => $$("[data-ct]").forEach(b => { const on = b.dataset.ct === "1", n = $("b", b.parentElement).textContent; b.textContent = on ? T("Stop", "停止") : T("Start", "启动"); b.setAttribute("aria-label", b.textContent + " " + n); $(".dot", b.parentElement).classList.toggle("off", !on); });
$("#dk").onclick = e => { const b = e.target.closest("[data-ct]"); if (b) { b.dataset.ct = b.dataset.ct === "1" ? "0" : "1"; $("#dk")._draw(); } };

let pref; try { pref = localStorage.getItem("spark-site-lang"); } catch {}
const q = new URLSearchParams(location.search).get("lang");
setLang((q || pref || navigator.language || "en").toLowerCase().startsWith("zh")); hero.idle(); if (still.matches) hero.end();
new IntersectionObserver((x, o) => { if (x[0].isIntersecting) { o.disconnect(); hero.play(); } }, { threshold: .25 }).observe($("#hero"));
