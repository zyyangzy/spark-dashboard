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
$("#lang").onclick = () => { setLang(!zh); try { localStorage.setItem("spark-site-lang", zh ? "zh" : "en"); } catch {} };

const ico = n => `<svg class="i" aria-hidden="true"><use href="#${n.startsWith("g-") ? n : "i-" + n}"/></svg>`;
const ENG = { claude: "Claude Code", codex: "Codex", antigravity: "Antigravity" };

// ---- 场景：进入视野时从头放一遍（k = 0…n），可以重播；减少动态效果时直接停在最后
function scene(id, n, ms, draw) {
  const w = $(id), s = { k: n, n, run: 0 };
  s.draw = w._draw = () => draw(s.k, s); w.dataset.live = "";
  s.stop = () => { s.run++; s.k = n; s.draw(); };
  s.play = async () => { const me = ++s.run; if (still.matches) return s.stop(); for (let k = 0; k <= n; k++) { s.k = k; s.draw(); await new Promise(r => setTimeout(r, typeof ms === "function" ? ms(k) : ms)); if (me !== s.run) return; } };
  $("[data-again]", w)?.addEventListener("click", () => { s.reset?.(); s.play(); });
  new IntersectionObserver((x, o) => { if (x[0].isIntersecting) { o.disconnect(); s.play(); } }, { threshold: .35 }).observe($(".stage", w));
  return s;
}

// ---- 同一个对话，换人回答
{ const base = [
    ["claude", "Train the classifier on the new recordings.", "用新录音训练分类器。", "Done, at 94% accuracy. It still mixes up wood thrush and hermit thrush.", "训练完成，准确率 94%。棕林鸫和隐夜鸫还是会弄混。"],
    ["codex", "Why does it mix up those two?", "为什么会弄混这两种？", "The clips are cut at 3 seconds, which drops the end of the hermit thrush’s song. I’ve changed the loader to keep 5.", "录音只截了 3 秒，隐夜鸫叫声的结尾被切掉了。我把加载脚本改成保留 5 秒。"],
    ["antigravity", "Make me a page to check the unsure ones.", "做个页面，让我确认拿不准的那些。", "It’s ready, with 37 clips. Each one plays for 5 seconds, to match the change Codex made.", "做好了，一共 37 段。每段播放 5 秒，和 Codex 的改动一致。"]];
  const more = {
    claude: ["claude", "Train it again with my answers.", "用我的答案再训练一次。", "Training now, with your 37 answers from the review page and the 5-second clips.", "开始训练了，用上了审核页里你的 37 个答案，还有 5 秒的录音。"],
    codex: ["codex", "Can you check the page’s export?", "帮我检查一下页面的导出。", "Antigravity’s export skipped clips with no answer. I’ve fixed that and added a test.", "Antigravity 写的导出会漏掉没有回答的录音。我修好了，还加了测试。"],
    antigravity: ["antigravity", "Show the accuracy on the page too.", "页面上也显示准确率。", "Added. It reads the 94% from Claude’s training log, and updates after each run.", "加上了。94% 是从 Claude 的训练日志里读的，每次训练后会更新。"] };
  let extra = [], sel = "antigravity";
  const box = $("#talk");
  const s = scene("#together", 6, k => k % 2 ? 1300 : k ? 1900 : 500, (k, s) => {
    const turns = [...base, ...extra]; if (k < s.n) sel = base[Math.min(2, Math.max(0, Math.ceil(k / 2) - 1))][0]; else if (s.last !== s.n && !extra.length) sel = "antigravity"; s.last = k;
    box.innerHTML = turns.map((t, i) => { const u = i > 2 || k > i * 2, a = i > 2 ? !t.wait : k > i * 2 + 1; return u ? `<div class="bub">${T(t[1], t[2])}</div><div class="ans"><div class="who">${ico("g-" + t[0])}<b>${ENG[t[0]]}</b></div>${a ? `<p>${T(t[3], t[4])}</p>` : `<p class="mut think">${T("Thinking…", "思考中…")}</p>`}</div>` : ""; }).join("");
    box.scrollTop = box.scrollHeight; $$(".eng button").forEach(b => b.setAttribute("aria-pressed", b.dataset.g === sel)); $("#duoin").textContent = T(`Message ${ENG[sel]}…`, `发消息给 ${ENG[sel]}…`); });
  s.reset = () => { extra = []; };
  $$(".eng button").forEach(b => b.onclick = async () => { const g = b.dataset.g; s.stop(); sel = g; if (extra.some(t => t[0] === g)) return s.draw(); const t = [...more[g]]; t.wait = true; extra.push(t); s.draw(); await new Promise(r => setTimeout(r, still.matches ? 200 : 1200)); t.wait = false; s.draw(); }); }

// ---- 拆分合并：每个色块是对话里的一段，合并时飞到自己的话题里
{ const P = { d: ["Recordings", "录音数据"], m: ["Model and experiments", "模型与实验"], r: ["Review page", "审核页"], x: ["Left out", "未纳入"] };
  const C = [["claude", "Train the classifier", "训练分类器", [["x", "Set up CUDA", "配置 CUDA"], ["m", "First model", "第一版模型"], ["d", "Clean the clips", "清理录音"]]],
    ["codex", "The loader is slow", "加载太慢", [["d", "Faster loading", "加快加载"], ["m", "Batch size", "批大小"]]],
    ["claude", "Thrushes get mixed up", "两种鸫弄混", [["m", "Why it happens", "原因分析"], ["d", "5-second clips", "改成 5 秒"]]],
    ["antigravity", "A page to check clips", "确认录音的页面", [["r", "Page layout", "页面布局"], ["x", "Update Node", "升级 Node"]]],
    ["codex", "Unsure clips", "拿不准的录音", [["r", "Shortcuts", "快捷键"], ["m", "Confidence score", "置信度"]]],
    ["antigravity", "May recordings", "五月的录音", [["d", "Import May", "导入五月"], ["r", "Export answers", "导出答案"]]]];
  const segs = C.flatMap((c, i) => c[3].map((s, j) => ({ id: `${i}-${j}`, c: i, k: s[0], en: s[1], cn: s[2] })));
  let st = 0, run = 0; const w = $("#merge"); w.dataset.live = "";   // 0 之前，1–3 进行中，4 完成
  const seg = s => `<span class="sg ${s.k}" data-sg="${s.id}">${T(s.en, s.cn)}</span>`;
  w._draw = () => { const done = st === 4;
    $("#mgn").textContent = done ? T("3 chats, one per topic", "3 个对话，每个话题一个") : T("6 chats, 3 agents", "6 个对话，3 家智能体");
    $("#mgr").innerHTML = done ? ["d", "m", "r", "x"].map(k => { const l = segs.filter(s => s.k === k), n = new Set(l.map(s => s.c)).size; return `<div class="mr ${k === "x" ? "lo" : ""}"><div class="row"><b class="grow">${T(...P[k])}</b><small class="mut num">${k === "x" ? T("setup, not the project", "环境配置，与项目无关") : T(`from ${n} chats`, `来自 ${n} 个对话`)}</small></div><div class="sgs">${l.map(seg).join("")}</div></div>`; }).join("")
      : C.map((c, i) => `<div class="mr"><div class="row">${ico("g-" + c[0])}<b class="grow el">${T(c[1], c[2])}</b></div><div class="sgs">${segs.filter(s => s.c === i).map(seg).join("")}</div></div>`).join("");
    const steps = [["Split chats into topics", "按话题拆分对话"], ["Group parts by topic", "按话题归组"], ["Check against your requirements", "对照要求自检"]];
    $("#mgs").innerHTML = done ? `<div class="rep"><small class="mono">PROJECT_REPORT.md</small><h4>${T("A classifier for bird calls", "鸟鸣分类器")}</h4><p>${T("Longer clips fixed most of the confusion between wood thrush and hermit thrush.", "把录音截得更长之后，棕林鸫和隐夜鸫的混淆大多解决了。")}</p><table><tr><th>${T("Clip length", "录音长度")}</th><th>${T("Accuracy", "准确率")}</th></tr><tr><td>${T("3 seconds", "3 秒")}</td><td>94%</td></tr><tr><td>${T("5 seconds", "5 秒")}</td><td>97%</td></tr></table></div><div class="okt">${ico("check")}${T("Recordings and model kept apart, as you asked", "按你的要求，录音和模型分开了")}</div><button type="button" class="pill" data-mg>${T("Start Over", "重来")}</button>`
      : `<b class="big-t">${T("Split & Merge", "拆分合并")}</b><div class="req"><small class="mut">${T("Your requirements", "你的要求")}</small><p>${T("Keep the recordings and the model in separate chats.", "录音和模型分成两个对话。")}</p></div><div class="stp" role="status">${steps.map((x, i) => `<div class="row ${i + 1 > st ? "mut" : ""}">${i + 1 < st ? `<span class="okt">${ico("check")}</span>` : i + 1 === st ? `<i class="spin"></i>` : `<i class="dot off"></i>`}${T(...x)}</div>`).join("")}</div>${st ? "" : `<p class="mut">${T("One chat for each topic. The originals go to the Archive.", "每个话题一个对话，原对话移到归档。")}</p><button type="button" class="pill p" data-mg>${T("Split & Merge 6 Chats", "拆分合并 6 个对话")}</button>`}`; };
  const fly = () => { const old = Object.fromEntries($$("[data-sg]", w).map(e => [e.dataset.sg, e.getBoundingClientRect()])); w._draw(); if (still.matches) return; $$("[data-sg]", w).forEach((e, i) => { const a = old[e.dataset.sg], b = e.getBoundingClientRect(); e.animate([{ transform: `translate(${a.x - b.x}px, ${a.y - b.y}px)` }, { transform: "none" }], { duration: 850, delay: i * 22, easing: "cubic-bezier(.32,.72,0,1)", fill: "backwards" }); }); };
  const go = async () => { const me = ++run; for (st = 1; st < 4; st++) { w._draw(); await new Promise(r => setTimeout(r, still.matches ? 150 : 900)); if (me !== run) return; } st = 4; fly(); };
  w.onclick = async e => { if (!e.target.closest("[data-mg]")) return; if (st === 4) { run++; st = 0; fly(); } else await go(); $("[data-mg]", w)?.focus({ preventScroll: true }); }; }

// ---- 审批
$$("[data-ask]").forEach(w => { const a = $(".acts", w), r = $(".res", w); let v = null;
  w._draw = () => { a.hidden = !!v; r.hidden = !v; if (v) $("span", r).textContent = v === "y" ? T("Allowed. The agent carries on.", "已允许，智能体继续干活。") : T("Denied. The agent looks for another way.", "已拒绝，智能体会换个办法。"); };
  a.onclick = e => { const b = e.target.closest("[data-a]"); if (b) { v = b.dataset.a; w._draw(); $("button", r).focus(); } }; $("button", r).onclick = () => { v = null; w._draw(); $("button", a).focus(); }; });

// ---- 任务：命令一跑起来，右边自己出现卡片
{ const J = [["claude", "Train for 10 epochs", "训练 10 轮", "nohup python train.py &", "lab-server"], ["codex", "Encode the May recordings", "编码五月的录音", "./encode.sh may/ &", "render-box"], ["antigravity", "Serve the review page", "启动审核页", "python review.py &", "lab-server"]];
  let p = 64, on = false;
  const s = scene("#jobs", 6, 800, k => {
    $("#jc").innerHTML = J.map((j, i) => `<div class="jr ${k > i * 2 ? "" : "off"}"><div class="row">${ico("g-" + j[0])}<b class="grow">${ENG[j[0]]}</b><small class="mut">${j[4]}</small></div><code>${j[3]}</code></div>`).join("");
    const f = Math.round(3120 + (p - 64) * 90), m = Math.max(1, Math.round((100 - p) * .7)), body = [
      `<div class="bar"><i style="width:${p}%"></i></div><div class="row mut num"><span class="grow">${T("Epoch", "轮次")} ${Math.min(10, Math.floor(p / 10) + 1)} / 10 · ${T("loss", "损失")} ${(.92 * Math.exp(-p / 46)).toFixed(3)}</span><span>${T(`${m} min left`, `剩 ${m} 分钟`)}</span></div>`,
      `<div class="bar"><i style="width:${f / 84}%"></i></div><div class="row mut num"><span class="grow">${f.toLocaleString("en")} / 8,400 ${T("files", "个文件")}</span><span>${Math.round(f / 84)}%</span></div>`,
      `<div class="row mut"><span class="grow">${T("Running", "运行中")}</span><span class="num">8420</span></div>`];
    $("#jl2").innerHTML = J.map((j, i) => k > i * 2 + 1 ? `<div class="jk ${k === i * 2 + 2 && k < 6 ? "pop" : ""}"><div class="row"><i class="dot"></i><b class="grow el">${T(j[1], j[2])}</b>${ico("g-" + j[0])}</div>${body[i]}</div>` : `<div class="jk ph0"></div>`).join(""); });
  new IntersectionObserver(x => { on = x[0].isIntersecting; }).observe($("#jobs .stage"));
  setInterval(() => { if (on && s.k === s.n && !still.matches && !document.hidden && p < 97) { p++; s.draw(); } }, 1800); }

// ---- 链接：127.0.0.1 自动换成 https
scene("#links", 2, k => k ? 1200 : 1600, k => {
  $("#lkl").innerHTML = `<div class="u0 ${k ? "gone" : ""}"><code>http://127.0.0.1:8420</code><small class="mut">${T("Opens only on lab-server", "只有 lab-server 能打开")}</small></div>` + (k === 1 ? `<div class="row mut"><i class="spin"></i>${T("Forwarding…", "正在转发…")}</div>` : k === 2 ? `<div class="u1"><div class="row"><span class="path grow el">https://spark.example.ts.net:8420</span></div><small class="okt">${ico("check")}${T("Opens on your phone, Mac and tablet", "手机、Mac、平板都能打开")}</small></div>` : "");
  $("#links .web").classList.toggle("dim", k < 2); });

// ---- 部署失败自己修
scene("#heal", 5, k => k % 2 ? 1500 : 1300, k => {
  const A = [[T("This engine image doesn’t support the model.", "这个引擎镜像不支持该模型。"), T("Switched to a newer image", "换成较新的镜像")], [T("Not enough memory for the context cache.", "内存不够放上下文缓存。"), T("Raised the memory budget from 36% to 42%", "内存预算从 36% 提高到 42%")]];
  const row = (n, st, a, b) => `<div class="at"><span class="ai ${st}">${st === "ok" ? ico("check") : st === "run" ? `<i class="spin"></i>` : n}</span><span class="grow"><b>${a}</b>${b ? `<small>${b}</small>` : ""}</span></div>`;
  let h = ""; for (let i = 0; i < 2; i++) { if (k >= i * 2 + 1) h += row(i + 1, "no", A[i][0], `${T("Fixed:", "已修正：")} ${A[i][1]}`); else if (k === i * 2) h += row(i + 1, "run", T("Starting…", "正在启动…")); }
  if (k === 4) h += row(3, "run", T("Starting…", "正在启动…")); if (k === 5) h += row(3, "ok", T("Running", "运行中"), T("These settings are saved for next time", "这套设置已保存，下次直接用"));
  $("#hll").innerHTML = h; });

// ---- 端口：点 Forward 得到链接
$$("[data-fwd]").forEach(b => b.onclick = () => { const s = b.parentElement; b.hidden = true; $(".got", s).hidden = false; $(".got .pill", s).focus(); });
const bars = (n, seed) => Array.from({ length: n }, (_, i) => `<i style="--v:${Math.round(10 + 84 * Math.abs(Math.sin(i * .41 + seed) * Math.sin(i * .13 + seed * 2)))}"></i>`).join("");
let clip = 0, said = 0;
const review = () => `<h3>${T("Which bird is this?", "这是哪种鸟？")}</h3><div class="wave" aria-hidden="true">${bars(44, 1 + clip * .7)}</div><div class="two-b"><button data-v>${T("Wood thrush", "棕林鸫")}</button><button data-v>${T("Hermit thrush", "隐夜鸫")}</button></div><span class="mut num" aria-live="polite">${T(`${37 - said} clips left to check`, `还有 ${37 - said} 段要确认`)}</span>`;
$("#rev")._draw = () => { $("#rev").innerHTML = review(); };
$("#rev").onclick = e => { const b = e.target.closest("[data-v]"); if (b) { const i = $$("[data-v]").indexOf(b); clip++; said = (said + 1) % 37; $("#rev")._draw(); $$("[data-v]")[i].focus(); } };
$$("[data-copy]").forEach(b => b.onclick = async () => { try { await navigator.clipboard.writeText(b.dataset.copy); } catch { return; } const u = $("use", b), o = u.getAttribute("href"); u.setAttribute("href", "#i-check"); $("#say").textContent = T("Copied", "已拷贝"); setTimeout(() => { u.setAttribute("href", o); $("#say").textContent = ""; }, 1500); });

// ---- 服务器：每块显卡的状态。m = 我的，u = 别人在用，f = 空闲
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
setLang((q || pref || navigator.language || "en").toLowerCase().startsWith("zh"));
