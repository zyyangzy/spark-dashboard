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
  document.title = T("Spark: your coding agents, on your own machines", "Spark：你的编程智能体，跑在你自己的机器上");
  $("#lang").textContent = zh ? "English" : "中文"; $("#lang").lang = zh ? "en" : "zh-CN";
  $$("[data-live]").forEach(e => e._draw?.());
}
$("#lang").onclick = () => { setLang(!zh); try { localStorage.setItem("spark-site-lang", zh ? "zh" : "en"); } catch {} hero.end(); };

// ---- 首屏：请求发出去，计划一步步完成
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
const pages = { 0: ["8420", () => review()], 1: ["8000", () => `<h3>Qwen3.8-27B</h3><p class="mut" style="margin:0">${T("An OpenAI-compatible endpoint. Point any client at this address.", "兼容 OpenAI 的接口，任何客户端填上这个地址就能用。")}</p><code>/v1/chat/completions</code>`], 2: ["6006", () => `<h3>TensorBoard</h3><svg class="sp" viewBox="0 0 100 40" preserveAspectRatio="none" style="width:100%;height:140px"><path d="M0 4C12 22 22 27 36 30S70 35 100 36"/></svg>`] };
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

// ---- 模型：上下文越长，KV 缓存越大（示意数值）
{ const r = $("#ctx"), C = [[32, 4], [64, 8], [128, 16], [256, 32]];
  r._draw = () => { const [k, g] = C[r.value], used = 29 + g + 6; $("#ck").textContent = k + "K"; r.style.setProperty("--p", r.value / 3 * 100 + "%"); r.setAttribute("aria-valuetext", k + "K"); $("#kg").textContent = g + " GB"; $(".m1").style.width = 29 / 1.1 + "%"; $(".mem .m2").style.width = g / 1.1 + "%"; $(".mem .m3").style.width = 6 / 1.1 + "%"; $("#fit").textContent = T(`Uses ${used} GB of the 110 GB free`, `占用 ${used} GB，共有 110 GB 可用`); };
  r.oninput = r._draw; }

let pref; try { pref = localStorage.getItem("spark-site-lang"); } catch {}
const q = new URLSearchParams(location.search).get("lang");
setLang((q || pref || navigator.language || "en").toLowerCase().startsWith("zh")); hero.idle();
new IntersectionObserver((x, o) => { if (x[0].isIntersecting) { o.disconnect(); hero.play(); } }, { threshold: .25 }).observe($("#hero"));
