#!/usr/bin/env python3
"""bench.py DIR SET TOOL... [-j N] [--only substr] [--reps N] [--per] [--no-verify]

DIR is the directory made by setup.sh, SET is dev or test. Results of other tools are cached per file;
bpng always reruns. The default -j1 runs one process at a time so timings are meaningful.
Tools: fin:0-3, oxi:0-6|max, ects:9 (ECT --strict), zopfli:, me:ARGS (comma separated bpng arguments)."""
import json, math, os, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__)); ME = os.environ.get('BPNG', HERE + '/../zig-out/bin/bpng')
def cmd(t, i, o):
    k, _, a = t.partition(':')
    if k == 'fin': return [B + 'finpng', '-o' + a, '--strip', '--quiet', i, '--out', o]
    if k == 'finl': return [B + 'finpng', '-l' + a, '--strip', '--quiet', i, '--out', o]
    if k == 'oxi': return [B + 'oxipng', '-q', '--force', '-s', '-o', a, '--out', o, i]
    if k == 'zopfli': return [B + 'zopflipng', '-y', i, o]
    if k == 'ects': shutil.copy(i, o); return [B + 'ect', '-' + a, '-strip', '-quiet', '--strict', o]
    if k.startswith('me'): return [ME] + [x for x in a.split(',') if x] + ['--strip', '-q', i, '--out', o]
    raise SystemExit('unknown tool ' + t)
def run(t, i, o, reps):
    best = None
    for _ in range(reps):
        if os.path.exists(o): os.remove(o)
        c = cmd(t, i, o); s = time.perf_counter()
        p = subprocess.Popen(c, stdout=subprocess.PIPE, stderr=subprocess.STDOUT); out = p.stdout.read()
        _, st, ru = os.wait4(p.pid, 0); w = time.perf_counter() - s
        if st: print('FAILED', t, i, out[-300:]); return None
        if best is None or w < best[0]: best = (w, ru.ru_utime + ru.ru_stime)
    return best
def main():
    global B
    a = sys.argv[1:]; root = os.path.abspath(a[0]); st = a[1]; B = root + '/ref/bin/'; it = iter(a[2:])
    j, reps, only, per, ver, tools = 1, 1, '', False, True, []
    for x in it:
        if x == '-j': j = int(next(it))
        elif x == '--reps': reps = int(next(it))
        elif x == '--only': only = next(it)
        elif x == '--per': per = True
        elif x == '--no-verify': ver = False
        else: tools.append(x)
    d = f'{root}/corpus/{st}'; fs = sorted(f for f in os.listdir(d) if f.endswith('.png') and only in f); tab = {}
    os.makedirs(root + '/results', exist_ok=True)
    for t in tools:
        rp = f"{root}/results/{st}__{t.replace(':', '_').replace('/', '_')}__j{j}.json"
        res = json.load(open(rp)) if os.path.exists(rp) and not t.startswith('me') else {}
        od = tempfile.mkdtemp(dir=root)
        def one(f):
            o = f'{od}/{f}'; r = run(t, f'{d}/{f}', o, reps)
            if r is None: return
            ok = True
            if ver:
                p = subprocess.run([B + 'pngeq', f'{d}/{f}', o], capture_output=True, text=True); ok = p.returncode == 0
                if not ok: print('  NOT LOSSLESS', t, f, p.stdout.strip()[-150:])
            res[f] = [os.path.getsize(o), r[0], r[1], ok]; os.remove(o)
        with ThreadPoolExecutor(j) as ex: list(ex.map(one, [f for f in fs if f not in res]))
        shutil.rmtree(od); json.dump(res, open(rp, 'w')); tab[t] = res
    com = [f for f in fs if all(f in tab[t] for t in tools)]; b = tab[tools[0]]; S0 = sum(b[f][0] for f in com)
    print(f'{st}: {len(com)}/{len(fs)} files, relative to {tools[0]} (geo = mean per-file ratio)')
    for t in tools:
        r = tab[t]; S, W, C = (sum(r[f][k] for f in com) for k in range(3))
        g = math.exp(sum(math.log(r[f][0] / b[f][0]) for f in com) / len(com))
        print(f'{t:24s}{S:11d} {100*S/S0-100:+7.2f}% geo {100*g-100:+6.2f}%  wall {W:8.2f}s cpu {C:8.2f}s  smaller {sum(r[f][0] < b[f][0] for f in com):3d} bad {sum(not r[f][3] for f in com)}')
    if per:
        for f in com: print(f'{f[:46]:46s}', ' '.join(f'{tab[t][f][0]:9d}' if n == 0 else f'{100*tab[t][f][0]/b[f][0]-100:+8.2f}%' for n, t in enumerate(tools)))
main()
