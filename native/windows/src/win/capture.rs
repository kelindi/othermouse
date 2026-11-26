// Window screenshots: PrintWindow(PW_RENDERFULLCONTENT) renders the window itself, so occluded windows still capture;
// the result is cropped to the DWM frame and sent as a JPEG data URL (keeps 4K windows far below the 8 MiB frame).
use super::apps::frame;
use crate::rpc::DErr;
use base64::Engine;
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, GetWindowRect, IsIconic, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN};

const PW_RENDERFULLCONTENT: u32 = 2;
const JPEG_QUALITY: u8 = 85;

pub struct Shot {
    pub data_url: String,
    pub rect: RECT, // screen pixels the image covers
}

/// BGRA rows of `w`×`h` from a DC callback, then `crop` (in that bitmap's coordinates) → JPEG.
unsafe fn grab(w: i32, h: i32, crop: RECT, draw: impl FnOnce(HDC, HDC) -> bool) -> Result<String, DErr> {
    if w <= 0 || h <= 0 {
        return Err(DErr::unknown("The window has no visible area."));
    }
    let screen = GetDC(None);
    let mem = CreateCompatibleDC(Some(screen));
    let bmp = CreateCompatibleBitmap(screen, w, h);
    let old = SelectObject(mem, bmp.into());
    let drawn = draw(mem, screen);
    let mut bmi = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h, // top-down
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut bgra = vec![0u8; (w * h * 4) as usize];
    let lines = GetDIBits(mem, bmp, 0, h as u32, Some(bgra.as_mut_ptr().cast()), &mut bmi, DIB_RGB_COLORS);
    SelectObject(mem, old);
    let _ = DeleteObject(bmp.into());
    let _ = DeleteDC(mem);
    ReleaseDC(None, screen);
    if !drawn || lines == 0 {
        return Err(DErr::unknown("Could not capture the window."));
    }
    let (x0, y0) = (crop.left.clamp(0, w), crop.top.clamp(0, h));
    let (x1, y1) = (crop.right.clamp(x0, w), crop.bottom.clamp(y0, h));
    let (cw, ch) = ((x1 - x0) as usize, (y1 - y0) as usize);
    let mut rgb = Vec::with_capacity(cw * ch * 3);
    for y in y0 as usize..y1 as usize {
        for px in bgra[(y * w as usize + x0 as usize) * 4..(y * w as usize + x1 as usize) * 4].chunks_exact(4) {
            rgb.extend_from_slice(&[px[2], px[1], px[0]]);
        }
    }
    let mut jpeg = Vec::new();
    jpeg_encoder::Encoder::new(&mut jpeg, JPEG_QUALITY)
        .encode(&rgb, cw as u16, ch as u16, jpeg_encoder::ColorType::Rgb)
        .map_err(|e| DErr::unknown(format!("Could not encode the screenshot: {e}")))?;
    Ok(format!("data:image/jpeg;base64,{}", base64::engine::general_purpose::STANDARD.encode(jpeg)))
}

pub fn window(h: HWND) -> Result<Shot, DErr> {
    unsafe {
        if IsIconic(h).as_bool() {
            return Err(DErr::unknown("The window is minimized; restore it (activate_window) before taking a screenshot."));
        }
        let mut wr = RECT::default();
        GetWindowRect(h, &mut wr)?;
        let f = frame(h);
        let crop = RECT { left: f.left - wr.left, top: f.top - wr.top, right: f.right - wr.left, bottom: f.bottom - wr.top };
        let data_url = grab(wr.right - wr.left, wr.bottom - wr.top, crop, |mem, screen| {
            PrintWindow(h, mem, PRINT_WINDOW_FLAGS(PW_RENDERFULLCONTENT)).as_bool()
                || BitBlt(mem, 0, 0, wr.right - wr.left, wr.bottom - wr.top, Some(screen), wr.left, wr.top, SRCCOPY).is_ok()
        })?;
        Ok(Shot { data_url, rect: f })
    }
}

/// The whole virtual desktop (all monitors), as the user sees it.
pub fn desktop() -> Result<Shot, DErr> {
    unsafe {
        let (x, y) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
        let (w, h) = (GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN));
        let rect = RECT { left: x, top: y, right: x + w, bottom: y + h };
        let data_url = grab(w, h, RECT { left: 0, top: 0, right: w, bottom: h }, |mem, screen| BitBlt(mem, 0, 0, w, h, Some(screen), x, y, SRCCOPY).is_ok())?;
        Ok(Shot { data_url, rect })
    }
}
