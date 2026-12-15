use std::{f64::consts::TAU, mem::MaybeUninit, slice};

mod route;

const RATE: u32 = 48_000;
const PULSE: u32 = RATE * 260 / 1000;
const SPACING: u32 = RATE * 320 / 1000;

// IDs shared with AirCompassCore.h. A route event and a manual preview
// with the same ID always render the same pattern.
const LEFT_AHEAD: u32 = 1;
const LEFT_NOW: u32 = 2;
const RIGHT_AHEAD: u32 = 3;
const RIGHT_NOW: u32 = 4;
const U_TURN: u32 = 5;
const WRONG_WAY: u32 = 6;
const ARRIVAL: u32 = 7;

fn pattern(cue: u32) -> &'static [f64] {
    match cue {
        LEFT_AHEAD => &[660.0],
        LEFT_NOW => &[660.0, 660.0],
        RIGHT_AHEAD => &[880.0],
        RIGHT_NOW => &[880.0, 880.0],
        U_TURN => &[784.0, 392.0, 784.0],
        WRONG_WAY => &[330.0, 330.0, 330.0],
        ARRIVAL => &[523.25, 659.25, 784.0],
        _ => &[],
    }
}

fn render(cue: u32, left: &mut [MaybeUninit<f32>], right: &mut [MaybeUninit<f32>]) {
    let notes = pattern(cue);
    let (l, r) = match cue {
        LEFT_AHEAD | LEFT_NOW => (1.0, 0.12),
        RIGHT_AHEAD | RIGHT_NOW => (0.12, 1.0),
        _ => (0.7, 0.7),
    };
    for (frame, (left, right)) in left.iter_mut().zip(right).enumerate() {
        let i = frame % SPACING as usize;
        let sample = if i < PULSE as usize {
            let frequency = notes[frame / SPACING as usize];
            let t = i as f64 / RATE as f64;
            let phase = TAU * frequency * t;
            let envelope = (t / 0.012).min(1.0) * (-12.0 * t).exp() * ((0.26 - t) / 0.04).min(1.0);
            (0.14 * envelope * (phase.sin() + 0.18 * (2.0 * phase).sin())) as f32
        } else {
            0.0
        };
        left.write(l * sample);
        right.write(r * sample);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn aircompass_sample_rate() -> u32 {
    RATE
}

#[unsafe(no_mangle)]
pub extern "C" fn aircompass_frames(cue: u32) -> u32 {
    match pattern(cue).len() as u32 {
        0 => 0,
        n => (n - 1) * SPACING + PULSE,
    }
}

/// Returns frames written per channel, or zero without changing the buffers.
///
/// # Safety
/// Each non-null channel must point to storage for `capacity` floats in a
/// single allocation, exclusively writable for this call. No data is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_render(
    cue: u32,
    left: *mut f32,
    right: *mut f32,
    capacity: u32,
) -> u32 {
    let frames = aircompass_frames(cue);
    if frames == 0 || capacity < frames {
        return 0;
    }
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
            cue,
            slice::from_raw_parts_mut(left.cast(), len),
            slice::from_raw_parts_mut(right.cast(), len),
        );
    }
    frames
}

#[cfg(test)]
mod tests;
