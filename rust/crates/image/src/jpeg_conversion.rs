//! Conversion of any readable image file to a JPEG that is as near to the
//! original as a JPEG can be, for a tool that replaces the original.
//!
//! The JPEG has full-resolution colour (4:4:4). The colours are not
//! converted: the profile of the source goes into the JPEG. The result is
//! decoded again and compared with the pixels that went in.

use std::io::Cursor;

use image::{
    ColorType, DynamicImage, ImageEncoder, ImageFormat, ImageReader, codecs::jpeg::JpegEncoder,
};

use crate::{
    color_management::apply_icc_profile_to_srgb,
    decode::decode_bytes_unconverted,
    error::{ImageError, ImageResult},
};

#[derive(Clone, Debug)]
pub struct ConvertedJpeg {
    pub jpeg: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub quality: u8,
    /// Peak signal-to-noise ratio in dB over all channels. Infinite when no
    /// pixel changed.
    pub psnr: f64,
}

#[derive(Clone, Debug)]
pub enum JpegConversion {
    Converted(ConvertedJpeg),
    /// The image has pixels that are not opaque. A JPEG cannot keep them.
    Transparent,
}

/// Tries `qualities` in order and returns the first result that reaches
/// `min_psnr`, else the result with the last quality.
///
/// `is_display_p3` is for a file that names its colour space in another way
/// than with an ICC profile (HEIF "nclx").
pub fn convert_to_jpeg(
    image_bytes: &[u8],
    is_display_p3: bool,
    qualities: &[u8],
    min_psnr: f64,
) -> ImageResult<JpegConversion> {
    let (image, icc_profile) = decode_bytes_unconverted(image_bytes)?;
    if has_transparency(&image) {
        return Ok(JpegConversion::Transparent);
    }

    let icc_profile = match icc_profile {
        None if is_display_p3 => Some(display_p3_profile()?),
        other => other,
    };
    let (rgb, icc_profile) = match icc_profile {
        Some(profile) if image.color().has_color() && is_rgb_profile(&profile) => {
            (image.into_rgb8(), Some(profile))
        }
        // A grey or CMYK profile does not describe RGB pixels.
        Some(profile) => (
            apply_icc_profile_to_srgb(image, Some(&profile)).into_rgb8(),
            None,
        ),
        None => (image.into_rgb8(), None),
    };
    let (width, height) = rgb.dimensions();

    let mut last = None;
    for &quality in qualities {
        let mut jpeg = Vec::new();
        let mut encoder = JpegEncoder::new_with_quality(&mut jpeg, quality);
        if let Some(profile) = &icc_profile {
            encoder
                .set_icc_profile(profile.clone())
                .map_err(|e| ImageError::Postprocess(format!("failed to keep the profile: {e}")))?;
        }
        encoder
            .write_image(rgb.as_raw(), width, height, ColorType::Rgb8.into())
            .map_err(|e| ImageError::Postprocess(format!("failed to encode JPEG: {e}")))?;

        let decoded = ImageReader::with_format(Cursor::new(&jpeg), ImageFormat::Jpeg)
            .decode()
            .map_err(|e| ImageError::Decode(format!("the new JPEG is not readable: {e}")))?
            .into_rgb8();
        if decoded.dimensions() != (width, height) {
            return Err(ImageError::Postprocess(
                "the new JPEG has different dimensions".to_string(),
            ));
        }
        let psnr = psnr(rgb.as_raw(), decoded.as_raw());
        let is_good = psnr >= min_psnr;
        last = Some(ConvertedJpeg {
            jpeg,
            width,
            height,
            quality,
            psnr,
        });
        if is_good {
            break;
        }
    }
    last.map(JpegConversion::Converted)
        .ok_or_else(|| ImageError::Postprocess("no JPEG quality given".to_string()))
}

fn has_transparency(image: &DynamicImage) -> bool {
    match image {
        DynamicImage::ImageRgba8(image) => image.pixels().any(|p| p.0[3] != u8::MAX),
        DynamicImage::ImageLumaA8(image) => image.pixels().any(|p| p.0[1] != u8::MAX),
        DynamicImage::ImageRgba16(image) => image.pixels().any(|p| p.0[3] != u16::MAX),
        DynamicImage::ImageLumaA16(image) => image.pixels().any(|p| p.0[1] != u16::MAX),
        other => {
            other.color().has_alpha() && other.to_rgba8().pixels().any(|p| p.0[3] != u8::MAX)
        }
    }
}

/// The colour space of the data is at byte 16 of an ICC profile.
fn is_rgb_profile(profile: &[u8]) -> bool {
    profile.get(16..20) == Some(b"RGB ".as_slice())
}

fn display_p3_profile() -> ImageResult<Vec<u8>> {
    moxcms::ColorProfile::new_display_p3()
        .encode()
        .map_err(|e| ImageError::Postprocess(format!("failed to make a P3 profile: {e}")))
}

fn psnr(a: &[u8], b: &[u8]) -> f64 {
    let sum: u64 = a
        .iter()
        .zip(b)
        .map(|(&a, &b)| u64::from(a.abs_diff(b)).pow(2))
        .sum();
    if sum == 0 {
        return f64::INFINITY;
    }
    let mean = sum as f64 / a.len() as f64;
    10.0 * (255.0 * 255.0 / mean).log10()
}

#[cfg(test)]
mod tests {
    use image::{ImageDecoder, RgbImage, RgbaImage};

    use super::*;

    const QUALITIES: [u8; 3] = [95, 98, 100];

    fn noisy(width: u32, height: u32) -> RgbImage {
        let mut seed = 7u32;
        RgbImage::from_fn(width, height, |x, y| {
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
            let noise = (seed >> 16) % 24;
            image::Rgb([
                (x * 200 / width + noise) as u8,
                (y * 200 / height + noise) as u8,
                ((x + y) % 200) as u8,
            ])
        })
    }

    fn png(image: DynamicImage, icc: Option<Vec<u8>>) -> Vec<u8> {
        let mut out = Vec::new();
        let mut encoder = image::codecs::png::PngEncoder::new(&mut out);
        if let Some(icc) = icc {
            encoder.set_icc_profile(icc).unwrap();
        }
        image.write_with_encoder(encoder).unwrap();
        out
    }

    fn converted(bytes: &[u8], p3: bool, min_psnr: f64) -> ConvertedJpeg {
        match convert_to_jpeg(bytes, p3, &QUALITIES, min_psnr).unwrap() {
            JpegConversion::Converted(jpeg) => jpeg,
            JpegConversion::Transparent => panic!("the image is opaque"),
        }
    }

    fn icc_of(jpeg: &[u8]) -> Option<Vec<u8>> {
        ImageReader::with_format(Cursor::new(jpeg), ImageFormat::Jpeg)
            .into_decoder()
            .unwrap()
            .icc_profile()
            .unwrap()
    }

    #[test]
    fn raises_the_quality_until_the_picture_is_good_enough() {
        let source = png(noisy(160, 120).into(), None);
        assert_eq!(converted(&source, false, 1.0).quality, 95);
        let best = converted(&source, false, 200.0);
        assert_eq!(best.quality, 100);
        assert!(best.psnr > 45.0, "psnr {}", best.psnr);
        assert_eq!((best.width, best.height), (160, 120));
    }

    #[test]
    fn keeps_the_colour_profile() {
        let profile = display_p3_profile().unwrap();
        let source = png(noisy(64, 64).into(), Some(profile.clone()));
        assert_eq!(icc_of(&converted(&source, false, 40.0).jpeg), Some(profile));
    }

    #[test]
    fn writes_a_profile_for_a_named_p3_colour_space() {
        let source = png(noisy(64, 64).into(), None);
        assert!(icc_of(&converted(&source, false, 40.0).jpeg).is_none());
        assert!(icc_of(&converted(&source, true, 40.0).jpeg).is_some());
    }

    #[test]
    fn refuses_transparent_pixels_but_not_an_opaque_alpha_channel() {
        let mut image = RgbaImage::from_pixel(16, 16, image::Rgba([10, 20, 30, 255]));
        let opaque = png(image.clone().into(), None);
        converted(&opaque, false, 40.0);
        image.get_pixel_mut(3, 3).0[3] = 254;
        let transparent = png(image.into(), None);
        assert!(matches!(
            convert_to_jpeg(&transparent, false, &QUALITIES, 40.0).unwrap(),
            JpegConversion::Transparent
        ));
    }

    /// Set `ENTE_CONVERT_SAMPLES` to a folder to print the result for each
    /// file in it.
    #[test]
    fn measure_samples() {
        let Some(folder) = std::env::var_os("ENTE_CONVERT_SAMPLES") else {
            return;
        };
        for entry in std::fs::read_dir(folder).unwrap() {
            let path = entry.unwrap().path();
            let bytes = std::fs::read(&path).unwrap();
            for quality in QUALITIES {
                let start = std::time::Instant::now();
                match convert_to_jpeg(&bytes, false, &[quality], 0.0) {
                    Ok(JpegConversion::Converted(r)) => eprintln!(
                        "{} {}x{} {} -> {} bytes, quality {}, {:.1} dB, {:?}",
                        path.file_name().unwrap().to_string_lossy(),
                        r.width,
                        r.height,
                        bytes.len(),
                        r.jpeg.len(),
                        r.quality,
                        r.psnr,
                        start.elapsed()
                    ),
                    other => eprintln!("{}: {:?}", path.display(), other.map(|_| "transparent")),
                }
            }
        }
    }
}
