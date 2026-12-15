use super::*;
use std::ptr;

#[test]
fn four_cues_have_the_expected_pitch_pan_and_timing() {
    assert_eq!(aircompass_sample_rate(), 48_000);
    for (now, frames) in [(0, 12_480), (1, 27_840)] {
        assert_eq!(aircompass_frames(now), frames);
        for (side, hz) in [(0, 660), (1, 880)] {
            let mut left = vec![f32::NAN; frames as usize + 1];
            let mut right = left.clone();
            let written = unsafe {
                aircompass_render(side, now, left.as_mut_ptr(), right.as_mut_ptr(), frames + 1)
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
            // Count rising zero crossings in the first 100 ms.
            let cycles = main[..4800]
                .windows(2)
                .filter(|w| w[0] <= 0.0 && w[1] > 0.0)
                .count();
            assert_eq!(cycles * 10, hz);
            assert_eq!(main[0], 0.0);
            assert!(main[12_479].abs() < 0.00001);
            assert!(main.iter().any(|s| s.abs() > 0.1));
            if now == 1 {
                assert!(main[12_480..15_360].iter().all(|&s| s == 0.0));
                assert_eq!(main[..12_480], main[15_360..]);
            }
        }
    }
}

#[test]
fn rejected_requests_leave_both_channels_untouched() {
    assert_eq!(aircompass_frames(2), 0);
    let frames = aircompass_frames(1);
    let mut left = vec![1.0; frames as usize + 1];
    let mut right = left.clone();
    let (l, r) = (left.as_mut_ptr(), right.as_mut_ptr());
    unsafe {
        assert_eq!(aircompass_render(2, 1, l, r, frames), 0);
        assert_eq!(aircompass_render(0, u32::MAX, l, r, frames), 0);
        assert_eq!(aircompass_render(0, 1, l, r, frames - 1), 0);
        assert_eq!(aircompass_render(0, 1, ptr::null_mut(), r, frames), 0);
        assert_eq!(aircompass_render(0, 1, l, ptr::null_mut(), frames), 0);
        assert_eq!(aircompass_render(0, 1, l, l, frames), 0);
        assert_eq!(aircompass_render(0, 1, l.add(1), l, frames), 0);
        assert_eq!(aircompass_render(0, 1, l.byte_add(1), r, frames), 0);
    }
    assert!(left.iter().chain(&right).all(|&s| s == 1.0));
}
