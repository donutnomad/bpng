{
// The page exists in English and in Chinese. Both use this script; its own address says where the files are.
const ROOT = document.currentScript.src.replace(/[^/]*$/, ''), zh = document.documentElement.lang.startsWith('zh');
const L = zh ? {
  divider: '分界线', little: '几乎没变', much: '改得多', same: '两边一模一样', heat: '灰色没怎么变，越红改得越多', heatNote: p => `${p} 的像素只差 0 到 3 级（共 255 级），几乎看不出。红色是差 24 级以上。`, under1: '不到 1%',
  original: '原图', quality: v => `画质 ${v}`, kind: ['左右对比', '改动热力图'], fit: '适应', s2: 'SSIMULACRA2', ssim: 'SSIM', psnr: 'PSNR', delta: '色差', detail: (n, d) => `${n}的${d}`, crop: (n, d, t) => `${n}的${d}，${t}`,
  pics: { lake: ['湖', '山脊'], drill: ['手电钻女工', '眼睛'], teton: ['雪山', '岩壁'], red: ['红头巾女工', '睫毛'], dunes: ['白沙丘', '沙坡'], lathe: ['车床女工', '眼角'] },
  xTiny: '体积，相对 TinyPNG', smaller: '更小，画质更高', larger: '更大，画质更高', below: '零线以下：TinyPNG 画质更高，没有图', belowShort: 'TinyPNG 更高，没有图', size: v => `体积 ${v}%`, exact: v => `完全无损，画质 ${v}`, score: (q, v) => `画质 ${q}，${v}`, lossless: '无损',
  xTotal: '42 张图的总体积', yMean: '平均画质', levelOf: (t, k) => `${t} -l${k}`, total: v => `总体积 ${v} MB`, mean: v => `平均画质 ${v}`, sec: v => v + ' 秒', level: ['最小，能看出痕迹', '偏小', '默认，正常看不易察觉', '偏清晰', '几乎看不出差别'],
  notPng: '这不是 PNG 文件。', memory: '图片太大，浏览器的内存不够。命令行版可以处理。', cut: 'PNG 文件不完整。', module: '没能下载压缩模块，请检查网络后再试一次。', failed: '没能处理这张图，文件可能已损坏。', local: '浏览器不允许从本地文件运行，请通过 http 地址打开这个页面。', busy: '正在压缩…', start: '压缩模块没能启动。请通过 http 地址打开，或换一个较新的浏览器。',
  show: '浏览器没能显示这张图，文件可能已损坏。', download: '下载结果', exactly: '无损', unchanged: '像素不变', colors: '256 色', limit: '颜色上限', lv: '有损档位', took: '压缩用时', tight: '这张图已经压得很紧，没有更小的结果。', read: '浏览器读不到这个文件，请检查权限或换个位置。', sample: '没能读取示例照片。请通过 http 地址打开这个页面。',
  copy: '复制', copied: '已复制', byHand: '请手动选择', use: ['命令行', 'Rust', 'Go'],
} : {
  divider: 'Divider', little: 'hardly changed', much: 'changed a lot', same: 'Both sides are identical', heat: 'Gray is almost unchanged. The redder, the larger the change', heatNote: p => `${p} of the pixels differ by 0 to 3 steps out of 255, which is hard to see. Full red means 24 steps or more.`, under1: 'Less than 1%',
  original: 'Original', quality: v => `quality ${v}`, kind: ['Side by side', 'Heat map'], fit: 'Fit', s2: 'SSIMULACRA2', ssim: 'SSIM', psnr: 'PSNR', delta: 'Color error', detail: (n, d) => d, crop: (n, d, t) => `${d}, ${t}`,
  pics: { lake: ['Lake', 'Ridge'], drill: ['Woman with a hand drill', 'Eye'], teton: ['Snowy peak', 'Rock face'], red: ['Woman in a red headscarf', 'Eyelashes'], dunes: ['White dunes', 'Slope'], lathe: ['Woman at a lathe', 'Corner of the eye'] },
  xTiny: 'Size compared with TinyPNG', smaller: 'smaller and better', larger: 'larger and better', below: 'Below zero TinyPNG has the better quality: no pictures', belowShort: 'TinyPNG better: none', size: v => `size ${v}%`, exact: v => `lossless, quality ${v}`, score: (q, v) => `quality ${q}, ${v}`, lossless: 'lossless',
  xTotal: 'Total size of the 42 pictures', yMean: 'Mean quality', levelOf: (t, k) => `${t} -l${k}`, total: v => `${v} MB in total`, mean: v => `mean quality ${v}`, sec: v => v + ' s', level: ['smallest, traces are visible', 'small', 'default, hard to notice in normal use', 'clear', 'almost indistinguishable'],
  notPng: 'This is not a PNG file.', memory: 'The picture is too large for the memory of the browser. The command line version can handle it.', cut: 'The PNG file is incomplete.', module: 'The encoder could not be downloaded. Check the connection and try again.', failed: 'This picture could not be processed. The file may be damaged.', local: 'The browser does not allow this from a local file. Open the page through an http address.', busy: 'Compressing…', start: 'The encoder did not start. Open the page through an http address, or use a newer browser.',
  show: 'The browser could not show this picture. The file may be damaged.', download: 'Download', exactly: 'Lossless', unchanged: 'every pixel unchanged', colors: '256 colors', limit: 'at most', lv: 'lossy level', took: 'time', tight: 'This picture is already packed tightly. There is no smaller result.', read: 'The browser cannot read this file. Check its permissions or move it.', sample: 'The sample photo could not be read. Open the page through an http address.',
  copy: 'Copy', copied: 'Copied', byHand: 'Select it by hand', use: ['Command line', 'Rust', 'Go'],
};
const $ = s => document.querySelector(s), el = (t, c, h) => { const e = document.createElement(t); if (c) e.className = c; if (h != null) e.textContent = h; return e; };
const size = n => n >= 1e6 ? (n / 1e6).toFixed(2) + ' MB' : n >= 1e4 ? Math.round(n / 1e3) + ' KB' : (n / 1e3).toFixed(1) + ' KB';
const change = (a, b) => { const p = 100 * (b / a - 1); return (p > 0 ? '+' : '−') + Math.abs(p).toFixed(Math.abs(p) < 9.95 ? 1 : 0) + '%'; };
const signed = (v, d = 1) => (v > 0 ? '+' : v < 0 ? '−' : '') + Math.abs(v).toFixed(d);

// A split view of two pictures of the same size, with zoom, panning and a map of what changed.
function viewer(root) {
  root.classList.add('view');
  const lays = [el('div', 'lay'), el('div', 'lay')], tags = [el('div', 'tag l'), el('div', 'tag r')], bar = el('div', 'bar'), cv = el('canvas'), how = el('div', 'how');
  Object.entries({ role: 'slider', tabindex: 0, 'aria-label': L.divider, 'aria-valuemin': 0, 'aria-valuemax': 100 }).forEach(([k, v]) => bar.setAttribute(k, v));
  root.append(lays[1], lays[0], cv, bar, ...tags, how); cv.hidden = how.hidden = true;
  let pic = [], w = 1, h = 1, split = .5, zoom = 0, c = [.5, .5], cover = true, heat = false, turn = 0;
  const scale = () => { const a = root.clientWidth / w, b = root.clientHeight / h; return zoom || (cover ? Math.max(a, b) : Math.min(a, b)); };
  function draw() {
    const s = scale(), W = root.clientWidth, H = root.clientHeight, at = (v, n, N) => n * s <= N ? (N - n * s) / 2 : Math.min(0, Math.max(N - n * s, N / 2 - v * n * s));
    const x = at(c[0], w, W), y = at(c[1], h, H);
    for (const i of [...pic, cv]) { i.style.transform = `translate(${x}px,${y}px) scale(${s})`; i.classList.toggle('px', s >= 2); }
    lays[0].style.clipPath = `inset(0 ${100 - split * 100}% 0 0)`; bar.style.left = split * 100 + '%';
    bar.setAttribute('aria-valuenow', Math.round(split * 100)); root.classList.toggle('zoomed', !!zoom);
    cv.hidden = how.hidden = !heat; bar.hidden = heat;
  }
  function compare() {
    if (!heat || pic.length < 2) return;
    cv.width = w; cv.height = h; const g = cv.getContext('2d', { willReadFrequently: true }), d = pic.map(p => { g.fillStyle = '#ebebeb'; g.fillRect(0, 0, w, h); g.drawImage(p, 0, 0, w, h); return g.getImageData(0, 0, w, h); });
    const [a, b] = d.map(i => i.data), hot = [[255, 225, 77], [255, 138, 31], [232, 17, 45]]; let same = 0, sum = 0;
    for (let i = 0; i < a.length; i += 4) {
      const m = Math.max(Math.abs(a[i] - b[i]), Math.abs(a[i + 1] - b[i + 1]), Math.abs(a[i + 2] - b[i + 2])), gray = .32 * (.3 * a[i] + .59 * a[i + 1] + .11 * a[i + 2]) + 14; same += m <= 3; sum += m;
      const t = Math.min(1, (m - 3) / 21), o = m > 3 ? .35 + .65 * t ** .6 : 0, k = t < .5 ? 0 : 1, f = t < .5 ? t * 2 : t * 2 - 1;
      for (let c = 0; c < 3; c++) a[i + c] = gray * (1 - o) + o * (hot[k][c] * (1 - f) + hot[k + 1][c] * f);
    }
    g.putImageData(d[0], 0, 0);
    const n = a.length / 4, p = 100 * same / n, none = !sum, bar = el('i'), ends = el('span'); ends.append(el('span', '', L.little), el('span', '', L.much));
    how.replaceChildren(el('b', '', none ? L.same : L.heat), bar, ends, none ? '' : L.heatNote(p < 1 ? L.under1 : Math.floor(p) + '%'));
  }
  const put = e => { const r = root.getBoundingClientRect(); split = Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)); draw(); };
  root.addEventListener('pointerdown', e => {
    if (e.button) return; const pan = zoom && e.target !== bar; let px = e.clientX, py = e.clientY; root.setPointerCapture(e.pointerId); if (!pan) put(e);
    const move = e => { if (!pan) return put(e); const s = scale(), lim = (v, n, N) => { const m = Math.min(.5, N / 2 / (n * s)); return Math.min(1 - m, Math.max(m, v)); }; c = [lim(c[0] - (e.clientX - px) / w / s, w, root.clientWidth), lim(c[1] - (e.clientY - py) / h / s, h, root.clientHeight)]; px = e.clientX; py = e.clientY; draw(); };
    const end = () => { root.removeEventListener('pointermove', move); root.removeEventListener('pointerup', end); root.removeEventListener('pointercancel', end); };
    root.addEventListener('pointermove', move); root.addEventListener('pointerup', end); root.addEventListener('pointercancel', end);
  });
  bar.addEventListener('keydown', e => { const d = { ArrowLeft: -.02, ArrowRight: .02, Home: -1, End: 1 }[e.key]; if (d) { e.preventDefault(); split = Math.min(1, Math.max(0, split + d)); draw(); } });
  const ro = new ResizeObserver(draw); ro.observe(root);
  return {
    async show(a, b, o = {}) {
      const mine = ++turn, next = [a, b].map(x => { const i = new Image(); i.alt = ''; i.draggable = false; i.src = x.src; return i; });
      await Promise.all(next.map(i => i.decode())); if (mine !== turn) return;
      pic = next; w = pic[0].naturalWidth; h = pic[0].naturalHeight; if (o.at) c = o.at; if ('cover' in o) cover = o.cover;
      pic.forEach((i, k) => { lays[k].replaceChildren(i); lays[k].classList.toggle('chk', !!o.alpha); });
      [a, b].forEach((x, k) => tags[k].replaceChildren(el('b', '', x.size), x.name)); compare(); draw();
    },
    set(o) { if ('zoom' in o) zoom = o.zoom; if ('heat' in o) { heat = o.heat; compare(); } draw(); },
  };
}

// First screen: six photographs, five versions of each.
const NAMES = { original: L.original, colors: 'bpng --colors', lossy: 'bpng -l3', tinypng: 'TinyPNG', finpng: 'FinPNG -l3' }, T = ['colors', 'lossy', 'tinypng', 'finpng'];
const PICS = [['lake', [.5, .5]], ['drill', [.41, .5]], ['teton', [.5, .24]], ['red', [.48, .55]], ['dunes', [.45, .4]], ['lathe', [.38, .42]]].map(([id, at]) => [id, ...L.pics[id], at]);
const main = viewer($('#demo')); let now = 0, right = 'colors';
const press = (box, k) => [...box.children].forEach((b, i) => b.setAttribute('aria-pressed', i === k));
const buttons = (box, names, pick, first = 0) => { box.append(...names.map((n, k) => { const b = el('button'); b.type = 'button'; b.append(...[n].flat()); b.onclick = () => { press(box, k); pick(k); }; return b; })); press(box, first); };
const show = reset => {
  const [id, , , at] = PICS[now], d = DEMO[id], v = t => ({ src: `${ROOT}img/${id}/${t}.png`, name: NAMES[t] + (t === 'original' ? '' : ` ${change(d.original.bytes, d[t].bytes)}`), size: size(d[t].bytes) });
  main.show(v($('#left').value), v(right), reset && { at }).catch(() => {});
  for (const t of T) { const r = $('#v-' + t); r.classList.toggle('on', t === right); r.children[2].textContent = size(d[t].bytes); r.children[3].textContent = L.quality(d[t].s2.toFixed(1)); }
};
$('#rows').append(...T.map(t => { const r = el('label', 'ver'), i = el('input'); r.id = 'v-' + t; i.type = 'radio'; i.name = 'right'; i.id = 'r-' + t; i.checked = t === right; i.onchange = () => { right = t; show(); }; r.append(i, el('span', '', NAMES[t]), el('b'), el('em')); return r; }));
for (const [t, n] of Object.entries(NAMES)) $('#left').append(new Option(n, t));
$('#left').onchange = () => show();
buttons($('#thumbs'), PICS.map(([id, n]) => { const i = el('img'); i.src = `${ROOT}img/${id}/thumb.png`; i.alt = n; return i; }), k => { now = k; show(true); });
buttons($('#kind'), L.kind, k => main.set({ heat: !!k }));
const zooms = [0, 1, 2, 4, 8]; buttons($('#zoom'), [L.fit, '1×', '2×', '4×', '8×'], k => main.set({ zoom: zooms[k] }));
show(true);

// Close-ups, side by side.
const close = k => {
  const id = PICS[k][0], d = DEMO[id], M = [[L.s2, 's2', 1, Math.max], [L.ssim, 'ssim', 4, Math.max], [L.psnr, 'psnr', 1, Math.max], [L.delta, 'delta', 2, Math.min]];
  $('#five').replaceChildren(...Object.keys(NAMES).map(t => {
    const f = el('figure'), i = el('img'), c = el('figcaption'); i.src = `${ROOT}img/${id}/crop-${t}.png`; i.alt = L.crop(PICS[k][1], PICS[k][2], NAMES[t]); c.append(el('b', '', NAMES[t]), el('span', 'sz', size(d[t].bytes)));
    if (t !== 'original') { const l = el('dl'); for (const [n, m, p, fn] of M) l.append(el('dt', '', n), el('dd', d[t][m] === fn(...T.map(x => d[x][m])) ? 'best' : '', d[t][m].toFixed(p))); c.append(l); }
    f.append(i, c); return f;
  }));
};
buttons($('#tabs'), PICS.map(p => L.detail(p[1], p[2])), close, 1); close(1);

// A chart that is drawn again whenever its width changes. Marks get a larger area that answers the pointer.
function chart(box, paint) {
  const svg = box.querySelector('svg'), tip = box.querySelector('.tip'), NS = 'http://www.w3.org/2000/svg';
  const s = (t, a, x) => { const e = document.createElementNS(NS, t); for (const k in a) e.setAttribute(k, a[k]); if (x != null) e.textContent = x; svg.append(e); return e; };
  const mark = (x, y, fill, square, lines) => {
    const look = { fill, stroke: 'var(--bg)', 'stroke-width': 2 }, c = square ? s('rect', { x: x - 5.5, y: y - 5.5, width: 11, height: 11, transform: `rotate(45 ${x} ${y})`, ...look }) : s('circle', { cx: x, cy: y, r: 6, ...look }), hit = s('circle', { cx: x, cy: y, r: 13, fill: 'transparent' });
    hit.onpointerenter = () => { tip.replaceChildren(...lines.flatMap((l, k) => k ? [el('br'), l] : [el('b', '', l)])); tip.hidden = false; c.setAttribute('stroke', 'var(--ink)'); tip.style.left = Math.min(Math.max(0, x + 14), svg.clientWidth - tip.offsetWidth) + 'px'; tip.style.top = Math.max(0, y - tip.offsetHeight - 10) + 'px'; };
    hit.onpointerleave = () => { tip.hidden = true; c.setAttribute('stroke', 'var(--bg)'); };
  };
  new ResizeObserver(() => { svg.replaceChildren(); paint(s, mark, svg.clientWidth, svg.clientHeight); }).observe(svg);
}

// 42 pictures against TinyPNG.
chart($('#dots'), (s, mark, W, H) => {
  const E = 34, B = 48, T = 14, X = v => E + (v + 22) / 56 * (W - E - 10), Y = v => H - B - (v + 2.6) / 20.8 * (H - B - T);
  for (const v of [0, 5, 10, 15]) { s('path', { d: `M${E} ${Y(v)}H${W}`, stroke: `var(--${v ? 'line' : 'soft'})` }); s('text', { x: E - 8, y: Y(v) + 4, 'text-anchor': 'end' }, v ? '+' + v : '0'); }
  for (const v of [-20, -10, 0, 10, 20, 30]) s('text', { x: X(v), y: H - B + 20, 'text-anchor': 'middle' }, signed(v, 0) + (v ? '%' : ''));
  s('path', { d: `M${X(0)} ${T}V${Y(0)}`, stroke: 'var(--soft)' }); s('text', { x: W, y: H - 6, 'text-anchor': 'end' }, L.xTiny);
  s('text', { x: X(0) - 10, y: T + 10, 'text-anchor': 'end', class: 'say' }, L.smaller); s('text', { x: X(0) + 10, y: T + 10, class: 'say' }, L.larger); s('text', { x: E + 4, y: Y(0) + 19 }, W > 420 ? L.below : L.belowShort);
  for (const [n, x, y, q] of DOTS) mark(X(x), Y(y), q >= 100 ? 'var(--odd)' : 'var(--mark)', q >= 100, [n.replace(/^.*?__/, '').replace(/_/g, ' '), L.size(signed(x)), q >= 100 ? L.exact(signed(y)) : L.score(q.toFixed(1), signed(y))]);
});
$('#all tbody').append(...[...DOTS].sort((a, b) => a[1] - b[1]).map(([n, x, y, q]) => { const r = el('tr'); r.append(el('td', '', n), el('td', '', signed(x) + '%'), el('td', '', q >= 100 ? L.lossless : q.toFixed(1)), el('td', '', signed(y))); return r; }));

// The five levels of bpng and FinPNG: total size against mean quality.
chart($('#curve'), (s, mark, W, H) => {
  const E = 34, B = 48, T = 24, X = v => E + (v - 5) / 12 * (W - E - 14), Y = v => H - B - (v - 66) / 27 * (H - B - T);
  for (const v of [70, 75, 80, 85, 90]) { s('path', { d: `M${E} ${Y(v)}H${W}`, stroke: 'var(--line)' }); s('text', { x: E - 8, y: Y(v) + 4, 'text-anchor': 'end' }, v); }
  for (const v of [6, 8, 10, 12, 14, 16]) s('text', { x: X(v), y: H - B + 20, 'text-anchor': 'middle' }, v + ' MB');
  s('text', { x: 0, y: 10 }, L.yMean); s('text', { x: W, y: H - 6, 'text-anchor': 'end' }, L.xTotal);
  for (const [t, name, color, up] of [['finpng', 'FinPNG', 'var(--other)', 0], ['bpng', 'bpng', 'var(--mark)', 1]]) {
    s('path', { d: 'M' + LEVELS[t].map(([b, q]) => `${X(b)} ${Y(q)}`).join('L'), fill: 'none', stroke: color, 'stroke-width': 2 });
    LEVELS[t].forEach(([b, q, sec], k) => { mark(X(b), Y(q), color, 0, [L.levelOf(name, k + 1), L.total(b.toFixed(2)), L.mean(q.toFixed(1)), L.sec(sec)]); const left = up && k !== 3; if (up || !k || W > 560) s('text', { x: X(b) + (left ? -10 : 10), y: Y(q) + (left ? -9 : 19), 'text-anchor': left ? 'end' : 'start', ...(up ? { class: 'say' } : {}) }, (k ? '' : name + ' ') + '-l' + (k + 1)); });
  }
  for (const [t, name, left] of [['tinypng', 'TinyPNG', 0], ['colors', 'bpng --colors', 1]]) { const [b, q, sec] = LEVELS[t]; mark(X(b), Y(q), left ? 'var(--mark)' : 'var(--odd)', 1, [name, L.total(b.toFixed(2)), L.mean(q.toFixed(1)), ...(sec ? [L.sec(sec)] : [])]); s('text', { x: X(b) + (left ? -12 : 12), y: Y(q) + (left ? -10 : 5), 'text-anchor': left ? 'end' : 'start', class: 'say' }, name); }
});

const bars = (id, rows, label) => { const m = Math.max(...rows.map(r => r[2])); $(id).append(...rows.map(([n, sub, v, me]) => { const d = el('div'), a = el('div', 'nm', n), t = el('div', 'track'), i = el('i', me ? 'me' : ''), s = el('b', '', label(v)); if (sub) a.append(el('small', '', sub)); i.style.width = `calc((100% - 96px) * ${v / m})`; t.append(i, s); d.append(a, t); return d; })); };
bars('#time', [['bpng -3', '36.51 MB', 11.34, 1], ['FinPNG -o3', '36.52 MB', 16.57], ['oxipng -o max', '36.80 MB', 49.4], ['ECT -9', '36.58 MB', 260.6], ['zopflipng', '37.22 MB', 328.6]], v => L.sec(v < 100 ? v.toFixed(1) : v.toFixed(0)));

// Try it: the same encoder, compiled to WebAssembly.
{
  const mine = viewer($('#mine')); let file, good, worker, id = 0, urls = [];
  const mode = () => +document.querySelector('[name=mode]:checked').value, say = (t, busy) => $('#msg').replaceChildren(...(busy ? [el('span', 'busy')] : []), t);
  const why = e => ({ NotPng: L.notPng, OutOfMemory: L.memory, TooLarge: L.memory, Truncated: L.cut, MissingData: L.cut }[e] || (e.startsWith('bpng.wasm') ? L.module : L.failed));
  let level = 3; buttons($('#levels'), ['1', '2', '3', '4', '5'], k => { level = k + 1; upd(); run(); }, 2);
  function run() {
    if (!file) return; const my = ++id; if (worker) worker.terminate();
    try { worker = new Worker(ROOT + 'worker.js'); } catch { return say(L.local); }
    say(L.busy, true); const m = mode(), lv = level;
    worker.onerror = () => say(L.start);
    worker.onmessage = async ({ data: r }) => {
      if (r.id !== id) return; if (r.error) { file = good; say(why(r.error)); return; } good = file;
      const smaller = r.out.length < file.bytes.length, out = smaller ? r.out : file.bytes; urls.forEach(URL.revokeObjectURL); urls = [file.bytes, out].map(b => URL.createObjectURL(new Blob([b], { type: 'image/png' })));
      $('#drop').hidden = true; $('#mine').hidden = $('#res').hidden = $('#again').hidden = false;
      try { await mine.show({ src: urls[0], name: L.original, size: size(file.bytes.length) }, { src: urls[1], name: 'bpng', size: size(out.length) }, { at: [.5, .5], cover: false, alpha: true }); } catch { return say(L.show); }
      const cell = (v, n) => { const d = el('div'); d.append(el('b', 'num', v), n); return d; }, a = el('a', 'btn', L.download); a.href = urls[1]; a.download = file.name.replace(/\.png$/i, '') + '.bpng.png';
      $('#res').replaceChildren(cell(smaller ? change(file.bytes.length, out.length) : '0%', `${size(file.bytes.length)} → ${size(out.length)}`), !m || !smaller ? cell(L.exactly, L.unchanged) : m === 1 ? cell('-l' + lv, L.lv) : cell(L.colors, L.limit), cell(L.sec((r.ms / 1000).toFixed(1)), L.took), a);
      say(smaller ? '' : L.tight);
    };
    worker.postMessage({ id: my, bytes: file.bytes, mode: m, value: m === 1 ? lv : 256, level: m === 0 ? 2 : 1 });
  }
  const take = async f => { if (!f) return; try { file = { name: f.name, bytes: new Uint8Array(await f.arrayBuffer()) }; } catch { return say(L.read); } run(); };
  $('#file').onchange = e => { take(e.target.files[0]); e.target.value = ''; }; $('#again').onclick = () => $('#file').click();
  $('#sample').onclick = async e => { e.preventDefault(); try { const r = await fetch(ROOT + 'img/drill/original.png'); if (!r.ok) throw 0; file = { name: 'drill.png', bytes: new Uint8Array(await r.arrayBuffer()) }; run(); } catch { say(L.sample); } };
  for (const t of ['dragover', 'dragleave', 'drop']) $('#try').addEventListener(t, e => { e.preventDefault(); $('#drop').classList.toggle('over', t === 'dragover'); if (t === 'drop') take(e.dataTransfer.files[0]); });
  function upd() { $('#q').hidden = mode() !== 1; $('#about').textContent = `-l${level}: ${L.level[level - 1]}`; }
  for (const r of document.querySelectorAll('[name=mode]')) r.onchange = () => { upd(); run(); }; upd();
}
// How to use it, in three languages.
const use = [...document.querySelectorAll('.code pre')]; buttons($('#use'), L.use, k => use.forEach((p, i) => p.hidden = i !== k));
$('#copy').textContent = L.copy;
$('#copy').onclick = async e => { try { await navigator.clipboard.writeText(use.find(p => !p.hidden).textContent); e.target.textContent = L.copied; } catch { e.target.textContent = L.byHand; } setTimeout(() => e.target.textContent = L.copy, 1600); };
}
