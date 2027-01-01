# Measurements and how to repeat them

**English** · [简体中文](README.zh-CN.md)

Run all commands in the root of the repository.

The test set has 42 public pictures (a sample of the QOI benchmark set, 45.0 MB in total: icons, photos, screenshots, textures and transparent images). They ran on a virtual machine with 12 cores of an M4 Pro, one program at a time. Times are for all 42 pictures together.

## Lossless

bpng checks its result before writing it. FinPNG does so only with `--verify`, so both settings are listed.

| Tool | Total bytes | Time, no check | Time, with check |
|---|---:|---:|---:|
| FinPNG -o0 | 41,463,197 | 0.33 s | 1.54 s |
| **bpng -0** | 40,656,298 | 0.33 s | 0.40 s |
| FinPNG -o1 | 37,356,705 | 1.85 s | 2.58 s |
| **bpng -1** | 37,291,391 | 1.52 s | 1.58 s |
| FinPNG -o2 | 36,886,207 | 3.29 s | 3.98 s |
| **bpng -2** | 36,836,503 | 2.60 s | 2.66 s |
| FinPNG -o3 | 36,523,858 | 16.57 s | 17.19 s |
| **bpng -3** | 36,506,221 | 11.34 s | 11.39 s |
| **bpng -4** | 36,438,744 | | 187 s |
| zopflipng | 37,216,551 | 328.6 s | |
| oxipng -o max | 36,804,112 | 49.4 s | |
| ECT -9 --strict | 36,584,103 | 260.6 s | |

- At every level the total is smaller than with FinPNG: by 1.9% at `-0`, and by only 0.05% to 0.2% at the others.
- This is about totals. At `-1` to `-3`, 40 to 50% of the pictures are slightly larger than with FinPNG. When neither program checks its result, pictures below 1.3 MB of pixel data take about 10% longer in total at `-0` and 3% longer at `-1`. That is less than 1 ms each at `-0`, and up to 6 ms at `-1`.
- With the default setting of each tool, `-0` takes 0.40 s and FinPNG 0.33 s. At the other levels bpng is faster.
- Other programs were running during the measurement. bpng and FinPNG took turns, and the best of several runs counts for each picture. `-4` and the last three tools ran once.
- All results were compared with the originals pixel by pixel by a separate decoder (`bench/pngeq.c`).

## Lossy

Each tool made one set of files with metadata removed, and programs that are not part of bpng measured them: SSIMULACRA2 with [py-ssimulacra2](https://github.com/Pacidus/py-ssimulacra2) 0.3.0, and SSIM, PSNR and CIEDE2000 with [scikit-image](https://scikit-image.org) 0.24. The values are means over the 42 pictures. Everything is higher-is-better except CIEDE2000. A picture without any loss counts as 99 dB in PSNR.

| Tool | Total bytes | Time | SSIMULACRA2 | lowest | SSIM, brightness | SSIM, RGB | PSNR | CIEDE2000 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| TinyPNG | 13,883,380 |  | 84.7 | 71.2 | 0.9928 | 0.9880 | 44.6 dB | 0.84 |
| **bpng --colors** | 12,978,742 | 10.6 s | 89.0 | 74.8 | 0.9939 | 0.9864 | 50.2 dB | 0.74 |
| FinPNG -l1 | 7,873,796 | 11.2 s | 69.3 | 0.7 | 0.9632 | 0.9410 | 35.5 dB | 1.81 |
| **bpng -l1** | 6,580,361 | 25.0 s | 72.5 | 39.3 | 0.9729 | 0.9580 | 37.3 dB | 1.58 |
| FinPNG -l2 | 8,801,053 | 11.4 s | 73.8 | 11.8 | 0.9709 | 0.9534 | 36.7 dB | 1.57 |
| **bpng -l2** | 7,528,018 | 22.5 s | 76.9 | 52.8 | 0.9794 | 0.9658 | 38.2 dB | 1.42 |
| FinPNG -l3 | 10,086,403 | 10.8 s | 80.4 | 49.6 | 0.9798 | 0.9635 | 38.6 dB | 1.38 |
| **bpng -l3** | 10,118,563 | 32.4 s | 82.8 | 68.5 | 0.9862 | 0.9754 | 40.2 dB | 1.16 |
| FinPNG -l4 | 12,932,579 | 10.7 s | 86.7 | 76.5 | 0.9882 | 0.9733 | 41.1 dB | 1.28 |
| **bpng -l4** | 13,534,203 | 28.3 s | 87.9 | 75.7 | 0.9910 | 0.9830 | 42.9 dB | 0.92 |
| FinPNG -l5 | 15,326,152 | 10.7 s | 89.8 | 84.7 | 0.9923 | 0.9808 | 43.1 dB | 1.08 |
| **bpng -l5** | 16,389,628 | 23.6 s | 90.1 | 81.6 | 0.9932 | 0.9868 | 44.6 dB | 0.83 |

Number of pictures on which bpng is better / worse:

|  | Size | SSIMULACRA2 | SSIM, brightness | SSIM, RGB | PSNR | CIEDE2000 |
|---|---:|---:|---:|---:|---:|---:|
| bpng --colors against TinyPNG | 30 / 12 | 42 / 0 | 32 / 4 | 13 / 28 | 13 / 29 | 37 / 1 |
| bpng -l1 against FinPNG -l1 | 33 / 9 | 26 / 16 | 32 / 10 | 27 / 15 | 26 / 14 | 17 / 25 |
| bpng -l2 against FinPNG -l2 | 35 / 7 | 26 / 16 | 32 / 10 | 28 / 13 | 30 / 12 | 17 / 22 |
| bpng -l3 against FinPNG -l3 | 32 / 10 | 28 / 14 | 31 / 11 | 27 / 15 | 28 / 11 | 20 / 21 |
| bpng -l4 against FinPNG -l4 | 26 / 16 | 28 / 14 | 27 / 14 | 24 / 17 | 30 / 12 | 20 / 22 |
| bpng -l5 against FinPNG -l5 | 24 / 18 | 25 / 16 | 24 / 17 | 25 / 17 | 28 / 13 | 19 / 20 |

- **Transparency:** py-ssimulacra2 drops the transparency of a picture and would judge colors that nobody can see. So these pictures are first put on a white page and on a dark one, and the worse result counts. This applies to 15 of the 42 pictures, for all tools.
- **Two kinds of SSIM:** one is computed from brightness, the other is the mean of the red, green and blue channels. They disagree about TinyPNG, so both are listed.
- **Metric used inside:** bpng uses its own version of SSIMULACRA2 to choose how strongly to compress. This helps it in that column.
- **Metadata:** TinyPNG always removes it, so the other tools ran with `--strip`. Without it `bpng --colors` makes 13.05 MB, which is 6.0% smaller than TinyPNG.
- **The 12 larger files:** compared with TinyPNG, `--colors` makes 12 files that are not smaller. Five of them lost nothing at all and are 5% to 31% larger.
- **Time:** other programs were running, so take the seconds as a rough guide.

## How far to trust the numbers

- Settings were tuned on 42 other pictures only. The TinyPNG results served for diagnosis and for the final comparison. Still, the test set ran more than once: twice it showed a weakness with large pictures, which was then improved with large pictures of the development set. So it is not completely unseen.
- The conclusions about quality rest on measurements and on looking at a few details. There was no blind test.

## Repeat them

```sh
bench/setup.sh DIR                              # downloads pictures and tools, needs about 2.5 GB while unpacking
zig build
python3 bench/levels.py DIR test                # lossless, bpng and FinPNG
python3 bench/bench.py DIR test oxi:max me:-3   # lossless, any two tools
python3 bench/tinypng.py DIR test               # needs KEY=... in tiny.env, one credit per new picture
pip install ssimulacra2 scikit-image pillow
python3 bench/judge.py DIR test                 # lossy, all tools and levels
zig build test
```

Leave TinyPNG out by naming the tools: `judge.py DIR test colors l3 fin3`.

`tune.py` and `ab.py` were used for tuning. They need `zig build lab` and measure with bpng itself, so none of the numbers above come from them.

Pictures and data of the website and the READMEs:

```sh
mkdir -p DIR/corpus/site
for n in lake drill teton red dunes lathe; do cp docs/img/$n/original.png DIR/corpus/site/$n.png; done
python3 bench/tinypng.py DIR site
python3 bench/site.py DIR                       # docs/img and docs/data.js
python3 bench/readme_art.py                     # banners, close-ups and charts
zig build web                                   # docs/bpng.wasm
```
