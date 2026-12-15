use super::*;

// Synthetic metres from (0, 0): east is +x and north is +y.
fn p(x: f64, y: f64) -> AirCompassPoint {
    AirCompassPoint {
        longitude: (x / 6_371_000.0).to_degrees(),
        latitude: (y / 6_371_000.0).to_degrees(),
    }
}

fn walk() -> AirCompassRoute {
    AirCompassRoute::new(&[p(0., 0.), p(60., 0.), p(60., 50.), p(110., 50.)]).unwrap()
}

fn silent(progress: AirCompassProgress, status: u32) {
    assert_eq!(progress.status, status);
    assert_eq!((progress.sound, progress.side), (NONE, NO_SIDE));
    assert_eq!(progress.distance_meters, 0.0);
}

#[test]
fn noisy_dense_vertices_yield_one_left_then_one_right() {
    let mut path = Vec::new();
    for i in 0..=160 {
        let d = i as f64;
        let noise = if i % 2 == 0 { 0.6 } else { -0.6 };
        let point = if i <= 60 {
            p(d, noise)
        } else if i <= 110 {
            p(60. + noise, d - 60.)
        } else {
            p(d - 50., 50. + noise)
        };
        path.extend([point, point]);
    }
    let mut route = AirCompassRoute::new(&path).unwrap();
    let mut cues = Vec::new();
    for &fix in &path {
        let progress = route.update(fix, 4., 1.);
        if progress.sound != NONE {
            cues.push(progress.sound);
        }
    }
    assert_eq!(
        cues,
        [LEFT_AHEAD, LEFT_NOW, RIGHT_AHEAD, RIGHT_NOW, ARRIVAL]
    );
    assert!(route.arrived);
}

#[test]
fn drift_and_reentry_do_not_replay_or_reverse_cues() {
    let mut route = walk();
    let start = route.update(p(0., 0.), 4., 0.);
    assert!((start.distance_meters - 60.).abs() < 0.01);
    assert_eq!(route.update(p(35., 0.), 4., 1.).sound, LEFT_AHEAD);
    silent(route.update(p(37., 27.), 5., 1.), UNCERTAIN);
    assert_eq!(route.update(p(38., 1.), 4., 1.).sound, NONE);
    // A coarse fix inside the now zone can't consume the cue.
    assert_eq!(route.update(p(55., 0.), 10., 1.).sound, NONE);
    assert_eq!(route.update(p(55., 0.), 4., 1.).sound, LEFT_NOW);
    for fix in [p(51., 1.), p(56., 0.), p(60., 3.), p(59., 0.)] {
        assert_eq!(route.update(fix, 4., 1.).sound, NONE);
    }
    let next = route.update(p(60., 28.), 4., 1.);
    assert_eq!((next.side, next.sound), (RIGHT, RIGHT_AHEAD));
    assert!((next.distance_meters - 22.).abs() < 0.01);
}

#[test]
fn missed_turn_goes_silent_then_recovers_without_late_turn() {
    let mut route = walk();
    assert_eq!(route.update(p(40., 0.), 4., 1.).sound, LEFT_AHEAD);
    assert_eq!(route.update(p(64., 0.), 4., 1.).sound, NONE);
    silent(route.update(p(72., 0.), 4., 1.), UNCERTAIN);
    silent(route.update(p(82., 0.), 4., 1.), UNCERTAIN);
    silent(route.update(p(86., 0.), 4., 1.), OFF_ROUTE);
    let reentry = route.update(p(51., 0.), 4., 1.);
    assert_eq!((reentry.status, reentry.sound), (TRACKING, NONE));
    assert_eq!(route.update(p(60., 4.), 4., 1.).sound, NONE);
    assert_eq!(route.update(p(59., 0.), 4., 1.).sound, NONE);
    let next = route.update(p(60., 25.), 4., 1.);
    assert_eq!((next.side, next.sound), (RIGHT, RIGHT_AHEAD));
}

#[test]
fn direct_now_never_backfills_ahead() {
    let mut route = walk();
    route.update(p(25., 0.), 4., 1.);
    assert_eq!(route.update(p(54., 0.), 4., 1.).sound, LEFT_NOW);
    assert_eq!(route.update(p(49., 0.), 4., 1.).sound, NONE);
}

#[test]
fn invalid_fixes_and_isolated_jump_leave_turns_intact() {
    let mut route = walk();
    silent(route.update(p(110., 50.), 4., 1.), UNCERTAIN);
    for accuracy in [-1., 11., f64::INFINITY, f64::NAN] {
        silent(route.update(p(40., 0.), accuracy, 1.), UNCERTAIN);
    }
    silent(route.update(p(f64::NAN, 0.), 4., 1.), UNCERTAIN);
    silent(route.update(p(0., f64::INFINITY), 4., 1.), UNCERTAIN);
    let progress = route.update(p(40., 0.), 4., 1.);
    assert_eq!((progress.side, progress.sound), (LEFT, LEFT_AHEAD));
}

#[test]
fn arrival_requires_consecutive_reliable_fixes_near_the_endpoint() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(40., 0.)]).unwrap();
    for (x, accuracy) in [(36., 4.), (39., 10.), (39., 4.), (50., 4.), (40., 4.)] {
        let progress = route.update(p(x, 0.), accuracy, 1.);
        assert_ne!(progress.status, ARRIVED);
        assert_eq!((progress.side, progress.sound), (NO_SIDE, NONE));
    }
    assert_eq!(route.update(p(40., 0.), 4., 30.).sound, NONE);
    let end = route.update(p(41., 0.), 4., 1.);
    assert_eq!((end.status, end.sound), (ARRIVED, ARRIVAL));
    silent(route.update(p(30., 0.), 4., 1.), ARRIVED);
}

#[test]
fn loop_does_not_arrive_at_start_or_skip_at_a_crossing() {
    let mut route =
        AirCompassRoute::new(&[p(0., 0.), p(40., 40.), p(0., 40.), p(40., 0.), p(0., 0.)]).unwrap();
    for fix in [p(0., 0.), p(1., 0.), p(20., 19.)] {
        silent(route.update(fix, 4., 1.), AMBIGUOUS);
    }
    let clear = route.update(p(30., 30.), 4., 1.);
    assert_eq!((clear.side, clear.sound), (LEFT, LEFT_AHEAD));
}

#[test]
fn retraced_path_is_unsupported_in_both_directions() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(40., 0.), p(0., 0.)]).unwrap();
    for x in (0..=40).chain((0..40).rev()) {
        silent(route.update(p(x as f64, 0.), 4., 1.), AMBIGUOUS);
    }
}

#[test]
fn closely_parallel_return_leg_cannot_trigger_a_reversal_or_arrival() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(60., 0.), p(60., 4.), p(0., 4.)]).unwrap();
    for x in (0..=45).chain((0..45).rev()) {
        silent(route.update(p(x as f64, 2.), 3., 1.), AMBIGUOUS);
    }
}

#[test]
fn planned_hairpin_has_one_u_turn_and_no_backtracking_alarm() {
    for direction in [-1., 1.] {
        let mut route =
            AirCompassRoute::new(&[p(0., 0.), p(60., 0.), p(0., direction * 25.)]).unwrap();
        silent(route.update(p(36., 0.), 8., 1.), UNCERTAIN);
        let mut sounds = Vec::new();
        for fix in (0..=60)
            .map(|x| p(x as f64, 0.))
            .chain((0..=60).map(|x| p(60. - x as f64, direction * x as f64 * 25. / 60.)))
        {
            let progress = route.update(fix, 3., 1.);
            assert_ne!(progress.status, BACKTRACKING);
            if progress.sound != NONE {
                sounds.push(progress.sound);
            }
        }
        assert_eq!(sounds, [U_TURN, ARRIVAL]);
    }
}

fn straight() -> AirCompassRoute {
    AirCompassRoute::new(&[p(0., 0.), p(120., 0.)]).unwrap()
}

#[test]
fn sustained_walking_back_warns_once_and_rearms_after_recovery() {
    let mut route = straight();
    for _ in 0..2 {
        for x in 0..=40 {
            assert_eq!(route.update(p(x as f64, 0.), 4., 1.).sound, NONE);
        }
        for x in (24..40).rev() {
            assert_eq!(route.update(p(x as f64, 0.), 4., 1.).sound, NONE);
        }
        let mut warnings = 0;
        for x in (0..24).rev() {
            let progress = route.update(p(x as f64, 0.), 4., 1.);
            if progress.sound != NONE {
                assert_eq!((progress.status, progress.sound), (BACKTRACKING, WRONG_WAY));
                warnings += 1;
            }
        }
        assert_eq!(warnings, 1);
    }
}

#[test]
fn jitter_stops_and_isolated_backward_jumps_stay_quiet() {
    let mut route = straight();
    for x in [
        40., 39., 40., 35., 38., 40., 15., 15., 15., 15., 40., 39., 40.,
    ] {
        assert_eq!(route.update(p(x, 0.), 3., 1.).sound, NONE);
    }
}

#[test]
fn rapid_drift_followed_by_a_stop_is_not_sustained_walking() {
    let mut route = straight();
    for x in [40., 36., 32., 28., 24., 20., 20., 20., 20., 20., 20., 20.] {
        assert_eq!(route.update(p(x, 0.), 3., 1.).sound, NONE);
    }
}

#[test]
fn poor_accuracy_pausing_or_a_time_gap_break_backward_evidence() {
    for (accuracy, dt) in [(7., 1.), (50., 1.), (4., 0.), (4., 12.)] {
        let mut route = straight();
        for x in (15..=40).rev() {
            let (a, t) = if x == 28 { (accuracy, dt) } else { (4., 1.) };
            assert_eq!(route.update(p(x as f64, 0.), a, t).sound, NONE);
        }
    }
}

#[test]
fn ffi_bounds_copy_and_date_line() {
    let mut points = [AirCompassPoint {
        latitude: 0.,
        longitude: 179.9999,
    }; 2];
    unsafe {
        assert!(aircompass_route_create(ptr::null(), 2).is_null());
        for count in [0, 1, 2, 16_385, u32::MAX] {
            assert!(aircompass_route_create(points.as_ptr(), count).is_null());
        }
        for longitude in [f64::NAN, 181., 0.] {
            points[1].longitude = longitude;
            assert!(aircompass_route_create(points.as_ptr(), 2).is_null());
        }
        points[1].longitude = -179.9999;
        let route = aircompass_route_create(points.as_ptr(), 2);
        assert!(!route.is_null());
        points[1] = points[0];
        let progress = aircompass_route_update(route, points[1], 4., 0.);
        assert!((progress.distance_meters - 22.24).abs() < 0.1);
        aircompass_route_free(route);
        aircompass_route_free(ptr::null_mut());
        silent(
            aircompass_route_update(ptr::null_mut(), points[0], 4., 0.),
            UNCERTAIN,
        );
    }
}
