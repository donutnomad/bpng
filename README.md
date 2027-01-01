<p align="center"><a href="https://donutnomad.github.io/bpng/"><img src="docs/banner.png" alt="bpng: smaller PNGs, judge the difference yourself"></a></p>

<p align="center">
  <a href="https://github.com/donutnomad/bpng/actions/workflows/ci.yml"><img src="https://github.com/donutnomad/bpng/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Zig-0.17.1-ffc928" alt="Zig 0.17.1">
  <img src="https://img.shields.io/badge/packages-Rust%20%7C%20Go-1f7a57" alt="Packages for Rust and Go">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-0f2a22" alt="MIT license"></a>
</p>

<p align="center">
  <b>English</b> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://donutnomad.github.io/bpng/"><b>Compare and try it online</b></a> ·
  <a href="#install">Install</a> ·
  <a href="#three-ways-to-compress">Use</a> ·
  <a href="#rust-and-go">Rust and Go</a> ·
  <a href="#measurements">Measurements</a> ·
  <a href="#where-it-is-not-better">Limits</a> ·
  <a href="#how-it-works">How it works</a>
</p>

**bpng** makes PNG files smaller. It is written in Zig without dependencies, and can be used from the command line, Rust, Go and the browser.

- **Limited colors:** at most 256 colors, like TinyPNG. Its files for 42 test pictures are 5.9% smaller in total, and SSIMULACRA2 rates all 42 closer to the original. [Other measures](#256-colors-against-tinypng) are mixed.
- **Lossless:** about the same size as the strongest level of ECT (36.51 and 36.58 MB), in 11 seconds instead of 261.
- **Lossy:** five levels, from smallest to finest.

## Close up

Each row shows the same detail, four times as large. The number is the quality measured by SSIMULACRA2: 100 is identical, and around 90 the difference is hard to see. Every tool runs with its default setting.

| Original | TinyPNG | FinPNG -l3 | bpng --colors | bpng -l3 |
|:-:|:-:|:-:|:-:|:-:|
| <img src="docs/img/drill/crop-original.png" width="165" alt=""> | <img src="docs/img/drill/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/drill/crop-finpng.png" width="165" alt=""> | <img src="docs/img/drill/crop-colors.png" width="165" alt=""> | <img src="docs/img/drill/crop-lossy.png" width="165" alt=""> |
| 1.14 MB | 384 KB<br>quality 82.0 | 268 KB<br>quality 82.1 | **363 KB**<br>quality 85.0 | **272 KB**<br>quality 83.9 |
| <img src="docs/img/lake/crop-original.png" width="165" alt=""> | <img src="docs/img/lake/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/lake/crop-finpng.png" width="165" alt=""> | <img src="docs/img/lake/crop-colors.png" width="165" alt=""> | <img src="docs/img/lake/crop-lossy.png" width="165" alt=""> |
| 1.91 MB | 498 KB<br>quality 72.0 | 705 KB<br>quality 83.9 | **486 KB**<br>quality 75.1 | **721 KB**<br>quality 82.9 |
| <img src="docs/img/teton/crop-original.png" width="165" alt=""> | <img src="docs/img/teton/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/teton/crop-finpng.png" width="165" alt=""> | <img src="docs/img/teton/crop-colors.png" width="165" alt=""> | <img src="docs/img/teton/crop-lossy.png" width="165" alt=""> |
| 1.52 MB | 499 KB<br>quality 84.4 | 426 KB<br>quality 81.0 | **477 KB**<br>quality 87.4 | **368 KB**<br>quality 83.5 |
| <img src="docs/img/lathe/crop-original.png" width="165" alt=""> | <img src="docs/img/lathe/crop-tinypng.png" width="165" alt=""> | <img src="docs/img/lathe/crop-finpng.png" width="165" alt=""> | <img src="docs/img/lathe/crop-colors.png" width="165" alt=""> | <img src="docs/img/lathe/crop-lossy.png" width="165" alt=""> |
| 1.22 MB | 462 KB<br>quality 77.6 | 283 KB<br>quality 81.4 | **367 KB**<br>quality 83.5 | **281 KB**<br>quality 83.6 |

On the [website](https://donutnomad.github.io/bpng/) you can drag the divider, zoom to 8×, see a heat map of the changes, and [compress your own picture](https://donutnomad.github.io/bpng/#try) without uploading it.

## Install

The command line tool is built from source. It needs only [Zig](https://ziglang.org/download/) 0.17.1:

```sh
git clone https://github.com/donutnomad/bpng
cd bpng
zig build                    # makes zig-out/bin/bpng, one program without dependencies
```

## Three ways to compress

| | Command | Good for |
|---|---|---|
| **Lossless** | `bpng *.png` | Pixels must not change. Files are replaced in place, and left alone if they cannot get smaller |
| **Limited colors** | `bpng --colors --dir out *.png` | Replacing TinyPNG, staying as close to the original as possible |
| **Lossy** | `bpng -l3 --dir out *.png` | Choosing between size and quality |

| Lossy level | Result |
|---|---|
| `-l1` | smallest, traces are visible |
| `-l2` | small |
| `-l3` | default, hard to notice in normal use |
| `-l4` | clear |
| `-l5` | almost indistinguishable |

<details>
<summary><b>All options</b></summary>

| Option | |
|---|---|
| `-0` … `-4` | effort: 0 is fastest, 2 is the default, 4 is smallest |
| `-l1` … `-l5`, `--lossy[=N]` | lossy level, 3 by default |
| `--colors[=N]` | at most N colors, 2 to 256, 256 by default |
| `--out FILE`, `--dir DIR` | write to this file or folder |
| `--in-place` | let lossy modes replace the original |
| `--strip` | drop metadata that does not affect rendering |
| `--alpha` | allow changing the invisible color of fully transparent pixels |
| `--no-verify` | skip the check before writing |
| `-j N` | use at most N threads |
| `-q` | print errors only |

</details>

**Safe to run**

- **Checked before writing:** every result is decoded again and compared pixel by pixel. If anything differs, no file is written.
- **Originals are safe:** lossy modes refuse to overwrite the original unless told to.
- **Reliable transparency:** fully transparent pixels stay fully transparent, opaque pixels stay opaque.
- **Animations:** the frames of an APNG are cropped again and compressed, always without loss.
- **Repeatable:** the same program with the same options makes the same file, whatever the number of threads.

## Rust and Go

Both packages come with prebuilt libraries for macOS, Linux (x86-64 and arm64) and Windows (x86-64), so they do not need Zig.

**Rust** ([details](lib/rust))

```toml
[dependencies]
bpng = { git = "https://github.com/donutnomad/bpng" }
```

```rust
use bpng::{optimize, Options};

let png = std::fs::read("photo.png")?;
let same = optimize(&png, &Options::lossless())?;
let small = optimize(&png, &Options::lossy(3))?;
let few = optimize(&png, &Options::colors(256).strip(true))?;
```

**Go** ([details](lib/go)), uses cgo and needs a C compiler

```sh
go get github.com/donutnomad/bpng/lib/go
```

```go
import bpng "github.com/donutnomad/bpng/lib/go"

png, err := os.ReadFile("photo.png")
same, err := bpng.Optimize(png)
small, err := bpng.Optimize(png, bpng.Lossy(3))
few, err := bpng.Optimize(png, bpng.Colors(256), bpng.Strip())
```

Other languages can use the [C interface](lib).

## Measurements

The test set has 42 public pictures, 45.0 MB in total: icons, photos, screenshots, textures and transparent images. Quality is measured by programs that are not part of bpng: [py-ssimulacra2](https://github.com/Pacidus/py-ssimulacra2) and [scikit-image](https://scikit-image.org).

### 256 colors, against TinyPNG

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/chart-tinypng-dark.svg">
  <img src="docs/img/chart-tinypng-light.svg" alt="Size and quality of 42 pictures compared with TinyPNG. All points are above zero, 32 are on the smaller side" width="800">
</picture>

| 42 pictures | TinyPNG | bpng `--colors` | bpng better / worse |
|---|---:|---:|---:|
| Total size | 13.88 MB | **13.06 MB** | 32 / 10 |
| SSIMULACRA2 | 84.7 | **88.9** | 42 / 0 |
| SSIM, brightness | 0.9928 | **0.9939** | 33 / 4 |
| SSIM, red green blue | **0.9880** | 0.9863 | 12 / 28 |
| PSNR | 44.6 dB | 50.1 dB | 12 / 29 |
| Color error | 0.84 | **0.75** | 35 / 1 |

Color error (CIEDE2000) is better when lower. The mean PSNR of bpng is high only because its five lossless pictures count as 99 dB. TinyPNG always removes metadata, so bpng ran with `--strip`. Without it the total is 5.4% smaller.

### Lossy levels, against FinPNG

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/chart-levels-dark.svg">
  <img src="docs/img/chart-levels-light.svg" alt="Total size against mean quality for five levels of bpng and FinPNG. The numbers are in the table below" width="800">
</picture>

| Level | FinPNG | bpng | FinPNG quality | bpng quality |
|---|---:|---:|---:|---:|
| `-l1` | 7.87 MB | **6.62 MB** | 69.3 | **73.2** |
| `-l2` | 8.80 MB | **7.58 MB** | 73.8 | **77.1** |
| `-l3` (default) | 10.09 MB | 10.10 MB | 80.4 | **82.8** |
| `-l4` | **12.93 MB** | 13.46 MB | 86.7 | **87.9** |
| `-l5` | **15.33 MB** | 16.42 MB | 89.8 | **90.1** |

bpng is ahead at levels 1 to 3, except in color error: bpng is better on average, but FinPNG wins slightly more of the pictures. At level 4 the two are close, and at level 5 FinPNG is slightly ahead. If quality matters most, `--colors` is the better choice.

### Lossless, total time for 42 pictures

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/chart-time-dark.svg">
  <img src="docs/img/chart-time-light.svg" alt="bpng -3 takes 11.3 seconds, FinPNG -o3 16.6, oxipng 49.4, ECT 261 and zopflipng 329" width="800">
</picture>

The compressed total is below each name. Level by level, bpng is slightly smaller than FinPNG and takes less time:

| Level | FinPNG | bpng | FinPNG time | bpng time |
|---|---:|---:|---:|---:|
| 0 | 41.46 MB | **40.66 MB** | 1.54 s | **0.40 s** |
| 1 | 37.36 MB | **37.29 MB** | 2.58 s | **1.58 s** |
| 2 (default) | 36.89 MB | **36.84 MB** | 3.98 s | **2.66 s** |
| 3 | 36.52 MB | **36.51 MB** | 17.19 s | **11.39 s** |

Both check their results in the table, and neither does in the chart. At levels 1 to 3 the sizes differ by only 0.05% to 0.2%, and bpng does not win every picture. Measured on a virtual machine with 12 cores of an M4 Pro.

## Where it is not better

- **Lossy levels are slow:** they try many settings for each picture. `-l3` needs 26 seconds for the 42 pictures, FinPNG needs 11.
- **Not every file is smaller:** with `--colors`, 10 of the 42 files are not smaller than those of TinyPNG, and one is 31% larger. Five of the 10 lost nothing at all.
- **Other measures disagree:** by PSNR and by SSIM of the color channels, TinyPNG is closer to the original on about two thirds of the pictures. bpng also uses its own version of SSIMULACRA2 inside to choose how strongly to compress, which helps it in that measure.
- **No blind test:** the conclusions rest on measurements and on looking at details. Nobody was asked to judge the pictures.

All numbers, conditions and the steps to repeat them: [bench/README.md](bench/README.md).

## How it works

```mermaid
flowchart LR
  A[Read PNG] -->|lossy| B[Choose colors,<br>weigh error against size] --> C[Measure the<br>visible error]
  C -->|too much or too little| B
  C --> D[Choose pixel format<br>and filters per row]
  A -->|lossless| D
  D --> E[Optimal parsing,<br>DEFLATE] --> F[Decode, compare,<br>write]
```

- **Lossy:** for every pixel it minimizes “visible error + λ × bits”. Smooth areas are treated more strictly, because noise is most visible there.
- **Lossless:** filter strategies are ranked first. Higher levels then choose again for each row with real bit prices.
- **Check:** the encoder remembers where segments begin. They are decoded in parallel, and their joints are checked too, so this is as strict as decoding from the start.

<details>
<summary><b>Source files</b></summary>

- `png.zig`, `inflate.zig`: decoding. Unfiltering and later analysis run at the same time.
- `search.zig`, `deflate.zig`: lossless. Ranking of filter strategies, choice per row from `-3`, optimal parsing. `turbo.zig` is `-0`.
- `verify.zig`: the check before writing.
- `lossy.zig`, `quant.zig`: lossy. Palette, true color and color replacement compete with each other.
- `ssim2.zig`: measures the visible error for the lossy search. `apng.zig`: crops animation frames again.
- `capi.zig`: the interface behind the Rust and Go packages. `wasm.zig`: the browser version, built with `zig build web`.

</details>

## License and credits

bpng is under the [MIT license](LICENSE). One part follows BSD-licensed code, whose notice is in [THIRD_PARTY.md](THIRD_PARTY.md).

- Landscapes from the US National Park Service, public domain: [Cub Lake](https://commons.wikimedia.org/wiki/File:Cub_Lake_at_dawn_in_Rocky_Mountain_National_Park._NPS-Debra_Miller_%2818680833532%29.jpg) (NPS/Debra Miller, 2007), [Grand Teton](https://commons.wikimedia.org/wiki/File:Morning_Light_on_Grand_Teton_%2840323150280%29.jpg) (NPS/Adams, 2017), [White Sands](https://commons.wikimedia.org/wiki/File:Sunset_over_an_interdunal_area_%28fc947575-155d-451f-67bd-cd7fbd10c9ce%29.JPG) (NPS, 2009).
- Portraits by Alfred T. Palmer for the US government, 1942 and 1943, Library of Congress, public domain: [hand drill](https://commons.wikimedia.org/wiki/File:Operating_a_hand_drill_at_Vultee-Nashville,_woman_is_working_on_a_%22Vengeance%22_dive_bomber,_Tennessee_LCCN2017878542.jpg), [red headscarf](https://commons.wikimedia.org/wiki/File:Woman_worker_in_the_Douglas_Aircraft_Company_plant1942.jpg), [lathe](https://commons.wikimedia.org/wiki/File:Woman_machinist,_Douglas_Aircraft_Company,_Long_Beach,_Calif._LCCN2017878923.jpg).
- The website uses the fonts Archivo and JetBrains Mono under the OFL 1.1. The test pictures are a sample of the [QOI benchmark set](https://qoiformat.org/benchmark/).
- TinyPNG, FinPNG, oxipng, ECT and zopflipng belong to their authors, and bpng is not connected with them. The photographers and archives do not endorse this project.
