#!/usr/bin/env python3
"""Compare settings reliably on a busy machine.
usage: ab.py DIR SETTING...   (a SETTING is comma-separated bpng options, or fin:N for FinPNG -oN,
which always uses every core;
BPNG=path selects another binary, and "path@options" selects one per setting)
Sizes: all dev images (HALF=1: every other one, for the slow levels). Time: single-threaded CPU seconds on a fixed subset, interleaved, minimum of 2 runs."""
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__)); D = sys.argv[1]; SET = sys.argv[2:]
dev = D + '/corpus/dev/'; tmp = D + '/ab'; os.makedirs(tmp, exist_ok=True)
SUB = ['photo_tecnick__RGB_OR_1200x1200_016', 'photo_kodak__kodim05', 'textures_plants__plant_60', 'screenshot_web__news.ycombinator.com',
       'screenshot_game__Bankai', 'pngimg__m_m_PNG65', 'icon_512__apps-accessories-character-map', 'textures_pk__pkw_wall04j']
def cmd(s, i, o, j):
    if s.startswith('fin:'): return [D + '/ref/bin/finpng', '-o' + s[4:], '--strip', '--quiet', i, '--out', o]
    b, _, a = s.rpartition('@')
    return [b or os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng')] + [x for x in a.split(',') if x] + ['--strip', '-q', '-j', str(j), i, '--out', o]
def size(a):
    k, s, f = a; o = f'{tmp}/{k}_{f}'
    p = subprocess.run(cmd(s, dev + f, o, 1), capture_output=True)
    if p.returncode: raise SystemExit(f'FAILED {s} {f}: ' + (p.stdout + p.stderr).decode()[-200:])
    n = os.path.getsize(o); os.remove(o); return n
fs = sorted(os.listdir(dev))
if os.environ.get('HALF'): fs = [f for f in fs[::2] if os.path.getsize(dev + f) < 1500000]; SUB = SUB[1:]
with ThreadPoolExecutor(6) as ex: sz = [list(ex.map(size, [(k, s, f) for f in fs])) for k, s in enumerate(SET)]
best = [[9e9] * len(SUB) for _ in SET]
for _ in range(1 if os.environ.get('HALF') else 2):
    for j, f in enumerate(SUB):
        for k, s in enumerate(SET):
            p = subprocess.Popen(cmd(s, dev + f + '.png', tmp + '/t.png', 1), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            _, _, ru = os.wait4(p.pid, 0); best[k][j] = min(best[k][j], ru.ru_utime + ru.ru_stime)
import math
for k, s in enumerate(SET):
    ok = [i for i in range(len(fs)) if sz[k][i] and sz[0][i]]
    a, b = sum(sz[k][i] for i in ok), sum(sz[0][i] for i in ok)
    g = math.exp(sum(math.log(sz[k][i] / sz[0][i]) for i in ok) / len(ok))
    w = sum(sz[k][i] < sz[0][i] for i in ok)
    print(f'{s:<44} {a:>9} {100*a/b-100:+.2f}% geo {100*g-100:+.2f}% smaller {w:>2} | cpu {sum(best[k]):6.2f}s x{sum(best[k])/sum(best[0]):.2f}')
