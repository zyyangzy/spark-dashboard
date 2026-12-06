/* ==== Spark Glass：GPU 渲染的玻璃（WebGL）====
   一个铺满窗口、位于所有内容后面的画布，在 GPU 上同时画出：
   ① 环境背景（程序生成的柔和色带 + 光斑 + 细颗粒，深浅色各一套）
   ② 每块玻璃板：平板玻璃（不是凸透镜）。圆角矩形的有向距离场 → 面内均匀磨砂 + 着色，
      最外一圈很窄的侧面有一点折射，顶面边缘一条细亮线（左上 / 右下两个对角更亮），往里一点一条极淡的底面边线，
      很软的环境投影。
   网页内容（文字、按钮）仍是普通 DOM，放在玻璃板上面；玻璃板元素本身变成透明（html.glass-gl .gl-on）。
   事件驱动：只在滚动 / 窗口或玻璃板尺寸变化 / DOM 变化 / 主题变化 / 过渡与动画进行中时排帧（每帧只比较几十个矩形，
   变了才重画），静止时不跑 requestAnimationFrame；页面隐藏时停。
   没有 WebGL、减弱透明度、增强对比时不启用，回到 CSS 玻璃。
   每页在引入前设置 window.GLASS_CFG = { panes: [{ sel, tint, kind }], clipTop(): 数字 }。 */
(() => {
  const CFG = window.GLASS_CFG;
  if (!CFG) return;
  const mqRT = matchMedia("(prefers-reduced-transparency: reduce)"), mqHC = matchMedia("(prefers-contrast: more)");
  if (mqRT.matches || mqHC.matches || new URLSearchParams(location.search).get("glass") === "css") return;
  // 内嵌（同源 iframe）：按它在父窗口里的位置画背景，和外面的背景接上；拿不到就不启用
  let host = null;
  if (window.top !== window) { try { host = window.frameElement; if (!host || !window.parent.document) return; } catch { return; } }

  const cv = document.createElement("canvas");
  cv.id = "glass-gl"; cv.setAttribute("aria-hidden", "true");
  // CFG.scroll：页面会滚动（Dashboard）。画布不再固定在窗口上，而是放在文档里、跟内容一起由合成器滚动 ——
  // 玻璃画在"文档坐标"里，快速滑动时玻璃和上面的文字始终在同一层里一起移动，不会错位；
  // 画布比窗口上下各多出 M，滚出这个余量才挪位置重画。背景也在文档坐标里（上下镜像重复）。
  const SCROLL = !!CFG.scroll && !host;
  let wrap = null, Y0 = 0, M = 0;
  if (SCROLL) {
    wrap = document.createElement("div");
    wrap.style.cssText = "position:absolute;left:0;top:0;right:0;bottom:0;overflow:hidden;z-index:-1;pointer-events:none;";
    cv.style.cssText = "position:absolute;left:0;top:0;width:100%;pointer-events:none;";
    wrap.appendChild(cv);
  } else cv.style.cssText = "position:fixed;inset:0;width:100vw;height:100vh;z-index:-1;pointer-events:none;";
  const gl = cv.getContext("webgl", { alpha: false, antialias: false, premultipliedAlpha: false });
  if (!gl) return;
  const MAXP = 24;

  const VS = `attribute vec2 a; void main(){ gl_Position = vec4(a, 0., 1.); }`;
  const FS = `
precision highp float;
uniform vec2 uRes; uniform float uDpr; uniform vec2 uOff; uniform vec2 uView;
uniform int uN; uniform vec4 uR[${MAXP}]; uniform vec4 uO[${MAXP}];
uniform float uDark; uniform float uClip;
uniform vec3 uBase; uniform vec3 uC0; uniform vec3 uC1; uniform vec3 uC2; uniform vec3 uC3; uniform vec3 uBand;

float hash(vec2 p){ return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }
float g(vec2 q, vec2 c, float r){ vec2 d = (q - c) / r; return exp(-dot(d, d)); }
// 环境背景：q 是虚拟视口里的 CSS 像素坐标（内嵌时加上 iframe 的偏移）
vec3 bg(vec2 q){
  vec2 v = uView; float s = min(v.x, v.y);
  q.y = v.y - abs(mod(q.y, 2. * v.y) - v.y);   // 往下滚：背景上下镜像重复，连续不断
  vec3 col = uBase;
  col = mix(col, uC0, g(q, vec2(.06, .08) * v, .62 * s) * .7);
  col = mix(col, uC1, g(q, vec2(.97, .94) * v, .58 * s) * .6);
  col = mix(col, uC2, g(q, vec2(.72, .02) * v, .5 * s) * .55);
  col = mix(col, uC3, g(q, vec2(.3, 1.02) * v, .48 * s) * .45);
  // 两条斜向的柔和光带：给玻璃"可以折射的东西"，边缘弯曲才看得出来
  vec2 u = q / s;
  float w1 = sin(u.x * 2.1 + sin(u.y * 1.7 + .6) * 1.4 - u.y * 1.3);
  float w2 = sin(u.x * 1.3 - u.y * 2.4 + sin(u.x * 2.2) * .9 + 2.);
  col = mix(col, uBand, smoothstep(.55, 1., w1) * .32);
  col = mix(col, uC2, smoothstep(.7, 1., w2) * .12);
  return col;
}
float sdRR(vec2 p, vec2 b, float r){ vec2 q = abs(p) - b + r; return length(max(q, 0.)) + min(max(q.x, q.y), 0.) - r; }

void main(){
  vec2 px = vec2(gl_FragCoord.x, uRes.y - gl_FragCoord.y) / uDpr;   // 本窗口的 CSS 像素，左上为原点
  vec2 q = px + uOff;
  vec3 col = bg(q);
  // 先算所有玻璃板的投影（叠在背景上）
  float shade = 0.;
  for (int i = 0; i < ${MAXP}; i++) {
    if (i >= uN) break;
    vec4 R = uR[i]; vec4 O = uO[i];
    vec2 c = R.xy + R.zw * .5, b = R.zw * .5;
    float ds = sdRR(px - c - vec2(0., 10.), b - 4., O.x);
    float dc = sdRR(px - c - vec2(0., 1.5), b, O.x);
    float a = O.z > .5 ? smoothstep(uClip - 30., uClip + 10., px.y) : 1.;
    shade = max(shade, a * (exp(-max(ds, 0.) / 30.) * .32 + exp(-max(dc, 0.) / 1.4) * .14) * step(0., sdRR(px - c, b, O.x)));
  }
  col *= 1. - shade * mix(.12, .45, uDark);
  // 再画最上面的那块玻璃
  for (int i = ${MAXP - 1}; i >= 0; i--) {
    if (i >= uN) continue;
    vec4 R = uR[i]; vec4 O = uO[i];
    vec2 c = R.xy + R.zw * .5, b = R.zw * .5;
    vec2 p = px - c;
    float d = sdRR(p, b, O.x);
    if (d > 1.) continue;
    float e = .5;
    vec2 n = normalize(vec2(sdRR(p + vec2(e, 0.), b, O.x) - sdRR(p - vec2(e, 0.), b, O.x),
                            sdRR(p + vec2(0., e), b, O.x) - sdRR(p - vec2(0., e), b, O.x)) + 1e-5);
    // 平板玻璃，有厚度：表面是平的（面内均匀磨砂，没有凸透镜那种越靠边越弯），
    // 只有最外一圈 ~4px 的"侧面"把背景折一点进来；顶面边缘一条 1px 的亮线，往里 3px 再有一条很淡的底面边线。
    float din = -d;
    float side = 1. - smoothstep(0., 4., din);
    vec2 off = n * side * 6.;
    vec3 acc = vec3(0.);
    for (int k = 0; k < 8; k++) {
      float fk = float(k);
      float ang = fk * 2.39996, rr = sqrt((fk + .5) / 8.) * 22.;
      acc += bg(q + off + vec2(cos(ang), sin(ang)) * rr);
    }
    vec3 gcol = acc / 8.;
    vec3 tint = mix(vec3(1.), vec3(.07, .072, .08), uDark);
    gcol = mix(gcol, tint, O.y);
    // 侧面：比面内略亮一点点（光在玻璃侧面里多走了一段）
    gcol += side * mix(.0, .015, uDark);
    // 顶面边缘的亮线：左上和右下两个对角更亮（Liquid Glass 的高光方式），其它方向只有很淡的一圈
    vec2 L = normalize(vec2(-.6, -.8));
    float ln = abs(dot(n, L));
    float rim = 1. - smoothstep(.0, 1.2, din);
    gcol += rim * (mix(.03, .045, uDark) + pow(ln, 3.) * mix(.2, .2, uDark));
    // 底面的边：往里 3px 的一条极淡的线，读出"有厚度"
    float inner = exp(-pow((din - 3.2) / .9, 2.));
    gcol += inner * mix(-.022, .022 + pow(ln, 3.) * .035, uDark);  // 浅色：一条淡灰线；深色：一条淡亮线
    float a = clamp(.5 - d, 0., 1.);
    if (O.z > .5) a *= smoothstep(uClip - 30., uClip + 10., px.y);
    col = mix(col, gcol, a);
    break;
  }
  col += (hash(gl_FragCoord.xy) - .5) / 255.;   // 细颗粒，防止色带
  gl_FragColor = vec4(col, 1.);
}`;
  const sh = (t, s) => { const o = gl.createShader(t); gl.shaderSource(o, s); gl.compileShader(o); if (!gl.getShaderParameter(o, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(o)); return o; };
  let prog;
  try {
    prog = gl.createProgram(); gl.attachShader(prog, sh(gl.VERTEX_SHADER, VS)); gl.attachShader(prog, sh(gl.FRAGMENT_SHADER, FS)); gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(prog));
  } catch (e) { console.warn("glass-gl disabled:", e); return; }
  gl.useProgram(prog);
  const buf = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, buf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
  const aLoc = gl.getAttribLocation(prog, "a"); gl.enableVertexAttribArray(aLoc); gl.vertexAttribPointer(aLoc, 2, gl.FLOAT, false, 0, 0);
  const U = n => gl.getUniformLocation(prog, n);
  const u = { res: U("uRes"), dpr: U("uDpr"), off: U("uOff"), view: U("uView"), n: U("uN"), r: U("uR"), o: U("uO"), dark: U("uDark"), clip: U("uClip"),
              base: U("uBase"), c0: U("uC0"), c1: U("uC1"), c2: U("uC2"), c3: U("uC3"), band: U("uBand") };
  const hex = h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16) / 255);
  const PAL = {
    light: { base: "#eceef2", c0: "#c3d3ec", c1: "#cfe2dc", c2: "#dcd3ea", c3: "#eedfcf", band: "#f8f9fc" },
    dark: { base: "#09090b", c0: "#1a2a4a", c1: "#123230", c2: "#2a1f40", c3: "#33261a", band: "#1c2030" },
  };

  document.documentElement.classList.add("glass-gl");
  if (SCROLL) { document.body.style.position = "relative"; document.body.style.minHeight = "100vh"; document.body.prepend(wrap); }
  else document.body.prepend(cv);
  let last = "", marked = new Set(), dirty = true, raf = 0;
  const radius = new WeakMap();
  const isDark = () => document.documentElement.dataset.theme === "dark";
  function collect() {
    const out = [], vw = innerWidth, vh = innerHeight;
    for (const spec of CFG.panes) {
      for (const el of document.querySelectorAll(spec.sel)) {
        if (out.length >= MAXP) break;
        const r = el.getBoundingClientRect();
        if (r.width < 8 || r.height < 8 || r.bottom < -40 - M * 2 || r.top > vh + 40 + M * 2 || r.right < 0 || r.left > vw) continue;
        // 和已有的玻璃板重叠（例如窄屏时浮在上面的侧栏）：这一块不用 GPU 画，留给 CSS 玻璃
        if (out.some(o => r.left < o.r.right - 1 && r.right > o.r.left + 1 && r.top < o.r.bottom - 1 && r.bottom > o.r.top + 1)) continue;
        let rad = radius.get(el);
        if (rad == null) { rad = parseFloat(getComputedStyle(el).borderTopLeftRadius) || 0; radius.set(el, rad); }
        out.push({ el, r, rad: Math.min(rad, r.width / 2, r.height / 2), tint: spec.tint ?? .3, kind: spec.kind || 0 });
      }
    }
    return out;
  }
  // 玻璃板元素的尺寸变化（ResizeObserver）也要排帧；位置变化由滚动 / DOM 变化 / 过渡事件覆盖
  const ro = new ResizeObserver(() => poke(100)), watched = new WeakSet();
  function frame() {
    raf = 0;
    if (document.hidden) return;
    const ps = collect(), dpr = Math.min(devicePixelRatio || 1, 2), dark = isDark();
    const clip = CFG.clipTop ? CFG.clipTop() : 0;
    let off = [0, 0], view = [innerWidth, innerHeight];
    if (host) { try { const fr = host.getBoundingClientRect(); off = [fr.left, fr.top]; view = [window.parent.innerWidth, window.parent.innerHeight]; } catch {} }
    // 画布在文档里的位置：当前滚动位置离画布中心超过余量的一半才挪
    let ch = innerHeight, sy = 0;
    if (SCROLL) {
      M = Math.round(innerHeight * .5); ch = innerHeight + 2 * M; sy = scrollY;
      if (Math.abs(sy - M - Y0) > M * .5 || cv._h !== ch) { Y0 = Math.max(0, Math.round(sy - M)); cv.style.top = Y0 + "px"; cv.style.height = ch + "px"; cv._h = ch; }
    }
    const dy = SCROLL ? sy - Y0 : 0;   // 视口坐标 → 画布坐标
    const key = ps.map(p => `${(p.r.left)|0},${(p.r.top + dy)|0},${p.r.width|0},${p.r.height|0},${p.rad}`).join(";") + `|${dark}|${(clip + dy)|0}|${innerWidth}x${ch}|${dpr}|${off}|${view}|${Y0}`;
    for (const p of ps) if (!watched.has(p.el)) { watched.add(p.el); ro.observe(p.el); }
    if (key !== last || dirty) {
      // 有东西在动：之后 500ms 继续每帧检查（跟住还没结束的过渡 / 补间），停下来后自然不再排帧
      if (key !== last) until = Math.max(until, performance.now() + 500);
      last = key; dirty = false;
      const W = Math.round(innerWidth * dpr), H = Math.round(ch * dpr);
      if (cv.width !== W || cv.height !== H) { cv.width = W; cv.height = H; }
      gl.viewport(0, 0, W, H);
      const R = new Float32Array(MAXP * 4), O = new Float32Array(MAXP * 4);
      ps.forEach((p, i) => { R.set([p.r.left, p.r.top + dy, p.r.width, p.r.height], i * 4); O.set([p.rad, dark ? Math.min(.7, p.tint + .08) : p.tint, p.kind, 0], i * 4); });
      gl.uniform2f(u.res, W, H); gl.uniform1f(u.dpr, dpr); gl.uniform2f(u.off, off[0], off[1] + (SCROLL ? Y0 : 0)); gl.uniform2f(u.view, view[0], view[1]);
      gl.uniform1i(u.n, ps.length); gl.uniform4fv(u.r, R); gl.uniform4fv(u.o, O); gl.uniform1f(u.dark, dark ? 1 : 0); gl.uniform1f(u.clip, clip + dy);
      const pal = PAL[dark ? "dark" : "light"];
      for (const k of ["base", "c0", "c1", "c2", "c3", "band"]) gl.uniform3fv(u[k], hex(pal[k]));
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      // 被 GPU 画的元素：去掉 CSS 的底色 / 模糊 / 阴影
      const now = new Set(ps.map(p => p.el));
      for (const el of marked) if (!now.has(el)) el.classList.remove("gl-on");
      for (const el of now) if (!marked.has(el)) el.classList.add("gl-on");
      marked = now;
      CFG.after?.(ps, clip);
    }
    if (performance.now() < until) raf = requestAnimationFrame(frame);
  }
  // poke(ms)：至少再画一帧，并在接下来 ms 毫秒内每帧检查；kick()：强制重画（主题 / 恢复显示）
  let until = 0, lost = false;
  const poke = (ms = 0) => {
    if (lost) return;
    until = Math.max(until, performance.now() + ms);
    if (!raf && !document.hidden) raf = requestAnimationFrame(frame);
  };
  const kick = () => { dirty = true; poke(500); };
  addEventListener("scroll", () => poke(100), { passive: true, capture: true });
  addEventListener("resize", () => poke(300), { passive: true });
  document.addEventListener("visibilitychange", () => { if (!document.hidden) kick(); });
  addEventListener("load", kick);
  document.fonts?.ready.then(kick);
  new MutationObserver(kick).observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
  // DOM 变化（换页、展开抽屉、列表重画……）：先看一帧，矩形真的变了才继续跟（见 frame 里的 until）
  new MutationObserver(() => poke(0)).observe(document.body, { subtree: true, childList: true, attributes: true,
    attributeFilter: ["class", "style", "hidden", "open"] });
  // CSS 过渡 / 动画：玻璃板本身或它的祖先在动（抽屉滑出、悬停放大……），或里面的内容在改变尺寸 → 跟到它结束
  const LAYOUT = /^(width|height|max-|min-|margin|padding|top|bottom|left|right|inset|transform|translate|scale|flex|grid|font-size|all)/;
  const durMs = (el, anim) => {
    const cs = getComputedStyle(el), sec = v => v.split(",").map(x => parseFloat(x) * (x.trim().endsWith("ms") ? 1 : 1000) || 0);
    const d = sec(anim ? cs.animationDuration : cs.transitionDuration), w = sec(anim ? cs.animationDelay : cs.transitionDelay);
    return Math.min(2000, Math.max(0, ...d.map((x, i) => x + (w[i % w.length] || 0))));
  };
  const motion = anim => e => {
    const t = e.target;
    if (!(t instanceof Element) || t === cv) return;
    const moves = [...marked].some(p => t.contains(p)) || ((anim || LAYOUT.test(e.propertyName || "")) && [...marked].some(p => p.contains(t)));
    if (moves) poke(durMs(t, anim) + 100);
  };
  document.addEventListener("transitionrun", motion(false), true);
  document.addEventListener("animationstart", motion(true), true);
  if (host) try { window.parent.addEventListener("scroll", () => poke(100), { passive: true, capture: true }); window.parent.addEventListener("resize", () => poke(300)); } catch {}
  cv.addEventListener("webglcontextlost", e => { e.preventDefault(); lost = true; cancelAnimationFrame(raf); raf = 0; document.documentElement.classList.remove("glass-gl"); marked.forEach(el => el.classList.remove("gl-on")); });
  kick();
})();
