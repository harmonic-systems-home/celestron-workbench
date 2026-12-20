use anyhow::{Result, ensure};
use clap::Parser;
use cwb_moon_stack::{Options, Ser, stack, tiff_out};
use std::path::PathBuf;

/// Stacks one tile's SER video of the Moon into a 16-bit TIFF.
#[derive(Parser)]
struct Args {
    video: PathBuf,
    out: PathBuf,
    /// Share of the frames to average, sharpest first (0 to 1).
    #[arg(long, default_value_t = 0.25)]
    share: f32,
    /// Align each frame as a whole only.
    #[arg(long)]
    no_local_shifts: bool,
    /// Choose the sharpest frames once for the whole picture.
    #[arg(long)]
    no_local_choice: bool,
    /// Writes how well two halves of the frames agree here, as JSON, and how
    /// many frames were stacked.
    #[arg(long)]
    detail: Option<PathBuf>,
}

fn main() -> Result<()> {
    let a = Args::parse();
    ensure!(a.share > 0.0 && a.share <= 1.0, "--share is from 0 to 1");
    let ser = Ser::open(&a.video)?;
    let s = stack(
        &ser,
        Options {
            share: a.share,
            local_shifts: !a.no_local_shifts,
            local_choice: !a.no_local_choice,
        },
    );
    tiff_out::write(&a.out, &s)?;
    if let Some(p) = &a.detail {
        let mut d = serde_json::to_value(&s.detail)?;
        d["frames"] = serde_json::json!({
            "used": s.used, "count": ser.count, "rejected": s.rejected,
        });
        std::fs::write(p, d.to_string() + "\n")?;
    }
    println!(
        "{} of {} frames{}{}; local shifts {:.2} px rms",
        s.used,
        ser.count,
        if s.rejected > 0 {
            format!(", {} didn't match", s.rejected)
        } else {
            String::new()
        },
        if s.aligned {
            ""
        } else {
            ", too little Moon to align on"
        },
        s.warp_rms,
    );
    Ok(())
}
