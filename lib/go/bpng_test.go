package bpng_test

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"sync"
	"testing"

	bpng "github.com/donutnomad/bpng/lib/go"
)

// picture draws soft waves with a transparent corner.
func picture(t testing.TB, w, h int) []byte {
	t.Helper()
	m := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			wave := func(k float64) uint8 { return uint8(128 + 100*math.Sin(float64(x)/k)*math.Cos(float64(y)/(k+9))) }
			c := color.NRGBA{wave(23), wave(41), wave(67), 255}
			if x+y < w/4 {
				c = color.NRGBA{}
			}
			m.SetNRGBA(x, y, c)
		}
	}
	var b bytes.Buffer
	if err := png.Encode(&b, m); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func decode(t testing.TB, b []byte) image.Image {
	t.Helper()
	m, err := png.Decode(bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// worst is the largest difference of any channel of any pixel.
func worst(t testing.TB, a, b image.Image) int {
	t.Helper()
	if a.Bounds() != b.Bounds() {
		t.Fatalf("size changed from %v to %v", a.Bounds(), b.Bounds())
	}
	most := 0
	for y := a.Bounds().Min.Y; y < a.Bounds().Max.Y; y++ {
		for x := a.Bounds().Min.X; x < a.Bounds().Max.X; x++ {
			p := color.NRGBAModel.Convert(a.At(x, y)).(color.NRGBA)
			q := color.NRGBAModel.Convert(b.At(x, y)).(color.NRGBA)
			for _, d := range []int{int(p.R) - int(q.R), int(p.G) - int(q.G), int(p.B) - int(q.B), int(p.A) - int(q.A)} {
				most = max(most, d, -d)
			}
		}
	}
	return most
}

func TestLossless(t *testing.T) {
	in := picture(t, 300, 200)
	before := append([]byte(nil), in...)
	for effort := 0; effort <= 3; effort++ {
		out, err := bpng.Optimize(in, bpng.Effort(effort))
		if err != nil {
			t.Fatal(err)
		}
		if len(out) > len(in) || effort > 0 && len(out) == len(in) {
			t.Errorf("effort %d: %d bytes became %d", effort, len(in), len(out))
		}
		if d := worst(t, decode(t, in), decode(t, out)); d != 0 {
			t.Errorf("effort %d changed pixels by up to %d", effort, d)
		}
	}
	if !bytes.Equal(in, before) {
		t.Error("the input was changed")
	}
}

func TestLossy(t *testing.T) {
	in := picture(t, 300, 200)
	lossless, err := bpng.Optimize(in)
	if err != nil {
		t.Fatal(err)
	}
	last := 0
	for level := 1; level <= 5; level++ {
		out, err := bpng.Optimize(in, bpng.Lossy(level))
		if err != nil {
			t.Fatal(err)
		}
		if len(out) >= len(lossless) || len(out) < last {
			t.Errorf("level %d: %d bytes, lossless %d, level before %d", level, len(out), len(lossless), last)
		}
		if d := worst(t, decode(t, in), decode(t, out)); d == 0 || d > 90 {
			t.Errorf("level %d changed pixels by up to %d", level, d)
		}
		last = len(out)
	}
}

func TestColors(t *testing.T) {
	in := picture(t, 300, 200)
	for _, n := range []int{2, 16, 256} {
		out, err := bpng.Optimize(in, bpng.Colors(n), bpng.Strip())
		if err != nil {
			t.Fatal(err)
		}
		seen := map[color.Color]bool{}
		m := decode(t, out)
		for y := 0; y < 200; y++ {
			for x := 0; x < 300; x++ {
				seen[color.NRGBAModel.Convert(m.At(x, y))] = true
			}
		}
		if len(seen) > n {
			t.Errorf("Colors(%d) left %d colors", n, len(seen))
		}
	}
}

func TestErrors(t *testing.T) {
	in := picture(t, 64, 64)
	damaged := append([]byte(nil), in...)
	damaged[len(damaged)/2] ^= 0x55
	for _, c := range []struct {
		name string
		png  []byte
		opt  bpng.Option
		want error
	}{
		{"empty", nil, nil, bpng.ErrNotPNG},
		{"text", []byte("this is not a picture"), nil, bpng.ErrNotPNG},
		{"cut", in[:len(in)/2], nil, bpng.ErrTruncated},
		{"damaged", damaged, nil, bpng.ErrDamaged},
		{"effort", in, bpng.Effort(5), bpng.ErrBadOption},
		{"negative effort", in, bpng.Effort(-1 << 40), bpng.ErrBadOption},
		{"level 0", in, bpng.Lossy(0), bpng.ErrBadOption},
		{"level 6", in, bpng.Lossy(6), bpng.ErrBadOption},
		{"one color", in, bpng.Colors(1), bpng.ErrBadOption},
		{"many colors", in, bpng.Colors(1<<32 + 16), bpng.ErrBadOption},
	} {
		var opts []bpng.Option
		if c.opt != nil {
			opts = append(opts, c.opt)
		}
		out, err := bpng.Optimize(c.png, opts...)
		if !errors.Is(err, c.want) || out != nil {
			t.Errorf("%s: got %d bytes and error %v, want %v", c.name, len(out), err, c.want)
		}
	}
}

func TestConcurrent(t *testing.T) {
	defer bpng.SetThreads(0)
	in := picture(t, 400, 300)
	want, err := bpng.Optimize(in, bpng.Lossy(3))
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := 0; i < 24; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			bpng.SetThreads(1 + i%5)
			got, err := bpng.Optimize(in, bpng.Lossy(3))
			if err != nil || !bytes.Equal(got, want) {
				t.Errorf("call %d: %d bytes, want %d, error %v", i, len(got), len(want), err)
			}
		}(i)
	}
	wg.Wait()
}

func Example() {
	m := image.NewGray(image.Rect(0, 0, 200, 200))
	var b bytes.Buffer
	_ = png.Encode(&b, m)

	small, err := bpng.Optimize(b.Bytes(), bpng.Lossy(3), bpng.Strip())
	if err != nil {
		fmt.Println(err)
		return
	}
	fmt.Println(len(small) < b.Len())
	// Output: true
}
