//! On-device slide text notes via Windows.Media.Ocr (built into Windows 10+,
//! runs entirely on this laptop). No frame ever leaves the device: the mapped
//! BGRA frame is downsampled in memory, handed to the OS OCR engine, and only
//! the recognized text lines are kept. This is the local route - it replaces
//! any cloud vision upload, which remains unapproved and unused.
//!
//! OCR runs ONLY at a detected slide change (never per frame), only when the
//! owner turned the "Slide text notes" toggle on for this meeting.
//!
//! STATUS: downsampling unit-tested; the WinRT OCR call is compile-checked
//! and runtime-verified only on real hardware (owner's device test).

use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::core::Interface;
use windows::Storage::Streams::Buffer;
use windows::Win32::System::WinRT::IBufferByteAccess;

/// OcrEngine rejects frames above a documented pixel budget; keep inputs
/// modest. 1600px wide keeps slide text legible while staying well under
/// every documented engine limit.
const OCR_MAX_WIDTH: usize = 1600;
const OCR_MIN_WIDTH: usize = 640;

/// Tightly packed BGRA downsample of a mapped (row-pitched) frame.
/// Pure function: unit-tested with synthetic pixels.
pub fn downsample_bgra(
    bgra: &[u8],
    row_pitch: usize,
    width: usize,
    height: usize,
    max_width: usize,
) -> (Vec<u8>, usize, usize) {
    if width == 0 || height == 0 || row_pitch < width * 4 {
        return (Vec::new(), 0, 0);
    }
    let scale = if width > max_width {
        max_width as f64 / width as f64
    } else {
        1.0
    };
    let out_w = ((width as f64 * scale).round() as usize).max(1);
    let out_h = ((height as f64 * scale).round() as usize).max(1);
    let mut out = vec![0u8; out_w * out_h * 4];
    // Center-aligned nearest sampling: the -0.5 keeps each output pixel on
    // the source pixel at the CENTER of its box (identity at scale 1.0).
    // Without it, downscaled frames sample half a source pixel off.
    for oy in 0..out_h {
        let sy = ((oy as f64 + 0.5) / scale - 0.5).max(0.0).min(height as f64 - 1.0) as usize;
        let row = sy * row_pitch;
        for ox in 0..out_w {
            let sx = ((ox as f64 + 0.5) / scale - 0.5).max(0.0).min(width as f64 - 1.0) as usize;
            let s = row + sx * 4;
            let d = (oy * out_w + ox) * 4;
            if s + 4 <= bgra.len() {
                out[d..d + 4].copy_from_slice(&bgra[s..s + 4]);
            }
        }
    }
    (out, out_w, out_h)
}

/// Build a WinRT SoftwareBitmap from tightly packed BGRA bytes.
fn bitmap_from_bgra(bgra: &[u8], width: usize, height: usize) -> Result<SoftwareBitmap, String> {
    let len = width
        .checked_mul(height)
        .and_then(|px| px.checked_mul(4))
        .ok_or("ocr frame size overflow")?;
    if bgra.len() != len {
        return Err("ocr frame size mismatch".into());
    }
    let buffer =
        Buffer::Create(len as u32).map_err(|e| format!("ocr buffer: {e}"))?;
    {
        let access: IBufferByteAccess = buffer.cast().map_err(|e| format!("ocr access: {e}"))?;
        unsafe {
            let dst = access.Buffer().map_err(|e| format!("ocr buffer ptr: {e}"))?;
            std::ptr::copy_nonoverlapping(bgra.as_ptr(), dst, len);
        }
        buffer
            .SetLength(len as u32)
            .map_err(|e| format!("ocr buffer len: {e}"))?;
    }
    // windows 0.58: create an empty bitmap, then fill it from the buffer
    // (CopyFromBuffer is an instance method taking only the buffer).
    let bitmap = SoftwareBitmap::Create(BitmapPixelFormat::Bgra8, width as i32, height as i32)
        .map_err(|e| format!("ocr bitmap: {e}"))?;
    bitmap
        .CopyFromBuffer(&buffer)
        .map_err(|e| format!("ocr bitmap fill: {e}"))?;
    Ok(bitmap)
}

/// Recognize text lines in one mapped (row-pitched) frame, on-device.
pub fn recognize_bgra_frame(bgra: &[u8], row_pitch: usize, width: usize, height: usize) -> Result<Vec<String>, String> {
    let (packed, w, h) = downsample_bgra(bgra, row_pitch, width, height, OCR_MAX_WIDTH);
    recognize_packed_frame(&packed, w, h)
}

/// Recognize text lines in an already downsampled, tightly packed BGRA frame
/// (capture.rs copies one out at a detected slide change). Returns the lines
/// in reading order, blanks dropped. Failure is handled by the caller as an
/// honest absence of slide text, never silently fabricated.
pub fn recognize_packed_frame(packed: &[u8], w: usize, h: usize) -> Result<Vec<String>, String> {
    if w < OCR_MIN_WIDTH || h == 0 {
        return Err("captured window is too small for slide text".into());
    }
    let bitmap = bitmap_from_bgra(&packed, w, h)?;
    let engine = OcrEngine::TryCreateFromUserProfileLanguages()
        .map_err(|e| format!("slide text engine unavailable: {e}"))?;
    let result = engine
        .RecognizeAsync(&bitmap)
        .and_then(|op| op.get())
        .map_err(|e| format!("slide text read failed: {e}"))?;
    let lines = result.Lines().map_err(|e| format!("slide text lines: {e}"))?;
    let mut out = Vec::new();
    for line in lines {
        if let Ok(t) = line.Text() {
            let t = t.to_string().trim().to_string();
            if !t.is_empty() {
                out.push(t);
            }
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::downsample_bgra;

    #[test]
    fn downsample_packs_rows_and_picks_nearest_source_pixels() {
        // 4x2 source, row pitch padded to 20 bytes (5 pixels), distinct pixel values.
        let width = 4;
        let height = 2;
        let pitch = 20;
        let mut src = vec![0u8; pitch * height];
        for y in 0..height {
            for x in 0..width {
                let v = (y * width + x) as u8;
                let o = y * pitch + x * 4;
                src[o] = v; // B
                src[o + 1] = v + 100; // G
                src[o + 2] = 255; // R
                src[o + 3] = 255; // A
            }
        }
        let (out, w, h) = downsample_bgra(&src, pitch, width, height, 2);
        assert_eq!((w, h), (2, 1));
        assert_eq!(out.len(), 2 * 1 * 4);
        // Center-aligned mapping at scale 0.5: out px0 -> src x=0, y=0
        // (B=0, G=100); out px1 -> src x=2 (B=2, G=102).
        assert_eq!(out[0], 0);
        assert_eq!(out[1], 100);
        assert_eq!(out[2], 255);
        assert_eq!(out[4], 2);
        assert_eq!(out[5], 102);
        // No padding bytes leak into the packed output.
        assert!(out.chunks_exact(4).all(|px| px[2] == 255));
    }

    #[test]
    fn downsample_rejects_bad_geometry() {
        assert_eq!(downsample_bgra(&[], 0, 0, 0, 100).1, 0);
        assert_eq!(downsample_bgra(&[0u8; 8], 4, 2, 2, 100).1, 0);
    }
}
