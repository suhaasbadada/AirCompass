use std::{f64::consts::TAU, mem::MaybeUninit, slice};

mod route;

const RATE: u32 = 48_000;
const PULSE: u32 = RATE * 260 / 1000;
const SPACING: u32 = RATE * 320 / 1000;

fn render(frequency: f64, main: &mut [MaybeUninit<f32>], other: &mut [MaybeUninit<f32>]) {
    for (frame, (near, far)) in main.iter_mut().zip(other).enumerate() {
        let i = frame % SPACING as usize;
        let sample = if i < PULSE as usize {
            let t = i as f64 / RATE as f64;
            let phase = TAU * frequency * t;
            let envelope = (t / 0.012).min(1.0) * (-12.0 * t).exp() * ((0.26 - t) / 0.04).min(1.0);
            (0.14 * envelope * (phase.sin() + 0.18 * (2.0 * phase).sin())) as f32
        } else {
            0.0
        };
        near.write(sample);
        far.write(0.12 * sample);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn aircompass_sample_rate() -> u32 {
    RATE
}

#[unsafe(no_mangle)]
pub extern "C" fn aircompass_frames(now: u32) -> u32 {
    match now {
        0 => PULSE,
        1 => SPACING + PULSE,
        _ => 0,
    }
}

/// Returns frames written per channel, or zero without changing the buffers.
///
/// # Safety
/// Each non-null channel must point to storage for `capacity` floats in a
/// single allocation, exclusively writable for this call. No data is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_render(
    side: u32,
    now: u32,
    left: *mut f32,
    right: *mut f32,
    capacity: u32,
) -> u32 {
    let frames = aircompass_frames(now);
    if frames == 0 || capacity < frames {
        return 0;
    }
    let (frequency, main, other) = match side {
        0 => (660.0, left, right),
        1 => (880.0, right, left),
        _ => return 0,
    };
    let len = frames as usize;
    if left.is_null()
        || right.is_null()
        || !left.is_aligned()
        || !right.is_aligned()
        || left.addr().abs_diff(right.addr()) < len * size_of::<f32>()
    {
        return 0;
    }

    // SAFETY: The caller supplies writable storage. The checks above bound both
    // slices to the cue length and ensure alignment and disjoint write ranges.
    // AVFoundation need not initialize the samples before passing them to us.
    unsafe {
        render(
            frequency,
            slice::from_raw_parts_mut(main.cast(), len),
            slice::from_raw_parts_mut(other.cast(), len),
        );
    }
    frames
}

#[cfg(test)]
mod tests;
