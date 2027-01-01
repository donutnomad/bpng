#!/usr/bin/env python3
"""Pictures for the READMEs, made from the files of site.py: docs/banner*.png, docs/img/*/crop-*.png and docs/img/chart-*.svg.
usage: readme_art.py      Needs Pillow; ARCHIVO and CJK name the banner's font files."""
import html, json, os, random, re, subprocess
from PIL import Image, ImageDraw, ImageFont
HERE = os.path.dirname(os.path.abspath(__file__)); DOCS = HERE + '/../docs/'; ME = os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng')
def save(im, name):
    im.save(DOCS + 't.png'); subprocess.run([ME, '-3', '--strip', '-q', DOCS + 't.png', '--out', DOCS + name], check=True); os.remove(DOCS + 't.png')

# Close-ups: 96 x 72 pixels, four times as large. The place is the middle of the crop.
CROPS = {'lake': (560, 385), 'drill': (486, 428), 'teton': (600, 190), 'red': (556, 436), 'dunes': (560, 290), 'lathe': (424, 338)}
for n, (x, y) in CROPS.items():
    for t in ('original', 'tinypng', 'finpng', 'colors', 'lossy'): save(Image.open(f'{DOCS}img/{n}/{t}.png').convert('RGB').crop((x - 48, y - 36, x + 48, y + 36)).resize((384, 288), Image.NEAREST), f'img/{n}/crop-{t}.png')

# Charts, for each GitHub theme and both languages.
THEMES = {'light': dict(ink='#10211b', soft='#53655d', line='#dbe3de', mark='#1f7a57', other='#b3beb8', odd='#d8742a', bg='#ffffff'), 'dark': dict(ink='#e9f1ec', soft='#a3b8ae', line='#2b3a33', mark='#35a678', other='#4f665b', odd='#e07a3f', bg='#0d1117')}
FONT = '-apple-system,"Segoe UI","PingFang SC","Microsoft YaHei","Noto Sans CJK SC","Noto Sans SC",sans-serif'
data = open(DOCS + 'data.js').read(); dots, levels = (json.loads(re.search(k + r' = (.*);', data)[1]) for k in ('DOTS', 'LEVELS'))
lossless = sum(d[3] >= 100 for d in dots)
TIME = {t: (f'{sum(x[0] for x in v.values()) / 1e6:.2f} MB', sum(x[1] for x in v.values()), round(sum(x[1] for x in v.values()), 1)) for t, v in json.load(open(HERE + '/results/levels_test.json')).items()}
def text(x, y, s, fill, size=14, anchor='start', w=400): return f'<text x="{x:g}" y="{y:g}" fill="{fill}" font-size="{size}" text-anchor="{anchor}" font-weight="{w}">{html.escape(s)}</text>'
def diamond(x, y, c, mark="odd"): return f'<rect x="{x - 5.5:.1f}" y="{y - 5.5:.1f}" width="11" height="11" transform="rotate(45 {x:.1f} {y:.1f})" fill="{c[mark]}" stroke="{c["bg"]}" stroke-width="2"/>'
def circle(x, y, c): return f'<circle cx="{x:.1f}" cy="{y:.1f}" r="6.5" fill="{c[0]}" stroke="{c[1]}" stroke-width="2"/>'
def svg(name, t, w, h, label, body): open(f'{DOCS}img/chart-{name}-{t}.svg', 'w').write(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" aria-label="{html.escape(label)}" font-family=\'{FONT}\'>{body}</svg>\n')
def bars(rows, c, unit, top=6):
    m = max(r[2] for r in rows); o = ''
    for k, (n, sub, v, mine, show) in enumerate(rows):
        y = top + k * 44; L = 190; b = 500 * v / m
        o += text(0, y + 15, n, c['ink'], 15, w=600) + text(0, y + 33, sub, c['soft'], 12.5) + f'<path d="M{L} {y + 7}h{max(b - 4, 0):.1f}q4 0 4 4v12q0 4-4 4h-{max(b - 4, 0):.1f}z" fill="{c["mark" if mine else "other"]}"/>' + text(L + b + 12, y + 23, show, c['ink'], 16, w=650)
    return o
for zh in (0, 1):
    _ = lambda en, cn: cn if zh else en
    for t, c in THEMES.items():
        name = ('zh-' if zh else '') + t; sec = lambda v: _(f'{v} s', f'{v} 秒')
        svg('time', name, 800, 226, _('Time to compress 42 pictures without loss', '无损压缩 42 张图的耗时'), bars([('bpng -3', *TIME['bpng -3 no check'][:2], 1, sec(TIME['bpng -3 no check'][2])), ('FinPNG -o3', *TIME['fin -o3'][:2], 0, sec(TIME['fin -o3'][2])), ('oxipng -o max', '36.80 MB', 49.4, 0, sec(49.4)), ('ECT -9', '36.58 MB', 260.6, 0, sec(261)), ('zopflipng', '37.22 MB', 328.6, 0, sec(329))], c, ''))

        X = lambda v: 44 + (v + 22) / 56 * 740; Y = lambda v: 372 - (v + 1.6) / 20 * 330
        o = text(44, 18, _('Upwards: quality', '纵轴：画质差'), c['soft'], 13) + circle(190, 13.5, (c['mark'], c['bg'])) + text(202, 18, _(f'lossy, {len(dots) - lossless} pictures', f'有损结果，{len(dots) - lossless} 张'), c['soft'], 13) + diamond(348, 13.5, c) + text(360, 18, _(f'bpng lost nothing, {lossless} pictures', f'bpng 完全无损，{lossless} 张'), c['soft'], 13)
        for v in (0, 5, 10, 15): o += f'<path d="M44 {Y(v):.1f}H784" stroke="{c["line"] if v else c["soft"]}"/>' + text(36, Y(v) + 5, f'+{v}' if v else '0', c['soft'], 13, 'end')
        for v in (-20, -10, 0, 10, 20, 30): o += text(X(v), 396, f'{"+" if v > 0 else "−" if v < 0 else ""}{abs(v)}{"%" if v else ""}', c['soft'], 13, 'middle')
        o += f'<path d="M{X(0):.1f} 42V{Y(0):.1f}" stroke="{c["soft"]}"/>' + text(X(0) - 12, 56, _('smaller and better', '更小，画质更高'), c['ink'], 14, 'end', 650) + text(X(0) + 12, 56, _('larger and better', '更大，画质更高'), c['ink'], 14, w=650) + text(784, 420, _('Size compared with TinyPNG', '体积，相对 TinyPNG'), c['soft'], 13, 'end') + text(50, Y(0) + 18, _('Below zero TinyPNG has the better quality: no pictures', '零线以下：TinyPNG 画质更高，没有图'), c['soft'], 13)
        o += ''.join(diamond(X(x), Y(y), c) if q >= 100 else circle(X(x), Y(y), (c['mark'], c['bg'])) for _n, x, y, q in dots)
        svg('tinypng', name, 800, 428, _('Size and quality of 42 pictures compared with TinyPNG', '42 张图相对 TinyPNG 的体积和画质'), o)

        X = lambda v: 44 + (v - 6) / 11 * 740; Y = lambda v: 352 - (v - 66) / 27 * 310; o = text(0, 18, _('Mean quality', '平均画质'), c['soft'], 13)
        for v in (70, 75, 80, 85, 90): o += f'<path d="M44 {Y(v):.1f}H784" stroke="{c["line"]}"/>' + text(36, Y(v) + 5, str(v), c['soft'], 13, 'end')
        for v in (6, 8, 10, 12, 14, 16): o += text(X(v), 376, f'{v} MB', c['soft'], 13, 'middle')
        o += text(784, 400, _('Total size of the 42 pictures', '42 张图的总体积'), c['soft'], 13, 'end')
        for who, color, up in (('finpng', 'other', 0), ('bpng', 'mark', 1)):
            p = levels[who]; o += '<path d="M' + 'L'.join(f'{X(b):.1f} {Y(q):.1f}' for b, q, _s in p) + f'" fill="none" stroke="{c[color]}" stroke-width="2"/>'
            for k, (b, q, _s) in enumerate(p): o += circle(X(b), Y(q), (c[color], c['bg'])) + text(X(b) + (-11 if up and k != 3 else 11), Y(q) + (-9 if up and k != 3 else 19), ('bpng ' if up and not k else 'FinPNG ' if not k else '') + f'-l{k + 1}', c['ink' if up else 'soft'], 13, 'end' if up and k != 3 else 'start', 650 if up else 400)
        for who, label, left in (('tinypng', 'TinyPNG', 0), ('colors', 'bpng --colors', 1)): b, q, *_s = levels[who]; o += diamond(X(b), Y(q), c, 'mark' if left else 'odd') + text(X(b) + (-13 if left else 13), Y(q) + (-10 if left else 5), label, c['ink'], 13, 'end' if left else 'start', 650)
        svg('levels', name, 800, 408, _('Total size against mean quality for five levels of bpng and FinPNG', 'bpng 和 FinPNG 五个档位的总体积与平均画质'), o)

# The banner: the lake, falling apart into ever larger pixels.
W, H = 1600, 560; sun, pine = (255, 201, 40), (15, 42, 34); w = Image.open(DOCS + 'img/lake/original.png').convert('RGB').resize((1040, 693), Image.LANCZOS).crop((0, 70, 1040, 70 + H)); B = Image.new('RGB', (W, H), sun); B.paste(w, (560, 0))
random.seed(11)
for size, a, b in ((80, 560, 720), (40, 720, 880), (20, 880, 1000), (10, 1000, 1080)):
    for x in range(a, b, size):
        for y in range(0, H, size):
            col = w.crop((x - 560, y, x - 560 + size, min(y + size, H))).resize((1, 1), Image.BOX).getpixel((0, 0)); keep = random.random() < (x - 560) / 260 + .2
            B.paste(col if keep else sun, (x, y, x + size, min(y + size, H)))
d = ImageDraw.Draw(B)
logo = re.findall(r'M(\d+) (\d+)h6v6', open(DOCS + 'logo.svg').read()); k = 2.1; ox, oy = 96, 150
d.rounded_rectangle((ox, oy, ox + 58 * k, oy + 58 * k), 11, fill=pine)
for a, b in logo: a, b = int(a) + 6, int(b); d.rectangle((ox + a * k, oy + b * k, ox + (a + 6) * k, oy + (b + 6) * k), fill=sun)
ttf = os.environ.get('ARCHIVO'); cjk = os.environ.get('CJK', '/System/Library/Fonts/Hiragino Sans GB.ttc')
d.text((ox + 146, oy - 15), 'bpng', font=ImageFont.truetype(ttf or cjk, 118), fill=pine)
plain = B.copy()
for zh in (0, 1):
    B = plain.copy(); d = ImageDraw.Draw(B)
    if zh: f = ImageFont.truetype(cjk, 38, index=2); lines = ['把 PNG 压小，', '差别你自己看']
    else: f = ImageFont.truetype(ttf or cjk, 42); lines = ['Smaller PNGs.', 'Judge the', 'difference yourself']
    for k, l in enumerate(lines): d.text((ox, oy + 168 + k * 50), l, font=f, fill=pine)
    name = 'banner.zh-CN.png' if zh else 'banner.png'; save(B, name); print(name, os.path.getsize(DOCS + name))
