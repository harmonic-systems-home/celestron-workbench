//! 16-bit TIFF, LZW.

use crate::stack::Stacked;
use anyhow::{Context, Result};
use std::{fs::File, io::BufWriter, path::Path};
use tiff::encoder::{Compression, TiffEncoder, colortype};

pub fn write(path: &Path, s: &Stacked) -> Result<()> {
    let file = File::create(path).with_context(|| format!("creating {}", path.display()))?;
    let mut enc = TiffEncoder::new(BufWriter::new(file))?.with_compression(Compression::Lzw);
    let (w, h) = (s.width as u32, s.height as u32);
    if s.channels == 3 {
        enc.write_image::<colortype::RGB16>(w, h, &s.pixels)?;
    } else {
        enc.write_image::<colortype::Gray16>(w, h, &s.pixels)?;
    }
    Ok(())
}
