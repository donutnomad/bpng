#!/usr/bin/env python3
"""Compare settings of the lossy mode at equal quality, many files at once (no timing).
usage: tune.py DIR LEVEL SETTING...     SETTING: options separated by spaces, '' for the defaults
Each file aims at the score FinPNG's lossy LEVEL reached; sizes are corrected for the remaining score difference
(3.5% per point) and given relative to FinPNG. SUB=all|half|other selects dev files under 1.5 MB, or with BIG=1 the others."""
import concurrent.futures as cf, json, math, os, subprocess, sys, itertools
HERE = os.path.dirname(os.path.abspath(__file__)); D, LEVEL = sys.argv[1], sys.argv[2]; sets = sys.argv[3:]
ME = os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng-lab'); src = D + '/corpus/dev/'; fs = [f for f in sorted(os.listdir(src))]
sub = os.environ.get('SUB', 'half'); fs = {'half': fs[::2], 'other': fs[1::2], 'all': fs}[sub]; fs = [f for f in fs if (os.path.getsize(src + f) >= 1500000) == bool(os.environ.get('BIG'))]
only = os.environ.get('ONLY'); fs = [f for f in fs if not only or any(x in f for x in only.split(','))]
cnt = itertools.count()
def score(a, b): return float(subprocess.run([ME, '--score', a, b], capture_output=True, text=True, check=True).stdout)
cache = f'{D}/results/tune_fin_{LEVEL}.json'; fin = json.load(open(cache)) if os.path.exists(cache) else {}
def fref(f):
    o = f'{D}/tune_{os.getpid()}_{next(cnt)}.png'
    subprocess.run([D + '/ref/bin/finpng', '-l' + LEVEL, '--strip', '--quiet', src + f, '--out', o], check=True); r = [os.path.getsize(o), score(src + f, o)]; os.remove(o); return r
def one(a):
    s, f = a; o = f'{D}/tune_{os.getpid()}_{next(cnt)}.png'
    p = subprocess.run([ME, os.environ.get('LEVEL', '-2'), '-q', '--strip', '--no-verify', '-j', '2', f'--lossy={ref[f][1]:.3f}'] + s.split() + [src + f, '--out', o], capture_output=True, text=True)
    if p.returncode: raise SystemExit(f'FAILED {s} {f} {p.stderr}')
    r = [os.path.getsize(o), score(src + f, o)]; os.remove(o); return r
with cf.ThreadPoolExecutor(5) as ex:
    todo = [f for f in fs if f not in fin]; ref = dict(fin); ref.update(zip(todo, ex.map(fref, todo)))
    if todo:
        os.makedirs(D + '/results', exist_ok=True); json.dump(ref, open(cache, 'w'))
    jobs = [(s, f) for f in fs for s in sets]; res = dict(zip(jobs, ex.map(one, jobs)))
cls = lambda f: f.split('__')[0].split('_')[0]
groups = sorted({cls(f) for f in fs}); adj = lambda s, f: math.log(res[s, f][0] / ref[f][0]) - float(os.environ.get('ADJ', '0.035')) * (res[s, f][1] - ref[f][1])
geo = lambda v: 100 * math.exp(sum(v) / len(v)) - 100
print(f'{"":<44}{"all":>7} ' + ' '.join(f'{g[:9]:>9}' for g in groups) + '   score-target')
for s in sets: print(f'{s or "(defaults)":<44}{geo([adj(s, f) for f in fs]):+6.1f}% ' + ' '.join(f'{geo([adj(s, f) for f in fs if cls(f) == g]):+8.1f}%' for g in groups) + f'   {sum(res[s, f][1] - ref[f][1] for f in fs) / len(fs):+.2f}')
if os.environ.get('PER'):
    for f in fs: print(f'   {f[:40]:<40} {ref[f][0]:>8} {ref[f][1]:5.1f} | ' + ' '.join(f'{res[s, f][0]:>8} {100 * math.exp(adj(s, f)) - 100:+6.1f}%' for s in sets))
