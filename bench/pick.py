"""Stratified, seeded dev/test split of the QOI benchmark suite. Tuning uses dev only."""
import os, random, shutil, struct, sys
os.chdir(sys.argv[1]); random.seed(20261231); root = 'qoi/images'
quota = {'icon_512':4,'icon_64':3,'photo_kodak':4,'photo_tecnick':3,'photo_wikipedia':3,'pngimg':4,'screenshot_game':5,'screenshot_web':4,'textures_photo':2,'textures_pk':3,'textures_pk01':2,'textures_pk02':2,'textures_plants':3}
def px(p):
    b = open(p, 'rb').read(24); w, h = struct.unpack('>II', b[16:24]); return w * h
for d in ('dev', 'test'): os.makedirs(d, exist_ok=True)
for c, q in quota.items():
    fs = sorted(f for f in os.listdir(f'{root}/{c}') if f.endswith('.png'))
    fs = [f for f in fs if px(f'{root}/{c}/{f}') <= 9_000_000]
    for i, f in enumerate(random.sample(fs, min(2 * q, len(fs)))):
        shutil.copy(f'{root}/{c}/{f}', f"{'dev' if i % 2 == 0 else 'test'}/{c}__{f}")
for d in ('dev', 'test'): print(d, len(os.listdir(d)), sum(os.path.getsize(f'{d}/{f}') for f in os.listdir(d)))
