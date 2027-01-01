//! Make PNG files smaller, without loss or with a loss that is hard to see.
//!
//! ```no_run
//! # fn main() -> Result<(), Box<dyn std::error::Error>> {
//! use bpng::{optimize, Options};
//!
//! let png = std::fs::read("photo.png")?;
//! let same_pixels = optimize(&png, &Options::lossless())?;
//! let much_smaller = optimize(&png, &Options::lossy(3))?; // levels 1 (smallest) to 5 (finest)
//! let like_tinypng = optimize(&png, &Options::colors(256).strip(true))?;
//! # Ok(())
//! # }
//! ```
//!
//! Everything works on bytes in memory and may be called from several threads at once; all calls share
//! one budget of threads, see [`set_threads`].

use std::{ffi::CStr, fmt, os::raw::c_char, os::raw::c_int, os::raw::c_uint, ptr, slice};

// See lib/c/bpng.h.
extern "C" {
    fn bpng_optimize(png: *const u8, len: usize, mode: c_int, value: c_int, effort: c_int, flags: c_uint, out: *mut *mut u8, out_len: *mut usize) -> c_int;
    fn bpng_free(data: *mut u8, len: usize);
    fn bpng_set_threads(n: usize);
    fn bpng_error(code: c_int) -> *const c_char;
    fn bpng_version() -> *const c_char;
}

/// What [`optimize`] may change and how hard it tries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Options {
    mode: c_int,
    value: u16,
    effort: u8,
    flags: c_uint,
}

impl Options {
    /// Every pixel stays the same.
    pub fn lossless() -> Self {
        Self { mode: 0, value: 0, effort: 2, flags: 0 }
    }
    /// Visible change is allowed. Level 1 gives the smallest files, with visible traces; 3 is hard to notice
    /// in normal use; 5 is almost indistinguishable. Animations stay lossless.
    pub fn lossy(level: u8) -> Self {
        Self { mode: 1, value: level.into(), ..Self::lossless() }
    }
    /// At most `n` colors, 2 to 256, as close to the original as possible. Animations stay lossless.
    pub fn colors(n: u16) -> Self {
        Self { mode: 2, value: n, ..Self::lossless() }
    }
    /// From 0 (fastest) to 4 (smallest files). The default is 2.
    pub fn effort(mut self, effort: u8) -> Self {
        self.effort = effort;
        self
    }
    /// Drop metadata that does not affect rendering.
    pub fn strip(self, on: bool) -> Self {
        self.flag(1, on)
    }
    /// Allow changing the invisible color of fully transparent pixels.
    pub fn alpha(self, on: bool) -> Self {
        self.flag(2, on)
    }
    /// Decode the result and compare it with what it should be. On by default.
    pub fn verify(self, on: bool) -> Self {
        self.flag(4, !on)
    }
    fn flag(mut self, bit: c_uint, on: bool) -> Self {
        self.flags = if on { self.flags | bit } else { self.flags & !bit };
        self
    }
}

/// Lossless, with effort 2.
impl Default for Options {
    fn default() -> Self {
        Self::lossless()
    }
}

/// Why a file could not be processed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Error {
    NotPng,
    Damaged,
    Truncated,
    /// More than 4 GiB of pixels.
    TooLarge,
    /// 16-bit animations.
    Unsupported,
    /// An option is out of range.
    BadOption,
    NoMemory,
    Internal,
}

const ERRORS: [Error; 8] =
    [Error::NotPng, Error::Damaged, Error::Truncated, Error::TooLarge, Error::Unsupported, Error::BadOption, Error::NoMemory, Error::Internal];

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let code = ERRORS.iter().position(|e| e == self).map_or(-1, |i| i as c_int + 1);
        // SAFETY: bpng_error returns a constant string for every code.
        f.write_str(&unsafe { CStr::from_ptr(bpng_error(code)) }.to_string_lossy())
    }
}

impl std::error::Error for Error {}

/// A smaller version of a PNG file, or an unchanged copy if none was found.
pub fn optimize(png: &[u8], options: &Options) -> Result<Vec<u8>, Error> {
    let (mut out, mut len) = (ptr::null_mut(), 0);
    // SAFETY: the library reads `png.len()` bytes and writes only to `out` and `len`.
    let code = unsafe {
        bpng_optimize(png.as_ptr(), png.len(), options.mode, options.value.into(), options.effort.into(), options.flags, &mut out, &mut len)
    };
    if code != 0 {
        return Err(ERRORS.get(code as usize - 1).copied().unwrap_or(Error::Internal));
    }
    // SAFETY: on success `out` holds `len` bytes that belong to us until bpng_free.
    unsafe {
        let small = slice::from_raw_parts(out, len).to_vec();
        bpng_free(out, len);
        Ok(small)
    }
}

/// Limit the threads that all calls together may use; 0, the default, means one per processor.
pub fn set_threads(n: usize) {
    // SAFETY: may be called at any time.
    unsafe { bpng_set_threads(n) }
}

/// The version of the bpng library.
pub fn version() -> &'static str {
    // SAFETY: a constant ASCII string.
    unsafe { CStr::from_ptr(bpng_version()) }.to_str().unwrap_or_default()
}
