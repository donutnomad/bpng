use bpng::{optimize, Error, Options};
use std::collections::HashSet;

const W: usize = 300;
const H: usize = 200;

/// Soft waves with a transparent corner.
fn picture() -> Vec<u8> {
    let mut px = Vec::new();
    for y in 0..H {
        for x in 0..W {
            let wave = |k: f64| (128.0 + 100.0 * (x as f64 / k).sin() * (y as f64 / (k + 9.0)).cos()) as u8;
            px.extend(if x + y < W / 4 { [0; 4] } else { [wave(23.0), wave(41.0), wave(67.0), 255] });
        }
    }
    let mut out = Vec::new();
    let mut e = png::Encoder::new(&mut out, W as u32, H as u32);
    e.set_color(png::ColorType::Rgba);
    e.write_header().unwrap().write_image_data(&px).unwrap();
    out
}

fn pixels(file: &[u8]) -> Vec<[u8; 4]> {
    let mut d = png::Decoder::new(file);
    d.set_transformations(png::Transformations::EXPAND | png::Transformations::ALPHA | png::Transformations::STRIP_16);
    let mut r = d.read_info().unwrap();
    let mut buf = vec![0; r.output_buffer_size()];
    let info = r.next_frame(&mut buf).unwrap();
    assert_eq!((info.width as usize, info.height as usize), (W, H));
    let n = info.color_type.samples();
    buf.chunks(n).take(W * H).map(|p| match n {
        2 => [p[0], p[0], p[0], p[1]],
        4 => [p[0], p[1], p[2], p[3]],
        _ => panic!("{n} channels"),
    }).collect()
}

#[test]
fn lossless_keeps_every_pixel() {
    let png = picture();
    for effort in 0..=3 {
        let small = optimize(&png, &Options::lossless().effort(effort)).unwrap();
        assert!(small.len() < png.len() || effort == 0 && small == png);
        assert!(pixels(&small) == pixels(&png), "effort {effort}");
    }
}

#[test]
fn lossy_levels_rise() {
    let png = picture();
    let mut last = 0;
    for level in 1..=5 {
        let n = optimize(&png, &Options::lossy(level)).unwrap().len();
        assert!(n >= last && n < png.len(), "level {level}: {n} bytes after {last}");
        last = n;
    }
    assert!(last < optimize(&png, &Options::default()).unwrap().len());
}

#[test]
fn colors_are_limited() {
    for n in [2, 16, 256] {
        let small = optimize(&picture(), &Options::colors(n).strip(true)).unwrap();
        assert!(pixels(&small).into_iter().collect::<HashSet<_>>().len() <= n.into());
    }
}

#[test]
fn errors() {
    let png = picture();
    let mut damaged = png.clone();
    damaged[png.len() / 2] ^= 0x55;
    let plain = Options::default();
    assert_eq!(optimize(b"", &plain), Err(Error::NotPng));
    assert_eq!(optimize(b"this is not a picture", &plain), Err(Error::NotPng));
    assert_eq!(optimize(&png[..png.len() / 2], &plain), Err(Error::Truncated));
    assert_eq!(optimize(&damaged, &plain), Err(Error::Damaged));
    for bad in [plain.effort(5), Options::lossy(0), Options::lossy(6), Options::colors(1), Options::colors(257)] {
        assert_eq!(optimize(&png, &bad), Err(Error::BadOption), "{bad:?}");
    }
    assert_eq!(Error::NotPng.to_string(), "not a PNG file");
    assert_eq!(Error::Internal.to_string(), "internal error");
}

#[test]
fn many_threads_at_once() {
    let png = picture();
    let want = optimize(&png, &Options::lossy(3)).unwrap();
    std::thread::scope(|s| {
        for i in 0..24 {
            let (png, want) = (&png, &want);
            s.spawn(move || {
                bpng::set_threads(1 + i % 5);
                assert!(optimize(png, &Options::lossy(3)).as_ref() == Ok(want));
            });
        }
    });
    bpng::set_threads(0);
}

#[test]
fn version_matches_the_crate() {
    assert_eq!(bpng::version(), env!("CARGO_PKG_VERSION"));
}

#[test]
fn small_stacks_are_enough() {
    let png = picture();
    std::thread::Builder::new()
        .stack_size(64 << 10)
        .spawn(move || {
            for options in [Options::lossless(), Options::lossy(3), Options::colors(256)] {
                assert!(optimize(&png, &options).is_ok());
            }
        })
        .unwrap()
        .join()
        .unwrap();
}
