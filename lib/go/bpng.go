// Package bpng makes PNG files smaller, without loss or with a loss that is hard to see.
//
//	small, err := bpng.Optimize(png)                   // lossless
//	small, err := bpng.Optimize(png, bpng.Lossy(3))    // lossy, levels 1 (smallest) to 5 (finest)
//	small, err := bpng.Optimize(png, bpng.Colors(256)) // at most 256 colors
//
// Everything works on bytes in memory and may be called from several goroutines at once; all calls
// share one budget of threads, see [SetThreads]. The package uses cgo and comes with prebuilt libraries
// for macOS and Linux on amd64 and arm64, and for Windows on amd64.
package bpng

/*
#cgo darwin,amd64 LDFLAGS: ${SRCDIR}/libbpng_darwin_amd64.a
#cgo darwin,arm64 LDFLAGS: ${SRCDIR}/libbpng_darwin_arm64.a
#cgo linux,amd64 LDFLAGS: ${SRCDIR}/libbpng_linux_amd64.a -lm -lpthread
#cgo linux,arm64 LDFLAGS: ${SRCDIR}/libbpng_linux_arm64.a -lm -lpthread
#cgo windows,amd64 LDFLAGS: ${SRCDIR}/libbpng_windows_amd64.a -lntdll
#include "bpng.h"
*/
import "C"

import "unsafe"

// Error is a reason why a file could not be processed. Compare with errors.Is.
type Error int

const (
	ErrNotPNG      Error = C.BPNG_NOT_PNG
	ErrDamaged     Error = C.BPNG_DAMAGED
	ErrTruncated   Error = C.BPNG_TRUNCATED
	ErrTooLarge    Error = C.BPNG_TOO_LARGE   // more than 4 GiB of pixels
	ErrUnsupported Error = C.BPNG_UNSUPPORTED // 16-bit animations
	ErrBadOption   Error = C.BPNG_BAD_OPTION  // an option is out of range
	ErrNoMemory    Error = C.BPNG_NO_MEMORY
	ErrInternal    Error = C.BPNG_INTERNAL
)

func (e Error) Error() string { return "bpng: " + C.GoString(C.bpng_error(C.int(e))) }

type options struct {
	mode, value, effort C.int
	flags               C.uint
}

// An Option changes what [Optimize] does. Without any, it is lossless, with effort 2.
type Option func(*options)

// Lossy allows visible change. Level 1 gives the smallest files, with visible traces; 3 is hard to notice
// in normal use; 5 is almost indistinguishable. It replaces an earlier [Colors]. Animations stay lossless.
func Lossy(level int) Option {
	return func(o *options) { o.mode, o.value = C.BPNG_LOSSY, clamp(level) }
}

// Colors allows at most n colors, 2 to 256, and comes as close to the original as possible with them.
// It replaces an earlier [Lossy]. Animations stay lossless.
func Colors(n int) Option {
	return func(o *options) { o.mode, o.value = C.BPNG_COLORS, clamp(n) }
}

// Effort goes from 0 (fastest) to 4 (smallest files). The default is 2.
func Effort(n int) Option { return func(o *options) { o.effort = clamp(n) } }

// Strip drops metadata that does not affect rendering.
func Strip() Option { return func(o *options) { o.flags |= C.BPNG_STRIP } }

// Alpha allows changing the invisible color of fully transparent pixels.
func Alpha() Option { return func(o *options) { o.flags |= C.BPNG_ALPHA } }

// NoVerify skips decoding the result and comparing it with what it should be.
func NoVerify() Option { return func(o *options) { o.flags |= C.BPNG_NO_VERIFY } }

// Optimize returns a smaller version of a PNG file, or an unchanged copy if it finds none.
func Optimize(png []byte, opts ...Option) ([]byte, error) {
	o := options{effort: 2}
	for _, f := range opts {
		f(&o)
	}
	if len(png) == 0 {
		return nil, ErrNotPNG
	}
	var out *C.uint8_t
	var n C.size_t
	code := C.bpng_optimize((*C.uint8_t)(unsafe.Pointer(&png[0])), C.size_t(len(png)), o.mode, o.value, o.effort, o.flags, &out, &n)
	if code != C.BPNG_OK {
		return nil, Error(code)
	}
	defer C.bpng_free(out, n)
	return append([]byte(nil), unsafe.Slice((*byte)(out), int(n))...), nil
}

// SetThreads limits the threads that all calls together may use; 0, the default, means one per processor.
func SetThreads(n int) { C.bpng_set_threads(C.size_t(max(n, 0))) }

// Version is the version of the bpng library.
func Version() string { return C.GoString(C.bpng_version()) }

// clamp keeps numbers that are out of every range out of range when they become a C int.
func clamp(n int) C.int { return C.int(min(max(n, -1), 1000)) }
