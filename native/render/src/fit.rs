//! Resizes pictures to fit an edge limit. Provider fits also cap output bytes;
//! thumbnails always use lossy WebP.

use image::buffer::ConvertBuffer;
use image::codecs::jpeg::JpegEncoder;
use image::imageops::FilterType;
use image::{
    DynamicImage, GenericImageView, ImageBuffer, ImageDecoder, ImageFormat, ImageReader, Limits,
    Pixel, Primitive, Rgba, Rgba32FImage,
};
use std::io::Cursor;
use webp::{Encoder, WebPConfig};

const WEBP_QUALITY: f32 = 85.0;
const WEBP_METHOD: i32 = 6;
const WEBP_MAX_EDGE: u32 = 16383;
const MAX_PICTURE_BYTES: usize = 5 * 1024 * 1024;

pub struct Fitted {
    pub bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub extension: &'static str,
}

impl Fitted {
    fn new(bytes: Vec<u8>, image: &DynamicImage, extension: &'static str) -> Self {
        Self {
            bytes,
            width: image.width(),
            height: image.height(),
            extension,
        }
    }
}

pub fn fit(bytes: &[u8], edge: u32) -> Result<Fitted, String> {
    if edge == 0 {
        return Err("the edge limit must be positive".into());
    }
    let (format, mut resized) = decode_and_resize(bytes, edge)?;
    let preferred = encode_preferred(&resized, format)?;
    if preferred.bytes.len() <= MAX_PICTURE_BYTES {
        return Ok(preferred);
    }
    drop(preferred);

    let (width, height) = resized.dimensions();
    let mut longer = width.max(height).min(WEBP_MAX_EDGE);
    if format == ImageFormat::WebP {
        longer = (longer * 3 / 4).max(1);
    }
    loop {
        let (w, h) = scaled(width, height, longer);
        if resized.dimensions() != (w, h) {
            resized = resize(&resized, w, h);
        }
        let encoded = webp_fit(&resized)?;
        if encoded.bytes.len() <= MAX_PICTURE_BYTES {
            return Ok(encoded);
        }
        if longer == 1 {
            break;
        }
        longer = longer * 3 / 4;
    }

    Err(format!(
        "cannot fit the image within {MAX_PICTURE_BYTES} bytes"
    ))
}

fn encode_preferred(image: &DynamicImage, format: ImageFormat) -> Result<Fitted, String> {
    let mut out = Cursor::new(Vec::new());
    let extension = match format {
        ImageFormat::Jpeg => {
            JpegEncoder::new_with_quality(&mut out, 90)
                .encode_image(&image.to_rgb8())
                .map_err(|e| e.to_string())?;
            "jpg"
        }
        ImageFormat::WebP => return webp_fit(image),
        _ => {
            image
                .write_to(&mut out, ImageFormat::Png)
                .map_err(|e| e.to_string())?;
            "png"
        }
    };
    Ok(Fitted::new(out.into_inner(), image, extension))
}

pub fn fit_webp(bytes: &[u8], edge: u32) -> Result<Fitted, String> {
    let (_, resized) = decode_and_resize(bytes, edge.min(WEBP_MAX_EDGE))?;
    webp_fit(&resized)
}

fn webp_fit(image: &DynamicImage) -> Result<Fitted, String> {
    let bytes = encode_webp(image)?;
    Ok(Fitted::new(bytes, image, "webp"))
}

fn decode_and_resize(bytes: &[u8], edge: u32) -> Result<(ImageFormat, DynamicImage), String> {
    let reader = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .map_err(|e| e.to_string())?;
    let format = reader.format().ok_or("not a PNG, JPEG, or WebP image")?;
    let image = decode_oriented(reader).map_err(|e| format!("cannot decode the image: {e}"))?;
    let (width, height) = scaled(image.width(), image.height(), edge);
    let resized = if (width, height) == (image.width(), image.height()) {
        image
    } else {
        resize(&image, width, height)
    };
    Ok((format, resized))
}

fn decode_oriented(reader: ImageReader<Cursor<&[u8]>>) -> image::ImageResult<DynamicImage> {
    let mut decoder = reader.into_decoder()?;
    // Account for the decoded pixels against the same budget as ImageReader::decode.
    let mut limits = Limits::default();
    limits.reserve(decoder.total_bytes())?;
    decoder.set_limits(limits)?;
    let orientation = decoder.orientation()?;
    let mut image = DynamicImage::from_decoder(decoder)?;
    image.apply_orientation(orientation);
    Ok(image)
}

fn resize(image: &DynamicImage, width: u32, height: u32) -> DynamicImage {
    match image {
        DynamicImage::ImageLumaA8(pixels) => resize_with_alpha(pixels, width, height).into(),
        DynamicImage::ImageLumaA16(pixels) => resize_with_alpha(pixels, width, height).into(),
        DynamicImage::ImageRgba8(pixels) => resize_with_alpha(pixels, width, height).into(),
        DynamicImage::ImageRgba16(pixels) => resize_with_alpha(pixels, width, height).into(),
        DynamicImage::ImageRgba32F(pixels) => resize_with_alpha(pixels, width, height).into(),
        _ => image.resize_exact(width, height, FilterType::Lanczos3),
    }
}

fn resize_with_alpha<P>(
    pixels: &ImageBuffer<P, Vec<P::Subpixel>>,
    width: u32,
    height: u32,
) -> ImageBuffer<P, Vec<P::Subpixel>>
where
    P: Pixel,
    P::Subpixel: Into<f32>,
    Rgba32FImage: ConvertBuffer<ImageBuffer<P, Vec<P::Subpixel>>>,
{
    // Lanczos samples channels independently. Associate color with alpha
    // during sampling so invisible source colors cannot tint visible edges.
    let mut resized =
        image::imageops::resize(&Premultiplied(pixels), width, height, FilterType::Lanczos3);
    for pixel in resized.pixels_mut() {
        let [red, green, blue, alpha] = pixel.0;
        *pixel = if alpha > 0.0 {
            Rgba([red / alpha, green / alpha, blue / alpha, alpha])
        } else {
            Rgba([0.0; 4])
        };
    }
    resized.convert()
}

// Present premultiplied samples without allocating another full-size input.
struct Premultiplied<'a, P: Pixel>(&'a ImageBuffer<P, Vec<P::Subpixel>>);

impl<P: Pixel> GenericImageView for Premultiplied<'_, P>
where
    P::Subpixel: Into<f32>,
{
    type Pixel = Rgba<f32>;

    fn dimensions(&self) -> (u32, u32) {
        self.0.dimensions()
    }

    fn get_pixel(&self, x: u32, y: u32) -> Self::Pixel {
        let scale = P::Subpixel::DEFAULT_MAX_VALUE.into();
        let [red, green, blue, alpha] = self
            .0
            .get_pixel(x, y)
            .to_rgba()
            .0
            .map(|sample| sample.into() / scale);
        Rgba([red * alpha, green * alpha, blue * alpha, alpha])
    }

    fn buffer_with_dimensions(&self, width: u32, height: u32) -> Rgba32FImage {
        let mut buffer = Rgba32FImage::new(width, height);
        buffer
            .set_color_space(self.0.color_space())
            .expect("color space from an image buffer is RGB");
        buffer
    }
}

fn encode_webp(image: &DynamicImage) -> Result<Vec<u8>, String> {
    let mut config = WebPConfig::new().map_err(|()| "cannot initialize WebP config")?;
    config.lossless = 0;
    config.quality = WEBP_QUALITY;
    config.method = WEBP_METHOD;
    config.use_sharp_yuv = 1;
    config.alpha_compression = 1;

    let width = image.width();
    let height = image.height();
    let has_transparency = image.color().has_alpha()
        && match image.as_rgba8() {
            Some(rgba) => rgba.pixels().any(|p| p.0[3] < 255),
            None => image.to_rgba8().pixels().any(|p| p.0[3] < 255),
        };

    let encoded = if has_transparency {
        let rgba = image.to_rgba8();
        Encoder::from_rgba(rgba.as_raw(), width, height)
            .encode_advanced(&config)
            .map_err(|e| format!("cannot encode WebP: {e:?}"))?
    } else {
        let rgb = image.to_rgb8();
        Encoder::from_rgb(rgb.as_raw(), width, height)
            .encode_advanced(&config)
            .map_err(|e| format!("cannot encode WebP: {e:?}"))?
    };
    Ok(encoded.to_vec())
}

/// The size `width` × `height` shrinks to so its longer edge is `edge`; an
/// image already inside keeps its size.
fn scaled(width: u32, height: u32, edge: u32) -> (u32, u32) {
    let longer = width.max(height);
    if longer <= edge {
        return (width, height);
    }
    let shrink =
        |side: u32| ((side as u64 * edge as u64 + longer as u64 / 2) / longer as u64).max(1) as u32;
    (shrink(width), shrink(height))
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #![proptest_config(crate::property::config(256))]

        // An image larger than the edge shrinks so its longer side lands on
        // the edge, keeps its aspect within rounding, and never loses a side.
        #[test]
        fn scaled_fits_the_longer_side_to_the_edge(
            width in 1u32..20_000,
            height in 1u32..20_000,
            edge in 1u32..20_000,
        ) {
            let (w, h) = scaled(width, height, edge);
            let longer = width.max(height);
            prop_assert_eq!(w.max(h), longer.min(edge));
            prop_assert!(w >= 1 && h >= 1);
            if longer <= edge {
                prop_assert_eq!((w, h), (width, height));
            } else {
                let expected = |side: u32| {
                    let pixels = f64::from(side) * f64::from(edge) / f64::from(longer);
                    pixels.round().max(1.0) as u32
                };
                prop_assert_eq!((w, h), (expected(width), expected(height)));
            }
        }
    }

    #[test]
    fn webp_fit_respects_the_codec_limit() {
        let mut png = Cursor::new(Vec::new());
        DynamicImage::new_rgb8(16384, 1)
            .write_to(&mut png, ImageFormat::Png)
            .unwrap();
        let input = png.into_inner();

        let fitted = fit_webp(&input, 16384).unwrap();
        let decoded =
            image::load_from_memory_with_format(&fitted.bytes, ImageFormat::WebP).unwrap();
        assert_eq!((fitted.width, fitted.height), (16383, 1));
        assert_eq!((decoded.width(), decoded.height()), (16383, 1));
        assert_eq!(fit(&input, 16384).unwrap().width, 16384);
    }

    #[test]
    fn fitting_a_camera_jpeg_keeps_its_display_orientation() {
        use image::ImageEncoder;

        let source = ImageBuffer::from_fn(40, 20, |x, _| {
            let shade: u8 = if x < 20 { 32 } else { 224 };
            image::Rgb([shade; 3])
        });
        let mut jpeg = Vec::new();
        let mut encoder = JpegEncoder::new_with_quality(&mut jpeg, 90);
        // A little-endian TIFF IFD containing only EXIF orientation 6 (90° clockwise).
        encoder
            .set_exif_metadata(
                b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0".to_vec(),
            )
            .unwrap();
        encoder.encode_image(&source).unwrap();

        for fitted in [fit(&jpeg, 20).unwrap(), fit_webp(&jpeg, 20).unwrap()] {
            let decoded = image::load_from_memory(&fitted.bytes).unwrap().to_rgb8();
            assert_eq!((fitted.width, fitted.height), (10, 20));
            assert_eq!(decoded.dimensions(), (10, 20));
            assert!(decoded.get_pixel(5, 2)[0] < 128);
            assert!(decoded.get_pixel(5, 17)[0] > 128);
        }
    }

    #[test]
    fn transparent_source_colors_do_not_bleed_into_visible_pixels() {
        let png = |hidden_red| {
            let image = DynamicImage::ImageRgba8(ImageBuffer::from_fn(32, 8, |x, _| {
                if x < 16 {
                    Rgba([0, 0, 0, 255])
                } else {
                    Rgba([hidden_red, 0, 0, 0])
                }
            }));
            let mut bytes = Cursor::new(Vec::new());
            image.write_to(&mut bytes, ImageFormat::Png).unwrap();
            bytes.into_inner()
        };

        for fit in [fit, fit_webp] {
            let decode = |hidden_red| {
                let output = fit(&png(hidden_red), 16).unwrap();
                image::load_from_memory(&output.bytes).unwrap().to_rgba8()
            };
            let clean = decode(0);
            let tinted = decode(255);
            assert!(clean.pixels().any(|pixel| (1..255).contains(&pixel[3])));
            assert!(
                clean
                    .pixels()
                    .zip(tinted.pixels())
                    .all(|(a, b)| { a[3] == b[3] && (a[3] == 0 || a == b) }),
                "hidden RGB affected the fitted pixels"
            );
        }
    }

    #[test]
    fn webp_fit_encodes_lossy_and_preserves_alpha() {
        let img = DynamicImage::ImageRgba8(ImageBuffer::from_fn(64, 32, |x, y| {
            let alpha = if x < 32 { 128 } else { 255 };
            Rgba([(x * 4) as u8, (y * 8) as u8, 200, alpha])
        }));
        let mut png = Cursor::new(Vec::new());
        img.write_to(&mut png, ImageFormat::Png).unwrap();
        let fitted = fit_webp(&png.into_inner(), 32).unwrap();
        assert_eq!(fitted.extension, "webp");
        assert_eq!((fitted.width, fitted.height), (32, 16));
        assert_eq!(&fitted.bytes[..4], b"RIFF");
        assert_eq!(&fitted.bytes[8..12], b"WEBP");
        let decoded = image::load_from_memory(&fitted.bytes).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (32, 16));
        assert!(decoded.color().has_alpha());
    }

    fn noisy_rgba(width: u32, height: u32) -> image::RgbaImage {
        let mut state = 1u32;
        ImageBuffer::from_fn(width, height, |x, _| {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            let [red, green, blue, _] = state.to_le_bytes();
            Rgba([red, green, blue, if x < width / 2 { 128 } else { 255 }])
        })
    }

    #[test]
    fn provider_fit_keeps_the_target_edge_of_a_compact_png() {
        use image::ImageEncoder;
        use image::codecs::png::{CompressionType, FilterType, PngEncoder};

        let source = ImageBuffer::from_fn(3000, 2000, |x, y| {
            let stripe = (x % 7 + y % 19) as u8;
            image::Rgb([
                stripe.wrapping_mul(57),
                stripe.wrapping_mul(67),
                stripe.wrapping_mul(89),
            ])
        });
        let mut input = Vec::new();
        PngEncoder::new_with_quality(&mut input, CompressionType::Best, FilterType::Adaptive)
            .write_image(source.as_raw(), 3000, 2000, image::ExtendedColorType::Rgb8)
            .unwrap();

        let fitted = fit(&input, 2000).unwrap();
        assert_eq!((fitted.width, fitted.height), (2000, 1333));
        assert!(fitted.bytes.len() > input.len());
        assert!(fitted.bytes.len() <= MAX_PICTURE_BYTES);
    }

    #[test]
    fn provider_fit_preserves_webp_and_its_alpha() {
        let rgba = noisy_rgba(256, 128);
        let input = Encoder::from_rgba(rgba.as_raw(), 256, 128).encode(40.0);

        let fitted = fit(&input, 192).unwrap();
        assert_eq!(fitted.extension, "webp");
        assert!(fitted.bytes.len() <= MAX_PICTURE_BYTES);
        let output = image::load_from_memory_with_format(&fitted.bytes, ImageFormat::WebP)
            .unwrap()
            .to_rgba8();
        let (width, height) = output.dimensions();
        assert_eq!((fitted.width, fitted.height), (width, height));
        assert_eq!((width, height), (192, 96));
        assert_eq!(output.get_pixel(width / 4, height / 2)[3], 128);
        assert_eq!(output.get_pixel(width * 3 / 4, height / 2)[3], 255);
    }

    #[test]
    fn provider_fit_does_not_exceed_five_mib_even_with_a_larger_input() {
        let mut png = Cursor::new(Vec::new());
        DynamicImage::ImageRgba8(noisy_rgba(1500, 1280))
            .write_to(&mut png, ImageFormat::Png)
            .unwrap();
        let input = png.into_inner();
        let limit = 5 * 1024 * 1024;
        assert!(input.len() > limit);
        let fitted = fit(&input, 1500).unwrap();
        assert!(
            fitted.bytes.len() <= limit,
            "fit was {} bytes",
            fitted.bytes.len()
        );
    }

    #[test]
    fn webp_fit_converts_jpeg_and_keeps_provider_fit_jpeg() {
        let img = DynamicImage::ImageRgb8(ImageBuffer::from_fn(64, 32, |x, y| {
            image::Rgb([(x * 4) as u8, (y * 8) as u8, 120])
        }));
        let mut jpg = Cursor::new(Vec::new());
        JpegEncoder::new_with_quality(&mut jpg, 90)
            .encode_image(&img.to_rgb8())
            .unwrap();
        let jpg_bytes = jpg.into_inner();

        let provider = fit(&jpg_bytes, 32).unwrap();
        assert_eq!(provider.extension, "jpg");

        let thumb = fit_webp(&jpg_bytes, 32).unwrap();
        assert_eq!(thumb.extension, "webp");
        assert_eq!(&thumb.bytes[..4], b"RIFF");
        assert_eq!(&thumb.bytes[8..12], b"WEBP");
    }
}
