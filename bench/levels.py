#!/usr/bin/env python3
"""The lossless table: bpng -0 to -4 against FinPNG -o0 to -o3, each with and without checking its own result.
usage: levels.py DIR [SET]     DIR as made by setup.sh; BPNG names another binary
For each picture the programs take turns, and the best of several runs counts. bench/pngeq.c compares every result
with the original. -4 runs once. Writes bench/results/levels_SET.json. Takes about ten minutes; leave the computer alone."""
import json, os, subprocess, sys, tempfile, time
HERE = os.path.dirname(os.path.abspath(__file__)); D = os.path.abspath(sys.argv[1]); SET = sys.argv[2] if len(sys.argv) > 2 else 'test'
B = D + '/ref/bin/'; ME = os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng'); src = f'{D}/corpus/{SET}/'; names = sorted(n for n in os.listdir(src) if n.endswith('.png'))
ROUNDS = {0: 8, 1: 5, 2: 4, 3: 2, 4: 1}
def tools(k):
    me = [ME, f'-{k}', '--strip', '-q']; fin = [B + 'finpng', f'-o{k}', '--strip', '--quiet']
    return {f'bpng -{k}': me} if k == 4 else {f'fin -o{k}': fin, f'bpng -{k} no check': me + ['--no-verify'], f'fin -o{k} check': fin + ['--verify'], f'bpng -{k}': me}

R = {}
with tempfile.TemporaryDirectory(dir=D) as t:
    for k, rounds in ROUNDS.items():
        T = tools(k); best = {x: {} for x in T}
        for r in range(rounds):
            for n in names:
                # Every round starts with another program, so none always profits from a warm file cache.
                order = list(T); order = order[r % len(order):] + order[:r % len(order)]
                for x in order:
                    o = f'{t}/{order.index(x)}.png'
                    if os.path.exists(o): os.remove(o)
                    s = time.perf_counter(); subprocess.run(T[x] + [src + n, '--out', o], check=True, stdout=subprocess.DEVNULL); s = time.perf_counter() - s
                    if r == 0: subprocess.run([B + 'pngeq', src + n, o], check=True, stdout=subprocess.DEVNULL); best[x][n] = [os.path.getsize(o), s]
                    best[x][n][1] = min(best[x][n][1], s)
        for x, v in best.items():
            R[x] = {n: [b, round(s, 5)] for n, (b, s) in v.items()}; print(f'{x:20}{sum(b for b, _ in v.values()):>12,} {sum(s for _, s in v.values()):8.2f} s', flush=True)
        if k < 4:
            a, b = best[f'bpng -{k}'], best[f'fin -o{k}']; print(f'{"":20}bpng larger on {sum(a[n][0] > b[n][0] for n in names)} of {len(names)}', flush=True)
json.dump(R, open(f'{HERE}/results/levels_{SET}.json', 'w'), indent=0, sort_keys=True)
