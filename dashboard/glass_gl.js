/* ==== Spark Glass：GPU 渲染的玻璃（WebGL）====
   一个铺满窗口、位于所有内容后面的画布，在 GPU 上同时画出：
   ① 环境背景（程序生成的柔和色带 + 光斑 + 细颗粒，深浅色各一套）
   ② 每块玻璃板：圆角矩形的有向距离场 → 边缘一圈"凸透镜"斜面，按法线方向折射背景（边缘的色带会被弯过去），
      R/G/B 折射量略有不同（色散，边缘一点点彩虹），面内模糊 + 着色，菲涅尔边缘提亮，
      按光源方向的镜面高光（左上亮、右下次亮），细的高光边，接触阴影 + 大范围柔和投影。
   网页内容（文字、按钮）仍是普通 DOM，放在玻璃板上面；玻璃板元素本身变成透明（html.glass-gl .gl-on）。
   只在布局 / 主题变化时重画（每帧只比较几十个矩形）；页面隐藏时停。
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
  cv.style.cssText = "position:fixed;inset:0;width:100vw;height:100vh;z-index:-1;pointer-events:none;";
  const gl = cv.getContext("webgl", { alpha: false, antialias: false, premultipliedAlpha: false, powerPreference: "high-performance" });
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
  vec3 col = uBase;
  col = mix(col, uC0, g(q, vec2(.06, .08) * v, .62 * s) * .95);
  col = mix(col, uC1, g(q, vec2(.97, .94) * v, .58 * s) * .85);
  col = mix(col, uC2, g(q, vec2(.72, .02) * v, .5 * s) * .85);
  col = mix(col, uC3, g(q, vec2(.3, 1.02) * v, .48 * s) * .7);
  // 两条斜向的柔和光带：给玻璃"可以折射的东西"，边缘弯曲才看得出来
  vec2 u = q / s;
  float w1 = sin(u.x * 2.1 + sin(u.y * 1.7 + .6) * 1.4 - u.y * 1.3);
  float w2 = sin(u.x * 1.3 - u.y * 2.4 + sin(u.x * 2.2) * .9 + 2.);
  col = mix(col, uBand, smoothstep(.55, 1., w1) * .5);
  col = mix(col, uC2, smoothstep(.7, 1., w2) * .28);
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
    float ds = sdRR(px - c - vec2(0., 14.), b - 4., O.x);
    float dc = sdRR(px - c - vec2(0., 1.5), b, O.x);
    float a = O.z > .5 ? smoothstep(uClip - 30., uClip + 10., px.y) : 1.;
    shade = max(shade, a * (exp(-max(ds, 0.) / 26.) * .55 + exp(-max(dc, 0.) / 2.2) * .35) * step(0., sdRR(px - c, b, O.x)));
  }
  col *= 1. - shade * mix(.2, .55, uDark);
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
    float bez = min(26., min(b.x, b.y) * .6);
    float t = clamp(-d / bez, 0., 1.);
    float edge = pow(1. - t, 2.6);                          // 斜面：越靠边折射越强
    vec2 off = n * edge * 46.;                              // 往外取样：边缘外的颜色被弯进来
    // 面内模糊（8 个点的螺旋）
    vec3 acc = vec3(0.); float rad = 16. + 10. * edge;
    for (int k = 0; k < 8; k++) {
      float fk = float(k);
      float ang = fk * 2.39996, rr = sqrt((fk + .5) / 8.) * rad;
      acc += bg(q + off + vec2(cos(ang), sin(ang)) * rr);
    }
    vec3 gcol = acc / 8.;
    // 色散：红、蓝两个通道折射量略不同
    gcol.r = mix(gcol.r, bg(q + off * 1.18).r, edge * .8);
    gcol.b = mix(gcol.b, bg(q + off * .82).b, edge * .8);
    // 提亮 / 压暗 + 着色（O.y = 着色量，内容区更实一点，字才清楚）
    vec3 tint = mix(vec3(1.), vec3(.075, .08, .095), uDark);
    gcol = mix(gcol, tint, O.y);
    gcol *= mix(1.03, 1.0, uDark);
    // 表面光泽：左上到右下的一层很淡的亮度渐变
    vec2 uv = (p + b) / (2. * b);
    gcol += (1. - uv.y) * (1. - uv.x * .6) * mix(.06, .035, uDark);
    // 菲涅尔：边缘一圈更亮
    gcol += pow(1. - t, 5.) * mix(.16, .13, uDark);
    // 镜面高光：光从左上来（y 向下），左上边最亮，右下边次亮
    vec2 L = normalize(vec2(-.55, -.85));
    float rim = 1. - smoothstep(0., 1.6, -d);
    float spec = pow(max(dot(n, L), 0.), 1.6) + .45 * pow(max(dot(n, -L), 0.), 2.5);
    gcol += rim * spec * mix(.85, .75, uDark);
    gcol += pow(1. - t, 9.) * pow(max(dot(n, L), 0.), 3.) * mix(.35, .3, uDark);  // 斜面上的宽高光
    // 底边内侧一点暗：板子有厚度
    gcol -= pow(1. - t, 6.) * max(n.y, 0.) * mix(.05, .12, uDark);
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
    light: { base: "#e9ecf3", c0: "#9cc3f5", c1: "#a6e6d3", c2: "#d7bff2", c3: "#f7d2a8", band: "#f4f7ff" },
    dark: { base: "#0b0c12", c0: "#1d50a8", c1: "#136b62", c2: "#55289a", c3: "#6a3a14", band: "#2c3566" },
  };

  document.documentElement.classList.add("glass-gl");
  document.body.prepend(cv);
  let last = "", marked = new Set(), dirty = true, raf = 0;
  const radius = new WeakMap();
  const isDark = () => document.documentElement.dataset.theme === "dark";
  function collect() {
    const out = [], vw = innerWidth, vh = innerHeight;
    for (const spec of CFG.panes) {
      for (const el of document.querySelectorAll(spec.sel)) {
        if (out.length >= MAXP) break;
        const r = el.getBoundingClientRect();
        if (r.width < 8 || r.height < 8 || r.bottom < -40 || r.top > vh + 40 || r.right < 0 || r.left > vw) continue;
        // 和已有的玻璃板重叠（例如窄屏时浮在上面的侧栏）：这一块不用 GPU 画，留给 CSS 玻璃
        if (out.some(o => r.left < o.r.right - 1 && r.right > o.r.left + 1 && r.top < o.r.bottom - 1 && r.bottom > o.r.top + 1)) continue;
        let rad = radius.get(el);
        if (rad == null) { rad = parseFloat(getComputedStyle(el).borderTopLeftRadius) || 0; radius.set(el, rad); }
        out.push({ el, r, rad: Math.min(rad, r.width / 2, r.height / 2), tint: spec.tint ?? .3, kind: spec.kind || 0 });
      }
    }
    return out;
  }
  function frame() {
    raf = 0;
    if (document.hidden) return;
    const ps = collect(), dpr = Math.min(devicePixelRatio || 1, 2), dark = isDark();
    const clip = CFG.clipTop ? CFG.clipTop() : 0;
    let off = [0, 0], view = [innerWidth, innerHeight];
    if (host) { try { const fr = host.getBoundingClientRect(); off = [fr.left, fr.top]; view = [window.parent.innerWidth, window.parent.innerHeight]; } catch {} }
    const key = ps.map(p => `${p.r.left|0},${p.r.top|0},${p.r.width|0},${p.r.height|0},${p.rad}`).join(";") + `|${dark}|${clip|0}|${innerWidth}x${innerHeight}|${dpr}|${off}|${view}`;
    if (key !== last || dirty) {
      last = key; dirty = false;
      const W = Math.round(innerWidth * dpr), H = Math.round(innerHeight * dpr);
      if (cv.width !== W || cv.height !== H) { cv.width = W; cv.height = H; }
      gl.viewport(0, 0, W, H);
      const R = new Float32Array(MAXP * 4), O = new Float32Array(MAXP * 4);
      ps.forEach((p, i) => { R.set([p.r.left, p.r.top, p.r.width, p.r.height], i * 4); O.set([p.rad, dark ? Math.min(.7, p.tint + .08) : p.tint, p.kind, 0], i * 4); });
      gl.uniform2f(u.res, W, H); gl.uniform1f(u.dpr, dpr); gl.uniform2f(u.off, off[0], off[1]); gl.uniform2f(u.view, view[0], view[1]);
      gl.uniform1i(u.n, ps.length); gl.uniform4fv(u.r, R); gl.uniform4fv(u.o, O); gl.uniform1f(u.dark, dark ? 1 : 0); gl.uniform1f(u.clip, clip);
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
    raf = requestAnimationFrame(frame);
  }
  const kick = () => { dirty = true; if (!raf) raf = requestAnimationFrame(frame); };
  document.addEventListener("visibilitychange", () => { if (!document.hidden) kick(); });
  new MutationObserver(kick).observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
  cv.addEventListener("webglcontextlost", e => { e.preventDefault(); cancelAnimationFrame(raf); raf = 0; document.documentElement.classList.remove("glass-gl"); marked.forEach(el => el.classList.remove("gl-on")); });
  kick();
})();
