use super::*;
use std::ptr;

#[test]
fn four_cues_have_the_expected_pitch_pan_and_timing() {
    assert_eq!(aircompass_sample_rate(), 48_000);
    for (now, frames) in [(0, 8_640), (1, 14_640)] {
        for (side, hz) in [(0, 660), (1, 880)] {
            let cue = 1 + 2 * side + now;
            assert_eq!(aircompass_frames(cue), frames);
            let mut left = vec![f32::NAN; frames as usize + 1];
            let mut right = left.clone();
            let written = unsafe {
                aircompass_render(cue, left.as_mut_ptr(), right.as_mut_ptr(), frames + 1)
            };
            assert_eq!(written, frames);
            assert!(left.pop().unwrap().is_nan() && right.pop().unwrap().is_nan());
            let (main, other) = if side == 0 {
                (left, right)
            } else {
                (right, left)
            };
            for (&near, &far) in main.iter().zip(&other) {
                assert!(near.abs() < 0.15);
                assert_eq!(far, 0.12 * near);
            }
            // The brief pitch settle adds less than one cycle over 100 ms.
            let cycles = main[..4800]
                .windows(2)
                .filter(|w| w[0] <= 0.0 && w[1] > 0.0)
                .count();
            assert!((hz..=hz + 10).contains(&(cycles * 10)));
            assert_eq!(main[0], 0.0);
            assert_eq!(*main.last().unwrap(), 0.0);
            assert!(main.iter().any(|s| s.abs() > 0.1));
            if now == 1 {
                // The two distinct attacks are 150 ms apart.
                assert!(main[5520..7200].iter().all(|&s| s == 0.0));
                assert!(main[7200..7800].iter().any(|s| s.abs() > 0.1));
            }
        }
    }
}

// Estimate the amplitude of one pitch over a 40 ms window.
fn level(samples: &[f32], start_ms: usize, hz: f64) -> f64 {
    let (mut x, mut y) = (0.0, 0.0);
    for (i, &sample) in samples[start_ms * 48..][..1920].iter().enumerate() {
        let phase = TAU * hz * i as f64 / 48_000.0;
        x += sample as f64 * phase.cos();
        y += sample as f64 * phase.sin();
    }
    x.hypot(y) / 960.0
}

#[test]
fn earcons_are_compact_smooth_and_have_distinct_melodic_shapes() {
    for cue in [
        LEFT_AHEAD,
        RIGHT_AHEAD,
        LEFT_NOW,
        RIGHT_NOW,
        U_TURN,
        WRONG_WAY,
        ARRIVAL,
    ] {
        let frames = aircompass_frames(cue);
        assert!((7200..=21_600).contains(&frames));
        let mut left = vec![f32::NAN; frames as usize];
        let mut right = left.clone();
        let written =
            unsafe { aircompass_render(cue, left.as_mut_ptr(), right.as_mut_ptr(), frames) };
        assert_eq!(written, frames);
        for channel in [&left, &right] {
            assert_eq!((channel[0], *channel.last().unwrap()), (0., 0.));
            assert!(channel.iter().all(|s| s.abs() < 0.15));
            assert!(channel.windows(2).all(|w| (w[1] - w[0]).abs() < 0.022));
        }
        if matches!(cue, U_TURN | WRONG_WAY | ARRIVAL) {
            assert_eq!(left, right);
        }
        match cue {
            U_TURN => {
                assert!(level(&left, 10, 740.) > 0.03);
                assert!(level(&left, 100, 494.) > 0.03);
                assert!(level(&left, 190, 740.) > 0.03);
            }
            WRONG_WAY => {
                assert!(level(&left, 10, 440.) > 0.04);
                assert!(level(&left, 150, 294.) > 0.04);
            }
            ARRIVAL => {
                assert!(frames >= 16_800);
                assert!(left.iter().all(|x| x.abs() < 0.09));
                // All three voices coexist during the resolution.
                assert!(level(&left, 155, 392.) > 0.004);
                assert!(level(&left, 155, 587.) > 0.01);
                assert!(level(&left, 155, 784.) > 0.025);
            }
            _ => {}
        }
    }
}

#[test]
fn rejected_requests_leave_both_channels_untouched() {
    assert_eq!(aircompass_frames(0), 0);
    let frames = aircompass_frames(ARRIVAL);
    let mut left = vec![1.0; frames as usize + 1];
    let mut right = left.clone();
    let (l, r) = (left.as_mut_ptr(), right.as_mut_ptr());
    unsafe {
        assert_eq!(aircompass_render(0, l, r, frames), 0);
        assert_eq!(aircompass_render(u32::MAX, l, r, frames), 0);
        assert_eq!(aircompass_render(ARRIVAL, l, r, frames - 1), 0);
        assert_eq!(aircompass_render(ARRIVAL, ptr::null_mut(), r, frames), 0);
        assert_eq!(aircompass_render(ARRIVAL, l, ptr::null_mut(), frames), 0);
        assert_eq!(aircompass_render(ARRIVAL, l, l, frames), 0);
        assert_eq!(aircompass_render(ARRIVAL, l.add(1), l, frames), 0);
        assert_eq!(aircompass_render(ARRIVAL, l.byte_add(1), r, frames), 0);
    }
    assert!(left.iter().chain(&right).all(|&s| s == 1.0));
}
