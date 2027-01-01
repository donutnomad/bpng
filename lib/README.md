# bpng as a library

| | |
|---|---|
| [`rust/`](rust) | the `bpng` crate |
| [`go/`](go) | the Go package `github.com/donutnomad/bpng/lib/go` |
| [`c/bpng.h`](c/bpng.h) | the C interface both are built on |

Both packages come with prebuilt static libraries for macOS and Linux (arm64 and amd64) and Windows
(amd64), so using them does not need Zig.

After a change to the encoder, rebuild those libraries for all platforms with Zig 0.17.1:

```sh
zig build sdk
```

`zig build lib` builds the C library for one target into `zig-out/lib`; add `-Dtarget=x86_64-linux-musl`
or any other target Zig knows.
