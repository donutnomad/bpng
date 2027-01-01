#!/bin/sh
# Fetch the image corpus and the competing encoders into $1 (about 2.5 GB while unpacking).
# Usage: bench/setup.sh DIR
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1/ref/bin" "$1/corpus/qoi"; cd "$1"; root=$(pwd)
tools() {
  cd "$root/ref"
  gh release download v0.2.0 -R Moonvy/FinPNG -p 'finpng-*-macos-arm64.tar.gz' --clobber -D dl
  tar xzf dl/finpng-*.tar.gz -C dl && cp "$(find dl -name finpng -type f)" bin/
  gh release download v10.2.1 -R oxipng/oxipng -p '*aarch64-apple-darwin.tar.gz' --clobber -D dl
  tar xzf dl/oxipng-*.tar.gz -C dl && cp "$(find dl -name oxipng -type f)" bin/
  cc -O2 -o bin/pngeq "$here/pngeq.c" -lz
}
slow_tools() {
  cd "$root/ref"
  [ -d zopfli ] || git clone -q --depth 1 https://github.com/google/zopfli
  make -C zopfli -j4 zopflipng >/dev/null 2>&1 && cp zopfli/zopflipng bin/
  [ -d ect ] || git clone -q --depth 1 --recursive https://github.com/fhanau/Efficient-Compression-Tool ect
  python3 -m venv venv && venv/bin/pip -q install cmake 2>/dev/null
  mkdir -p ect/build && cd ect/build && ../../venv/bin/cmake ../src -DCMAKE_BUILD_TYPE=Release -DECT_FOLDER_SUPPORT=OFF >/dev/null 2>&1
  make -j4 >/dev/null 2>&1 && cp ect ../../bin/
}
corpus() {
  cd "$root/corpus"
  [ -d qoi/images ] || { curl -sSL --retry 3 https://qoiformat.org/benchmark/qoi_benchmark_suite.tar | tar xf - -C qoi; }
  python3 -I "$here/pick.py" .
}
tools & a=$!; slow_tools & b=$!; corpus & c=$!
wait $a && echo "tools ok"; wait $b && echo "slow tools ok"; wait $c && echo "corpus ok"
ls "$root/ref/bin"
