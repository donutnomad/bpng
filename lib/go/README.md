# bpng for Go

Make PNG files smaller, without loss or with a loss that is hard to see.

```sh
go get github.com/donutnomad/bpng/lib/go
```

```go
import bpng "github.com/donutnomad/bpng/lib/go"

png, _ := os.ReadFile("photo.png")

small, err := bpng.Optimize(png)                                 // lossless
small, err = bpng.Optimize(png, bpng.Lossy(3))                   // lossy: 1 smallest, 5 finest
small, err = bpng.Optimize(png, bpng.Colors(256), bpng.Strip())  // at most 256 colors, no metadata
```

| Option | |
|---|---|
| `Lossy(1..5)` | 1 smallest, with visible traces; 3 hard to notice in normal use; 5 almost indistinguishable |
| `Colors(2..256)` | at most that many colors, as close to the original as possible |
| `Effort(0..4)` | 0 fastest, 2 default, 4 smallest |
| `Strip()` | drop metadata that does not affect rendering |
| `Alpha()` | allow changing the invisible color of fully transparent pixels |
| `NoVerify()` | skip decoding the result and comparing it |

- If no smaller file is found, you get an unchanged copy of the input.
- Errors can be compared with `errors.Is`: `ErrNotPNG`, `ErrDamaged`, `ErrTruncated`, and so on.
- Calls may run in several goroutines at once. All of them share one budget of threads, one per processor
  unless you call `SetThreads`.
- Lossy files can differ slightly from those of the command line tool, because the last digit of some
  calculations is rounded differently. Repeated calls give the same file.
- The package uses cgo, so it needs a C compiler. Prebuilt libraries for macOS and Linux (amd64, arm64) and
  Windows (amd64) are included.

MIT license. See [THIRD_PARTY.md](THIRD_PARTY.md) for the notice of the quality metric used inside.
