# bpng for Rust

Make PNG files smaller, without loss or with a loss that is hard to see.

```toml
[dependencies]
bpng = { git = "https://github.com/donutnomad/bpng" }
```

```rust
use bpng::{optimize, Options};

let png = std::fs::read("photo.png")?;

let small = optimize(&png, &Options::lossless())?;
let small = optimize(&png, &Options::lossy(3))?;                 // 1 smallest, 5 finest
let small = optimize(&png, &Options::colors(256).strip(true))?;  // at most 256 colors, no metadata
```

| Option | |
|---|---|
| `lossy(1..=5)` | 1 smallest, with visible traces; 3 hard to notice in normal use; 5 almost indistinguishable |
| `colors(2..=256)` | at most that many colors, as close to the original as possible |
| `.effort(0..=4)` | 0 fastest, 2 default, 4 smallest |
| `.strip(true)` | drop metadata that does not affect rendering |
| `.alpha(true)` | allow changing the invisible color of fully transparent pixels |
| `.verify(false)` | skip decoding the result and comparing it |

- If no smaller file is found, you get an unchanged copy of the input.
- Calls may run in several threads at once. All of them share one budget of threads, one per processor
  unless you call `set_threads`.
- Lossy files can differ slightly from those of the command line tool, because the last digit of some
  calculations is rounded differently. Repeated calls give the same file.
- Prebuilt libraries for macOS and Linux (x86-64, arm64) and Windows (x86-64) are included. For other
  platforms install Zig 0.17.1 and use the git dependency above. The build script then makes the library.

MIT license. See [THIRD_PARTY.md](THIRD_PARTY.md) for the notice of the quality metric used inside.
