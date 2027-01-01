#!/usr/bin/env python3
"""Lossy modes compared by judges that are not ours: py-ssimulacra2 for SSIMULACRA2, scikit-image for SSIM, PSNR and CIEDE2000.
usage: judge.py DIR SET [TOOL...]     TOOL: tiny (needs tinypng.py), colors, l1..l5 (bpng), fin1..fin5 (FinPNG)
needs: pip install ssimulacra2 scikit-image pillow
Every tool compresses DIR/corpus/SET with one command into DIR/out/SET/TOOL, metadata stripped (TinyPNG always does that).
Pillow decodes the results. Pictures with transparency are put on a white and on a dark page first, as people see them,
and the worse of the two counts: py-ssimulacra2 0.3.0 by itself drops the transparency and judges invisible colours.
Measures of files that have not changed are kept in bench/results/judge_SET.json."""
import hashlib, json, os, shutil, statistics as st, subprocess, sys, tempfile, time, warnings
from concurrent.futures import ProcessPoolExecutor
import numpy as np
from PIL import Image
HERE = os.path.dirname(os.path.abspath(__file__)); ME = os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng')
ALL = ['tiny', 'colors', 'l1', 'l2', 'l3', 'l4', 'l5', 'fin1', 'fin2', 'fin3', 'fin4', 'fin5']

def measure(a):
    """[SSIMULACRA2, SSIM of brightness, SSIM of R, G and B, PSNR, mean CIEDE2000] of file y against x."""
    # NumPy on Apple processors warns about overflows in multiplications that are correct.
    warnings.filterwarnings('ignore', message='.*encountered in matmul')
    from skimage.color import deltaE_ciede2000, rgb2lab
    from skimage.metrics import peak_signal_noise_ratio, structural_similarity
    from ssimulacra2 import compute_ssimulacra2
    x, y = (Image.open(p).convert('RGBA') for p in a); r = []
    clear = any(i.getextrema()[3][0] < 255 for i in (x, y))
    with tempfile.TemporaryDirectory() as t:
        for page in ((255, 255, 255, 255), (32, 32, 32, 255)) if clear else ((255, 255, 255, 255),):
            u, v = (Image.alpha_composite(Image.new('RGBA', i.size, page), i).convert('RGB') for i in (x, y)); p, q = np.asarray(u), np.asarray(v)
            if (p == q).all(): r.append([100.0, 1.0, 1.0, 99.0, 0.0]); continue
            u.save(t + '/u.png', compress_level=1); v.save(t + '/v.png', compress_level=1)
            r.append([float(compute_ssimulacra2(t + '/u.png', t + '/v.png')),
                      *(float(structural_similarity(*z, channel_axis=c, data_range=255, gaussian_weights=True, sigma=1.5, use_sample_covariance=False))
                        for z, c in (((np.asarray(u.convert('L')), np.asarray(v.convert('L'))), None), ((p, q), 2))),
                      float(peak_signal_noise_ratio(p, q, data_range=255)), float(deltaE_ciede2000(rgb2lab(p), rgb2lab(q)).mean())])
    return [f(c) for f, c in zip((min, min, min, min, max), zip(*r))]

if __name__ == '__main__':
    D, SET = sys.argv[1:3]; tools = sys.argv[3:] or ALL; src = f'{D}/corpus/{SET}/'; names = sorted(os.listdir(src)); cache = f'{HERE}/results/judge_{SET}.json'; R = json.load(open(cache)) if os.path.exists(cache) else {}
    for t in tools:
        if t == 'tiny': continue
        out = f'{D}/out/{SET}/{t}/'; shutil.rmtree(out, ignore_errors=True); os.makedirs(out)
        opts = [D + '/ref/bin/finpng', '--quiet', '-l' + t[3:]] if t.startswith('fin') else [ME, '-q', '--colors' if t == 'colors' else '-' + t]
        s = time.perf_counter(); subprocess.run(opts + ['--strip', '--dir', out] + [src + n for n in names], check=True); R.setdefault(t, {})['seconds'] = round(time.perf_counter() - s, 1)
    jobs = []
    for t in tools:
        for n in names:
            o = (f'{D}/tiny/{SET}/' if t == 'tiny' else f'{D}/out/{SET}/{t}/') + n; b = open(o, 'rb').read(); h = hashlib.sha256(b).hexdigest()[:16]
            if R.setdefault(t, {}).get(n, [0, ''])[1] != h: jobs.append((t, n, len(b), h, o))
    # Large pictures need about 4 GB each, so few of them at a time.
    area = lambda j: np.prod(Image.open(j[4]).size); jobs.sort(key=area, reverse=True); big = [j for j in jobs if area(j) > 3e6]; rest = jobs[len(big):]
    with ProcessPoolExecutor(3) as few, ProcessPoolExecutor(7) as many:
        running = [(g, pool.map(measure, [(src + j[1], j[4]) for j in g])) for g, pool in ((big, few), (rest, many))]
        for group, m in running:
            for (t, n, size, h, _), v in zip(group, m): R[t][n] = [size, h, *(round(x, 5) for x in v)]
    os.makedirs(HERE + '/results', exist_ok=True); json.dump(R, open(cache, 'w'), indent=0, sort_keys=True)
    before = sum(os.path.getsize(src + n) for n in names); print(f'{len(names)} pictures, {before} bytes\n{"":8}{"bytes":>10}{"":7}{"seconds":>8} {"SSIMULACRA2":>12} {"lowest":>7} {"SSIM":>8} {"SSIM RGB":>8} {"PSNR":>6} {"CIEDE2000":>10}')
    for t in tools:
        v = [R[t][n] for n in names]; m = lambda k: st.mean(x[k] for x in v); total = sum(x[0] for x in v)
        print(f'{t:8}{total:>10} {100*total/before:5.1f}% {R[t].get("seconds", ""):>8} {m(2):12.1f} {min(x[2] for x in v):7.1f} {m(3):8.4f} {m(4):8.4f} {m(5):6.1f} {m(6):10.2f}')
    for a, b in [('colors', 'tiny')] + [(f'l{k}', f'fin{k}') for k in range(1, 6)]:
        if a not in tools or b not in tools: continue
        line = f'{a} against {b}: bytes {100*sum(R[a][n][0] for n in names)/sum(R[b][n][0] for n in names)-100:+.1f}%; better/worse: '
        print(line + ', '.join(f'{w} {sum(s*(R[a][n][k]-R[b][n][k]) > e for n in names)}/{sum(s*(R[a][n][k]-R[b][n][k]) < -e for n in names)}' for w, k, s, e in (('size', 0, -1, 0), ('SSIMULACRA2', 2, 1, .005), ('SSIM', 3, 1, 5e-5), ('SSIM RGB', 4, 1, 5e-5), ('PSNR', 5, 1, .05), ('CIEDE2000', 6, -1, .005))))
