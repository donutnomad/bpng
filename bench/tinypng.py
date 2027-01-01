#!/usr/bin/env python3
"""Compress a benchmark set with the TinyPNG API. Each new file uses one API credit.
usage: tinypng.py DIR SET [--limit N]
The API key is read from KEY=... in tiny.env at the project root and never printed.
Only files of the public benchmark corpus are uploaded. Results go to DIR/tiny/SET and are never fetched twice."""
import base64, json, os, sys, threading, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__)); D, SET = sys.argv[1], sys.argv[2]
limit = int(sys.argv[sys.argv.index('--limit') + 1]) if '--limit' in sys.argv else 10**9
src = f'{D}/corpus/{SET}/'; out = f'{D}/tiny/{SET}/'; os.makedirs(out, exist_ok=True)
key = None
for line in open(HERE + '/../tiny.env'):
    k, _, v = line.strip().partition('=')
    if k.replace('export ', '').strip() == 'KEY': key = v.strip().strip('"\'')
if not key: raise SystemExit('no KEY in tiny.env')
auth = 'Basic ' + base64.b64encode(('api:' + key).encode()).decode()
def call(url, data=None):
    r = urllib.request.Request(url, data=data, headers={'Authorization': auth, 'User-Agent': 'png-benchmark'})
    try: return urllib.request.urlopen(r, timeout=90)
    except urllib.error.HTTPError as e: raise SystemExit(f'TinyPNG answered {e.code}: ' + json.loads(e.read() or b'{}').get('message', ''))
used, lock = 0, threading.Lock()
def one(f):
    global used
    with call('https://api.tinify.com/shrink', open(src + f, 'rb').read()) as a: n = a.headers.get('Compression-Count'); loc = a.headers['Location']
    with call(loc) as a: b = a.read()
    with open(out + f + '.part', 'wb') as o: o.write(b)
    os.replace(out + f + '.part', out + f)
    with lock: used = max(int(n or 0), used)
fs = sorted(os.listdir(src))
with ThreadPoolExecutor(4) as ex: list(ex.map(one, [f for f in fs if not os.path.exists(out + f)][:limit]))
done = [f for f in fs if os.path.exists(out + f)]
print(f'{len(done)}/{len(fs)} files, {sum(os.path.getsize(src + f) for f in done)} -> {sum(os.path.getsize(out + f) for f in done)} bytes, credits used this month: {used or "unchanged"}')
