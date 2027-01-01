# 实测数据和复现方法

[English](README.md) · **简体中文**

所有命令都在仓库根目录运行。

测试集为 42 张公开图片（QOI 基准集抽样，共 45.0 MB：图标、照片、截图、贴图、透明素材）。测试机是 12 核的 M4 Pro 虚拟机，每次只运行一个程序，时间为 42 张图的总耗时。

## 无损

bpng 默认在写盘前核对结果，FinPNG 要加 `--verify` 才核对，所以两种设置都列出。

| 工具 | 总字节 | 耗时（都不核对） | 耗时（都核对） |
|---|---:|---:|---:|
| FinPNG -o0 | 41,463,197 | 0.33 s | 1.54 s |
| **bpng -0** | 40,656,298 | 0.33 s | 0.40 s |
| FinPNG -o1 | 37,356,705 | 1.85 s | 2.58 s |
| **bpng -1** | 37,291,391 | 1.52 s | 1.58 s |
| FinPNG -o2 | 36,886,207 | 3.29 s | 3.98 s |
| **bpng -2** | 36,836,503 | 2.60 s | 2.66 s |
| FinPNG -o3 | 36,523,858 | 16.57 s | 17.19 s |
| **bpng -3** | 36,506,221 | 11.34 s | 11.39 s |
| **bpng -4** | 36,449,441 | | 53 s |
| zopflipng | 37,216,551 | 328.6 s | |
| oxipng -o max | 36,804,112 | 49.4 s | |
| ECT -9 --strict | 36,584,103 | 260.6 s | |

- 同档位下总量都比 FinPNG 小（`-0` 小 1.9%，其余只小 0.05% 到 0.2%）。
- 这是总量，不是每张图都赢：`-1` 到 `-3` 各有四到五成的图比 FinPNG 略大。两边都不核对时，解码后不到 1.3 MB 的小图在 `-0` 合计慢一成左右，在 `-1` 慢 3%；`-0` 每张差不到 1 毫秒，`-1` 最多差 6 毫秒。
- 两种都用各自的默认设置时，`-0` 为 0.40 s 对 0.33 s，其余各档 bpng 更快。
- 计时时机器上还有别的程序在跑，两者交替运行、每张图取数次中的最好值。`-4` 和后三个工具只跑了一次。
- 全部输出都用另一个解码器（`bench/pngeq.c`）逐像素核对过。

## 有损

每个工具各出一组文件，都去掉元数据，再由 bpng 以外的程序测量：SSIMULACRA2 用 [py-ssimulacra2](https://github.com/Pacidus/py-ssimulacra2) 0.3.0，SSIM、PSNR 和 CIEDE2000 用 [scikit-image](https://scikit-image.org) 0.24。数值是 42 张图的平均。除 CIEDE2000 外都是越高越好。没有损失的图，PSNR 按 99 dB 计。

| 工具 | 总字节 | 耗时 | SSIMULACRA2 | 最低一张 | SSIM，亮度 | SSIM，RGB | PSNR | CIEDE2000 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| TinyPNG | 13,883,380 |  | 84.7 | 71.2 | 0.9928 | 0.9880 | 44.6 dB | 0.84 |
| **bpng --colors** | 13,064,976 | 2.8 s | 88.9 | 74.3 | 0.9939 | 0.9863 | 50.1 dB | 0.75 |
| FinPNG -l1 | 7,873,796 | 11.2 s | 69.3 | 0.7 | 0.9632 | 0.9410 | 35.5 dB | 1.81 |
| **bpng -l1** | 6,618,600 | 19.3 s | 73.2 | 43.4 | 0.9729 | 0.9579 | 37.4 dB | 1.57 |
| FinPNG -l2 | 8,801,053 | 11.4 s | 73.8 | 11.8 | 0.9709 | 0.9534 | 36.7 dB | 1.57 |
| **bpng -l2** | 7,584,466 | 16.9 s | 77.1 | 46.5 | 0.9786 | 0.9650 | 38.2 dB | 1.41 |
| FinPNG -l3 | 10,086,403 | 11.0 s | 80.4 | 49.6 | 0.9798 | 0.9635 | 38.6 dB | 1.38 |
| **bpng -l3** | 10,096,043 | 26.0 s | 82.8 | 68.5 | 0.9860 | 0.9754 | 40.2 dB | 1.16 |
| FinPNG -l4 | 12,932,579 | 10.9 s | 86.7 | 76.5 | 0.9882 | 0.9733 | 41.1 dB | 1.28 |
| **bpng -l4** | 13,464,086 | 22.4 s | 87.9 | 74.6 | 0.9911 | 0.9832 | 43.0 dB | 0.92 |
| FinPNG -l5 | 15,326,152 | 10.4 s | 89.8 | 84.7 | 0.9923 | 0.9808 | 43.1 dB | 1.08 |
| **bpng -l5** | 16,417,236 | 20.9 s | 90.1 | 81.6 | 0.9931 | 0.9868 | 44.6 dB | 0.82 |

bpng 更好 / 更差的图片数：

|  | 体积 | SSIMULACRA2 | SSIM，亮度 | SSIM，RGB | PSNR | CIEDE2000 |
|---|---:|---:|---:|---:|---:|---:|
| bpng --colors 对 TinyPNG | 32 / 10 | 42 / 0 | 33 / 4 | 12 / 28 | 12 / 29 | 35 / 1 |
| bpng -l1 对 FinPNG -l1 | 33 / 9 | 29 / 13 | 31 / 11 | 27 / 15 | 27 / 15 | 17 / 25 |
| bpng -l2 对 FinPNG -l2 | 37 / 5 | 30 / 12 | 32 / 10 | 26 / 14 | 29 / 13 | 17 / 25 |
| bpng -l3 对 FinPNG -l3 | 32 / 10 | 29 / 13 | 33 / 9 | 29 / 13 | 28 / 12 | 19 / 21 |
| bpng -l4 对 FinPNG -l4 | 27 / 15 | 28 / 14 | 26 / 13 | 23 / 17 | 31 / 10 | 19 / 21 |
| bpng -l5 对 FinPNG -l5 | 24 / 18 | 25 / 16 | 24 / 17 | 25 / 17 | 28 / 13 | 19 / 20 |

- **透明图：** py-ssimulacra2 会直接丢掉透明度，连看不见的颜色也拿去评。所以先把这些图分别放在白底和深色底上，取较差的结果。42 张里有 15 张是这样处理的，对所有工具都一样。
- **两种 SSIM：** 一种只看亮度，一种是红绿蓝三个通道的平均。两者对 TinyPNG 的结论相反，所以都列出来。
- **内部用的指标：** bpng 用自己实现的 SSIMULACRA2 来决定压多狠，所以这一列对它有利。
- **元数据：** TinyPNG 总会去掉元数据，所以其他工具也加了 `--strip`。不加时 `bpng --colors` 是 13.13 MB，比 TinyPNG 小 5.4%。
- **更大的 10 张：** `--colors` 有 10 张没能比 TinyPNG 小，其中 5 张没有丢掉任何信息，大 4% 到 31%。
- **耗时：** 计时时机器上还有别的程序在跑，秒数只能当大致参考。

## 数字的可信度

- 参数只在另外 42 张开发图上调，TinyPNG 的结果只用来诊断和最后比较。但测试集跑过不止一次：有两次发现大图偏弱，随后用开发集里的大图改进，所以它并非完全“没看过”。
- 画质结论来自测量和对几处局部的放大查看，没有做过盲测。

## 复现

```sh
bench/setup.sh DIR                              # 下载图片和对比工具，解包时约需 2.5 GB
zig build
python3 bench/levels.py DIR test                # 无损，bpng 和 FinPNG 逐档
python3 bench/bench.py DIR test oxi:max me:-3   # 无损，任选工具
python3 bench/tinypng.py DIR test               # 需要 tiny.env 里的 KEY=...，每张新图 1 次额度
pip install ssimulacra2 scikit-image pillow
python3 bench/judge.py DIR test                 # 有损，全部工具和档位
zig build test
```

不想测 TinyPNG，就写明要测哪些：`judge.py DIR test colors l3 fin3`。

`tune.py` 和 `ab.py` 只用来调参数。它们需要 `zig build lab`，用 bpng 自己测量，所以上面没有任何数字出自它们。

网页和 README 的图片、数据：

```sh
mkdir -p DIR/corpus/site
for n in lake drill teton red dunes lathe; do cp docs/img/$n/original.png DIR/corpus/site/$n.png; done
python3 bench/tinypng.py DIR site
python3 bench/site.py DIR                       # docs/img 和 docs/data.js
python3 bench/readme_art.py                     # 横幅、局部图和图表
zig build web                                   # docs/bpng.wasm
```
