use std::{f64::consts::TAU, mem::MaybeUninit, slice};

mod route;

const RATE: u32 = 48_000;
const FRAMES_PER_MS: u32 = RATE / 1000;

// IDs shared with AirCompassCore.h. A route event and a manual preview
// with the same ID always render the same pattern.
const LEFT_AHEAD: u32 = 1;
const LEFT_NOW: u32 = 2;
const RIGHT_AHEAD: u32 = 3;
const RIGHT_NOW: u32 = 4;
const U_TURN: u32 = 5;
const WRONG_WAY: u32 = 6;
const ARRIVAL: u32 = 7;

// Onset and duration in ms, pitch in Hz, peak gain. Notes can overlap.
struct Note(u32, u32, f64, f64);

fn pattern(cue: u32) -> &'static [Note] {
    match cue {
        LEFT_AHEAD => &[Note(0, 180, 660.0, 0.135)],
        LEFT_NOW => &[Note(0, 115, 660.0, 0.12), Note(150, 155, 660.0, 0.14)],
        RIGHT_AHEAD => &[Note(0, 180, 880.0, 0.135)],
        RIGHT_NOW => &[Note(0, 115, 880.0, 0.12), Note(150, 155, 880.0, 0.14)],
        U_TURN => &[
            Note(0, 115, 740.0, 0.084),
            Note(88, 120, 493.88, 0.078),
            Note(180, 150, 740.0, 0.09),
        ],
        WRONG_WAY => &[Note(0, 155, 440.0, 0.094), Note(135, 180, 293.66, 0.096)],
        ARRIVAL => &[
            Note(0, 260, 392.0, 0.057),
            Note(72, 270, 587.33, 0.048),
            Note(145, 265, 784.0, 0.055),
        ],
        _ => &[],
    }
}

fn smooth(x: f64) -> f64 {
    let x = x.clamp(0.0, 1.0);
    x * x * (3.0 - 2.0 * x)
}

impl Note {
    fn sample(&self, frame: u32) -> f64 {
        let Self(start, duration, hz, gain) = *self;
        let Some(i) = frame.checked_sub(start * FRAMES_PER_MS) else {
            return 0.0;
        };
        let n = duration * FRAMES_PER_MS;
        if i >= n {
            return 0.0;
        }
        let t = i as f64 / RATE as f64;
        // Smooth edges reach zero at both endpoints. A slight pitch settle
        // and faster decay of the upper partials soften the attack.
        let envelope = smooth(t / 0.007)
            * smooth((n - 1 - i) as f64 / (RATE as f64 * 0.028))
            * (-2.9 * i as f64 / n as f64).exp();
        let phase = TAU * hz * (t + 0.00018 * (1.0 - (-t / 0.014).exp()));
        gain * envelope
            * (phase.sin()
                + 0.13 * (-24.0 * t).exp() * (2.0 * phase).sin()
                + 0.035 * (-36.0 * t).exp() * (3.0 * phase).sin())
    }
}

fn render(cue: u32, left: &mut [MaybeUninit<f32>], right: &mut [MaybeUninit<f32>]) {
    let notes = pattern(cue);
    let (l, r) = match cue {
        LEFT_AHEAD | LEFT_NOW => (1.0, 0.12),
        RIGHT_AHEAD | RIGHT_NOW => (0.12, 1.0),
        _ => (1.0, 1.0),
    };
    for (frame, (left, right)) in left.iter_mut().zip(right).enumerate() {
        let sample = notes
            .iter()
            .map(|note| note.sample(frame as u32))
            .sum::<f64>() as f32;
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
    pattern(cue)
        .iter()
        .map(|note| (note.0 + note.1) * FRAMES_PER_MS)
        .max()
        .unwrap_or(0)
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
