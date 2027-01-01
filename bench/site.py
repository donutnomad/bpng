#!/usr/bin/env python3
"""Make the pictures and numbers of the page in docs/: every tool runs on the same six photographs.
usage: site.py DIR     DIR holds corpus/site (the originals) and tiny/site (made by tinypng.py DIR site)
Needs what judge.py needs, and judge.py's results for the test set. Writes docs/img/NAME/*.png and docs/data.js."""
import json, os, shutil, subprocess, sys
from concurrent.futures import ProcessPoolExecutor
from PIL import Image
from judge import measure
HERE = os.path.dirname(os.path.abspath(__file__)); D = sys.argv[1]; ME = os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng'); DOCS = HERE + '/../docs/'
NAMES = ['lake', 'drill', 'teton', 'red', 'dunes', 'lathe']
TOOLS = {'colors': [ME, '--colors', '--strip', '-q'], 'lossy': [ME, '-l3', '--strip', '-q'], 'finpng': [D + '/ref/bin/finpng', '-l3', '--strip', '--quiet'], 'tinypng': None}

if __name__ == '__main__':
    demo = {}; jobs = []
    for n in NAMES:
        src = f'{D}/corpus/site/{n}.png'; out = f'{DOCS}img/{n}/'; os.makedirs(out, exist_ok=True); shutil.copyfile(src, out + 'original.png'); demo[n] = {'original': {'bytes': os.path.getsize(src)}}
        i = Image.open(src).convert('RGB'); i.thumbnail((400, 400), Image.LANCZOS); i.save(out + 't.png'); subprocess.run([ME, '--colors', '--strip', '-q', out + 't.png', '--out', out + 'thumb.png'], check=True); os.remove(out + 't.png')
        for t, c in TOOLS.items():
            o = out + t + '.png'
            if c: subprocess.run(c + [src, '--out', o], check=True)
            else: shutil.copyfile(f'{D}/tiny/site/{n}.png', o)
            jobs.append((n, t, (src, o)))
    with ProcessPoolExecutor(6) as ex:
        for (n, t, (_, o)), (s2, ssim, rgb, psnr, delta) in zip(jobs, ex.map(measure, [j[2] for j in jobs])):
            demo[n][t] = {'bytes': os.path.getsize(o), 's2': round(s2, 1), 'ssim': round(ssim, 4), 'rgb': round(rgb, 4), 'psnr': round(psnr, 1), 'delta': round(delta, 2)}
    R = json.load(open(HERE + '/results/judge_test.json')); names = [n for n in R['tiny'] if n != 'seconds']
    # Name, size against TinyPNG in percent, score against TinyPNG, score
    dots = [[n.removesuffix('.png') if hasattr(str, 'removesuffix') else n[:-4], round(100 * R['colors'][n][0] / R['tiny'][n][0] - 100, 1), round(R['colors'][n][2] - R['tiny'][n][2], 1), round(R['colors'][n][2], 1)] for n in names]
    # Total size in MB, mean quality and seconds: the five levels of bpng and FinPNG, and the two that reduce to 256 colours
    point = lambda t: [round(sum(R[t][n][0] for n in names) / 1e6, 3), round(sum(R[t][n][2] for n in names) / len(names), 2)] + ([R[t]['seconds']] if 'seconds' in R[t] else [])
    levels = {'bpng': [point(f'l{k}') for k in range(1, 6)], 'finpng': [point(f'fin{k}') for k in range(1, 6)], 'tinypng': point('tiny'), 'colors': point('colors')}
    open(DOCS + 'data.js', 'w').write('// Made by bench/site.py\n' + ''.join(f'const {k} = {json.dumps(v)};\n' for k, v in (('DEMO', demo), ('DOTS', dots), ('LEVELS', levels))))
    for n in NAMES: print(n, {t: tuple(v.values()) for t, v in demo[n].items()})
    print(len(dots), 'dots', dots[:3])
