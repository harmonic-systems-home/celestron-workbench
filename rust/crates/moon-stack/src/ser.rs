//! SER videos: a 178-byte header, then raw frames.

use anyhow::{Context, Result, bail, ensure};
use std::path::Path;

const HEADER: usize = 178;

/// Where red sits in each 2×2 cell of a colour sensor, as (row, column).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pattern {
    Mono,
    Bayer { red: (usize, usize) },
}

pub struct Ser {
    pub width: usize,
    pub height: usize,
    pub count: usize,
    pub pattern: Pattern,
    /// Bytes per sample: 1 or 2.
    bytes: usize,
    /// For two-byte samples: least significant byte first.
    little: bool,
    /// The largest value a sample can hold.
    pub full_scale: f32,
    data: Vec<u8>,
}

impl Ser {
    pub fn open(path: &Path) -> Result<Self> {
        let data = std::fs::read(path).with_context(|| format!("reading {}", path.display()))?;
        Self::parse(data).with_context(|| format!("{}", path.display()))
    }

    pub fn parse(data: Vec<u8>) -> Result<Self> {
        ensure!(data.len() >= HEADER, "too short for a SER header");
        ensure!(&data[..14] == b"LUCAM-RECORDER", "not a SER video");
        let field = |i: usize| {
            let at = 18 + 4 * i;
            i32::from_le_bytes([data[at], data[at + 1], data[at + 2], data[at + 3]])
        };
        let size = |i: usize, what: &str| -> Result<usize> {
            let v = field(i);
            ensure!(v > 0, "{what} is {v}");
            Ok(v as usize)
        };
        let pattern = match field(0) {
            0 => Pattern::Mono,
            8 => Pattern::Bayer { red: (0, 0) },
            9 => Pattern::Bayer { red: (0, 1) },
            10 => Pattern::Bayer { red: (1, 0) },
            11 => Pattern::Bayer { red: (1, 1) },
            other => bail!("colour format {other} isn't supported"),
        };
        // As scripts/moon_process.py and the app read it: nonzero is little-endian.
        let little = field(1) != 0;
        let width = size(2, "width")?;
        let height = size(3, "height")?;
        let depth = size(4, "bit depth")?;
        let count = size(5, "frame count")?;
        ensure!(depth <= 16, "{depth} bits a sample isn't supported");
        ensure!(width >= 64 && height >= 64, "{width}×{height} is too small");
        let bytes = if depth <= 8 { 1 } else { 2 };
        let need = width
            .checked_mul(height)
            .and_then(|n| n.checked_mul(bytes))
            .and_then(|n| n.checked_mul(count))
            .and_then(|n| n.checked_add(HEADER))
            .context("impossible frame size")?;
        ensure!(
            data.len() >= need,
            "cut short: {} bytes of {need}",
            data.len()
        );
        Ok(Self {
            width,
            height,
            count,
            pattern,
            bytes,
            little,
            full_scale: if bytes == 1 { 255.0 } else { 65535.0 },
            data,
        })
    }

    /// Frame `i`'s samples, row by row.
    pub fn frame(&self, i: usize) -> Vec<f32> {
        let n = self.width * self.height * self.bytes;
        let raw = &self.data[HEADER + i * n..HEADER + (i + 1) * n];
        match (self.bytes, self.little) {
            (1, _) => raw.iter().map(|&v| f32::from(v)).collect(),
            (_, true) => raw
                .as_chunks::<2>()
                .0
                .iter()
                .map(|b| f32::from(u16::from_le_bytes(*b)))
                .collect(),
            (_, false) => raw
                .as_chunks::<2>()
                .0
                .iter()
                .map(|b| f32::from(u16::from_be_bytes(*b)))
                .collect(),
        }
    }
}

/// A SER file's bytes, for tests.
pub fn encode(width: usize, height: usize, color_id: i32, frames: &[Vec<u8>]) -> Vec<u8> {
    let mut out = vec![0u8; HEADER];
    out[..14].copy_from_slice(b"LUCAM-RECORDER");
    let fields = [
        color_id,
        0,
        width as i32,
        height as i32,
        8,
        frames.len() as i32,
    ];
    for (i, v) in fields.iter().enumerate() {
        out[18 + 4 * i..22 + 4 * i].copy_from_slice(&v.to_le_bytes());
    }
    for f in frames {
        out.extend_from_slice(f);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_back_what_was_written() {
        let frames = vec![vec![7u8; 64 * 66], vec![9u8; 64 * 66]];
        let s = Ser::parse(encode(64, 66, 8, &frames)).unwrap();
        assert_eq!((s.width, s.height, s.count), (64, 66, 2));
        assert_eq!(s.pattern, Pattern::Bayer { red: (0, 0) });
        assert!(s.frame(1).iter().all(|&v| v == 9.0));
    }

    #[test]
    fn refuses_a_file_cut_short_or_foreign() {
        let mut d = encode(64, 64, 8, &[vec![0; 64 * 64]]);
        d.pop();
        assert!(Ser::parse(d).is_err());
        assert!(Ser::parse(vec![0; 500]).is_err());
        assert!(Ser::parse(encode(64, 64, 8, &[])).is_err());
    }
}
