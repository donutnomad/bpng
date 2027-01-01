<p align="center"><a href="https://donutnomad.github.io/bpng/zh/"><img src="docs/banner.zh-CN.png" alt="bpng：把 PNG 压小，差别你自己看"></a></p>

<p align="center">
  <a href="https://github.com/donutnomad/bpng/actions/workflows/ci.yml"><img src="https://github.com/donutnomad/bpng/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Zig-0.17.1-ffc928" alt="Zig 0.17.1">
  <img src="https://img.shields.io/badge/开发包-Rust%20%7C%20Go-1f7a57" alt="Rust 和 Go 开发包">
  <a href="LICENSE"><img src="https://img.shields.io/badge/许可-MIT-0f2a22" alt="MIT 许可"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <b>简体中文</b>
</p>

<p align="center">
  <a href="https://donutnomad.github.io/bpng/zh/"><b>在线对比和试用</b></a> ·
  <a href="#安装">安装</a> ·
  <a href="#三种压法">用法</a> ·
  <a href="#rust-和-go">Rust 和 Go</a> ·
  <a href="#实测">实测</a> ·
  <a href="#不占优的地方">不占优的地方</a> ·
  <a href="#原理">原理</a>
</p>

**bpng** 是用 Zig 写的 PNG 压缩工具，零依赖，可以在命令行、Rust、Go 和浏览器里用。

- **限色：** 和 TinyPNG 一样最多用 256 色。42 张测试图总体积比它小 5.9%，SSIMULACRA2 判定 42 张都更接近原图。[其他指标](#同样-256-色对-tinypng)有好有坏。
- **无损：** 总体积与 ECT 最高档相当（36.51 对 36.58 MB），耗时 11 秒对 261 秒。
- **有损：** 分五档，从最小到最清晰。

## 放大看

每行是同一处的局部，放大 4 倍。数字是 SSIMULACRA2 测出的画质，100 为完全相同，90 左右就很难看出差别。各工具都用默认设置。

| 原图 | TinyPNG | FinPNG -l3 | bpng --colors | bpng -l3 |
|:-:|:-:|:-:|:-:|:-:|
| <img src="docs/img/drill/crop-original.png" width="165" alt=""> | <img src="docs/img/drill/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/drill/crop-finpng.png" width="165" alt=""> | <img src="docs/img/drill/crop-colors.png" width="165" alt=""> | <img src="docs/img/drill/crop-lossy.png" width="165" alt=""> |
| 1.14 MB | 384 KB<br>画质 82.0 | 268 KB<br>画质 82.1 | **363 KB**<br>画质 85.0 | **272 KB**<br>画质 83.9 |
| <img src="docs/img/lake/crop-original.png" width="165" alt=""> | <img src="docs/img/lake/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/lake/crop-finpng.png" width="165" alt=""> | <img src="docs/img/lake/crop-colors.png" width="165" alt=""> | <img src="docs/img/lake/crop-lossy.png" width="165" alt=""> |
| 1.91 MB | 498 KB<br>画质 72.0 | 705 KB<br>画质 83.9 | **486 KB**<br>画质 75.1 | **721 KB**<br>画质 82.9 |
| <img src="docs/img/teton/crop-original.png" width="165" alt=""> | <img src="docs/img/teton/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/teton/crop-finpng.png" width="165" alt=""> | <img src="docs/img/teton/crop-colors.png" width="165" alt=""> | <img src="docs/img/teton/crop-lossy.png" width="165" alt=""> |
| 1.52 MB | 499 KB<br>画质 84.4 | 426 KB<br>画质 81.0 | **477 KB**<br>画质 87.4 | **368 KB**<br>画质 83.5 |
| <img src="docs/img/lathe/crop-original.png" width="165" alt=""> | <img src="docs/img/lathe/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/lathe/crop-finpng.png" width="165" alt=""> | <img src="docs/img/lathe/crop-colors.png" width="165" alt=""> | <img src="docs/img/lathe/crop-lossy.png" width="165" alt=""> |
| 1.22 MB | 462 KB<br>画质 77.6 | 283 KB<br>画质 81.4 | **367 KB**<br>画质 83.5 | **281 KB**<br>画质 83.6 |

[网页](https://donutnomad.github.io/bpng/zh/)上可以拖动分界线、放大到 8 倍，用热力图看改了哪里，也可以[直接压自己的图](https://donutnomad.github.io/bpng/zh/#try)，图片不会上传。

## 安装

命令行版从源码编译，只依赖 [Zig](https://ziglang.org/download/) 0.17.1：

```sh
git clone https://github.com/donutnomad/bpng
cd bpng
zig build                    # 生成 zig-out/bin/bpng，一个独立的可执行文件
```

## 三种压法

| | 命令 | 适合 |
|---|---|---|
| **无损** | `bpng *.png` | 像素不能变。默认原地替换，压不小就不动原文件 |
| **限色** | `bpng --colors --dir out *.png` | 原来用 TinyPNG 的场合，尽量贴近原图 |
| **有损** | `bpng -l3 --dir out *.png` | 想自己在体积和画质之间取舍 |

| 有损档位 | 效果 |
|---|---|
| `-l1` | 最小，能看出痕迹 |
| `-l2` | 偏小 |
| `-l3` | 默认，正常看不易察觉 |
| `-l4` | 偏清晰 |
| `-l5` | 几乎看不出差别 |

<details>
<summary><b>全部选项</b></summary>

| 选项 | 作用 |
|---|---|
| `-0` … `-4` | 压缩力度，0 最快，默认 2，4 最小 |
| `-l1` … `-l5`、`--lossy[=N]` | 有损档位，默认 3 |
| `--colors[=N]` | 最多 N 种颜色，2 到 256，默认 256 |
| `--out FILE`、`--dir DIR` | 写到指定文件或目录 |
| `--in-place` | 允许有损模式覆盖原图 |
| `--strip` | 去掉不影响显示的元数据 |
| `--alpha` | 允许改变全透明像素里看不见的颜色 |
| `--no-verify` | 跳过写盘前的核对 |
| `-j N` | 最多用 N 个线程 |
| `-q` | 只打印错误 |

</details>

**用着放心**

- **写盘前先核对：** 每个结果都重新解码并逐像素比对，不一致就不写文件。
- **不误伤原图：** 有损模式默认拒绝覆盖原文件。
- **透明度可靠：** 全透明的像素仍然全透明，不透明的仍然不透明。
- **支持动图：** APNG 会重新裁剪每一帧再压缩，只做无损。
- **结果可复现：** 同一个程序、同样的参数，用几个线程都得到同一个文件。

## Rust 和 Go

两个包都自带 macOS、Linux（x86-64 和 arm64）和 Windows（x86-64）的预编译库，不需要安装 Zig。

**Rust**（[详细说明](lib/rust)）

```toml
[dependencies]
bpng = { git = "https://github.com/donutnomad/bpng" }
```

```rust
use bpng::{optimize, Options};

let png = std::fs::read("photo.png")?;
let same = optimize(&png, &Options::lossless())?;                // 无损
let small = optimize(&png, &Options::lossy(3))?;                 // 有损，1 到 5 档
let few = optimize(&png, &Options::colors(256).strip(true))?;    // 限色，并去掉元数据
```

**Go**（[详细说明](lib/go)），使用 cgo，需要 C 编译器

```sh
go get github.com/donutnomad/bpng/lib/go
```

```go
import bpng "github.com/donutnomad/bpng/lib/go"

png, err := os.ReadFile("photo.png")
same, err := bpng.Optimize(png)                                  // 无损
small, err := bpng.Optimize(png, bpng.Lossy(3))                  // 有损，1 到 5 档
few, err := bpng.Optimize(png, bpng.Colors(256), bpng.Strip())   // 限色，并去掉元数据
```

其他语言可以用 [C 接口](lib)。

## 实测

测试集是 42 张公开图片，共 45.0 MB，有图标、照片、截图、贴图和透明素材。画质由 bpng 以外的程序测量：[py-ssimulacra2](https://github.com/Pacidus/py-ssimulacra2) 和 [scikit-image](https://scikit-image.org)。

### 同样 256 色，对 TinyPNG

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/chart-tinypng-zh-dark.svg">
  <img src="docs/img/chart-tinypng-zh-light.svg" alt="42 张图相对 TinyPNG 的体积和画质，所有点都在零线上方，32 个在左侧" width="800">
</picture>

| 42 张合计 | TinyPNG | bpng `--colors` | bpng 更好 / 更差 |
|---|---:|---:|---:|
| 总体积 | 13.88 MB | **13.06 MB** | 32 / 10 |
| SSIMULACRA2 | 84.7 | **88.9** | 42 / 0 |
| SSIM，亮度 | 0.9928 | **0.9939** | 33 / 4 |
| SSIM，RGB 三通道 | **0.9880** | 0.9863 | 12 / 28 |
| PSNR | 44.6 dB | 50.1 dB | 12 / 29 |
| 色差 | 0.84 | **0.75** | 35 / 1 |

色差（CIEDE2000）越低越好。bpng 的平均 PSNR 偏高，只是因为 5 张无损的图按 99 dB 计入。TinyPNG 总会去掉元数据，所以 bpng 也加了 `--strip`，不加时总体积小 5.4%。

### 有损档位，对 FinPNG

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/chart-levels-zh-dark.svg">
  <img src="docs/img/chart-levels-zh-light.svg" alt="bpng 和 FinPNG 五个档位的总体积与平均画质，数字见下表" width="800">
</picture>

| 档位 | FinPNG | bpng | FinPNG 画质 | bpng 画质 |
|---|---:|---:|---:|---:|
| `-l1` | 7.87 MB | **6.62 MB** | 69.3 | **73.2** |
| `-l2` | 8.80 MB | **7.58 MB** | 73.8 | **77.1** |
| `-l3`（默认） | 10.09 MB | 10.10 MB | 80.4 | **82.8** |
| `-l4` | **12.93 MB** | 13.46 MB | 86.7 | **87.9** |
| `-l5` | **15.33 MB** | 16.42 MB | 89.8 | **90.1** |

1 到 3 档 bpng 领先，只有色差例外：平均值是 bpng 更好，但 FinPNG 赢的张数略多。4 档接近，5 档 FinPNG 略好。如果最看重画质，用 `--colors` 更合适。

### 无损，42 张图的总耗时

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/chart-time-zh-dark.svg">
  <img src="docs/img/chart-time-zh-light.svg" alt="bpng -3 用 11.3 秒，FinPNG -o3 用 16.6 秒，oxipng 用 49.4 秒，ECT 用 261 秒，zopflipng 用 329 秒" width="800">
</picture>

名字下面是压缩后的总体积。和 FinPNG 同档位比，体积略小，耗时更短：

| 档位 | FinPNG | bpng | FinPNG 耗时 | bpng 耗时 |
|---|---:|---:|---:|---:|
| 0 | 41.46 MB | **40.66 MB** | 1.54 s | **0.40 s** |
| 1 | 37.36 MB | **37.29 MB** | 2.58 s | **1.58 s** |
| 2（默认） | 36.89 MB | **36.84 MB** | 3.98 s | **2.66 s** |
| 3 | 36.52 MB | **36.51 MB** | 17.19 s | **11.39 s** |

图中都不核对结果，表中都核对。1 到 3 档只小 0.05% 到 0.2%，也不是每张都赢。测试机是 12 核的 M4 Pro 虚拟机。

## 不占优的地方

- **有损档位慢：** 它要对每张图反复试压。42 张图用 `-l3` 要 26 秒，FinPNG 要 11 秒。
- **不是每张都更小：** `--colors` 有 10 张没能比 TinyPNG 小，最多大 31%，其中 5 张没有丢掉任何信息。
- **换个指标结论会变：** 按 PSNR 和 RGB 三通道的 SSIM 算，约三分之二的图是 TinyPNG 更接近原图。另外，bpng 内部也用自己实现的 SSIMULACRA2 来决定压多狠，所以这个指标对它有利。
- **没有盲测：** 画质结论来自测量和局部放大查看，没有请人做过主观评测。

全部数据、测量条件和复现方法见 [bench/README.zh-CN.md](bench/README.zh-CN.md)。

## 原理

```mermaid
flowchart LR
  A[读取 PNG] -->|有损| B[挑颜色<br>权衡误差和体积] --> C[测可见误差]
  C -->|太大或太小就换个力度| B
  C --> D[选像素格式<br>逐行选滤波]
  A -->|无损| D
  D --> E[最优解析<br>DEFLATE] --> F[重新解码核对<br>再写盘]
```

- **有损：** 对每个像素最小化“可见误差 + λ × 比特数”。平滑处要求更严，因为那里的噪点最显眼。
- **无损：** 先给各种滤波策略排名，高档位再按真实的比特价格逐行改选。
- **核对：** 编码时记下若干分段起点，各段并行解码并检查衔接处，和从头解码一样严格。

<details>
<summary><b>源码导览</b></summary>

- `png.zig`、`inflate.zig`：解码。反滤波和后续分析同时进行，不等整张图解完。
- `search.zig`、`deflate.zig`：无损。先给滤波策略排名，`-3` 起逐行改选，最后做最优解析。`turbo.zig` 是 `-0`。
- `verify.zig`：写盘前的核对。
- `lossy.zig`、`quant.zig`：有损。调色板、真彩、纯换色三种方法竞争。
- `ssim2.zig`：有损搜索时测量可见误差。`apng.zig`：动画帧重新裁剪。
- `capi.zig`：Rust 和 Go 包背后的接口。`wasm.zig`：浏览器版，用 `zig build web` 生成。

</details>

## 许可和致谢

bpng 使用 [MIT 许可](LICENSE)。其中一部分参照了 BSD 许可的代码，声明见 [THIRD_PARTY.md](THIRD_PARTY.md)。

- 风景照来自美国国家公园管理局，公有领域：[幼熊湖](https://commons.wikimedia.org/wiki/File:Cub_Lake_at_dawn_in_Rocky_Mountain_National_Park._NPS-Debra_Miller_%2818680833532%29.jpg)（NPS/Debra Miller，2007）、[大提顿山](https://commons.wikimedia.org/wiki/File:Morning_Light_on_Grand_Teton_%2840323150280%29.jpg)（NPS/Adams，2017）、[白沙丘](https://commons.wikimedia.org/wiki/File:Sunset_over_an_interdunal_area_%28fc947575-155d-451f-67bd-cd7fbd10c9ce%29.JPG)（NPS，2009）。
- 人像由 Alfred T. Palmer 在 1942 至 1943 年为美国政府拍摄，美国国会图书馆收藏，公有领域：[手电钻女工](https://commons.wikimedia.org/wiki/File:Operating_a_hand_drill_at_Vultee-Nashville,_woman_is_working_on_a_%22Vengeance%22_dive_bomber,_Tennessee_LCCN2017878542.jpg)、[红头巾女工](https://commons.wikimedia.org/wiki/File:Woman_worker_in_the_Douglas_Aircraft_Company_plant1942.jpg)、[车床女工](https://commons.wikimedia.org/wiki/File:Woman_machinist,_Douglas_Aircraft_Company,_Long_Beach,_Calif._LCCN2017878923.jpg)。
- 网页字体 Archivo 和 JetBrains Mono 使用 OFL 1.1 许可。测试图片抽自 [QOI 基准集](https://qoiformat.org/benchmark/)。
- TinyPNG、FinPNG、oxipng、ECT 和 zopflipng 是各自作者的项目，bpng 与它们没有关联。照片的拍摄者和收藏机构没有参与或认可本项目。
