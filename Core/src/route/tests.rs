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
fn forecast_matches_first_live_turn_including_short_approaches() {
    for (north, end, sound, start) in [
        (80., p(-50., 80.), LEFT_AHEAD, 50.),
        (18., p(50., 18.), RIGHT_AHEAD, 0.),
        (8., p(-50., 8.), LEFT_NOW, 0.),
        (8., p(50., 8.), RIGHT_NOW, 0.),
        (60., p(25., 0.), U_TURN, 35.),
        (20., p(9., 0.), U_TURN, 0.),
    ] {
        let mut route = AirCompassRoute::new(&[p(0., 0.), p(0., north), end]).unwrap();
        let forecast = unsafe { aircompass_route_forecast(&route) };
        assert_eq!(forecast.sound, sound);
        assert!((forecast.first_cue_meters - start).abs() < 0.01);
        let (at, live) = (0..=north as u32)
            .map(|y| (y as f64, route.update(p(0., y as f64), 4., 1.).sound))
            .find(|&(_, cue)| cue != NONE)
            .unwrap();
        assert_eq!(live, forecast.sound);
        assert!((at - forecast.first_cue_meters).abs() <= 1.01);
    }
}

#[test]
fn forecast_withholds_ambiguous_and_too_late_reversals() {
    for (north, end, at) in [
        (60., p(0., 0.), 35.), // retraced leg
        (60., p(4., 0.), 35.), // near overlap
        (9., p(4., 0.), 0.),   // inside the reversal cutoff
    ] {
        let mut route = AirCompassRoute::new(&[p(0., 0.), p(0., north), end]).unwrap();
        let forecast = unsafe { aircompass_route_forecast(&route) };
        assert!(forecast.length_meters > north);
        assert_eq!((forecast.sound, forecast.first_cue_meters), (NONE, 0.));
        silent(route.update(p(0., at), 3., 1.), AMBIGUOUS);
        assert_eq!(unsafe { aircompass_route_progress_meters(&route) }, 0.);
    }
}

#[test]
fn ffi_progress_keeps_furthest_match_through_arrival() {
    let points = [p(0., 0.), p(0., 40.), p(0., 120.)];
    unsafe {
        let route = aircompass_route_create(points.as_ptr(), points.len() as u32);
        assert!(!route.is_null());
        let plan = aircompass_route_forecast(route);
        assert_eq!(plan.sound, ARRIVAL);
        assert!((plan.length_meters - 120.).abs() < 0.01);
        assert!((plan.first_cue_meters - 112.).abs() < 0.01);
        assert_eq!(aircompass_route_progress_meters(route), 0.);
        for (y, matched, dt) in [
            (30., 30., 1.),
            (26., 30., 1.),  // drift
            (120., 30., 1.), // isolated jump
            (70., 70., 20.),
            (111., 111., 20.),
            (113., 113., 1.), // first reliable fix in the arrival zone
        ] {
            assert_eq!(aircompass_route_update(route, p(0., y), 4., dt).sound, NONE);
            assert!((aircompass_route_progress_meters(route) - matched).abs() < 0.01);
        }
        let arrival = aircompass_route_update(route, p(0., 114.), 4., 1.);
        assert_eq!((arrival.status, arrival.sound), (ARRIVED, plan.sound));
        silent(aircompass_route_update(route, points[2], 4., 1.), ARRIVED);
        assert!((aircompass_route_progress_meters(route) - 114.).abs() < 0.01);
        aircompass_route_free(route);
    }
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
    assert_eq!(route.update(p(35., 0.), 4., 18.).sound, LEFT_AHEAD);
    silent(route.update(p(37., 27.), 5., 1.), UNCERTAIN);
    assert_eq!(route.update(p(38., 1.), 4., 1.).sound, NONE);
    // A coarse fix inside the now zone can't consume the cue.
    assert_eq!(route.update(p(55., 0.), 10., 8.).sound, NONE);
    assert_eq!(route.update(p(55., 0.), 4., 1.).sound, LEFT_NOW);
    for fix in [p(51., 1.), p(56., 0.), p(60., 3.), p(59., 0.)] {
        assert_eq!(route.update(fix, 4., 1.).sound, NONE);
    }
    let next = route.update(p(60., 28.), 4., 14.);
    assert_eq!((next.side, next.sound), (RIGHT, RIGHT_AHEAD));
    assert!((next.distance_meters - 22.).abs() < 0.01);
    let plan = unsafe { aircompass_route_forecast(&route) };
    assert_eq!(plan.sound, LEFT_AHEAD);
    assert!((plan.first_cue_meters - 30.).abs() < 0.01);
    assert!((unsafe { aircompass_route_progress_meters(&route) } - 88.).abs() < 0.01);
}

#[test]
fn isolated_outgoing_fix_preserves_the_approach_and_next_turn() {
    for overshoot in [8., 3.] {
        let mut route =
            AirCompassRoute::new(&[p(0., 0.), p(60., 0.), p(60., 15.), p(110., 15.)]).unwrap();
        assert_eq!(route.update(p(45., 0.), 4., 1.).sound, LEFT_AHEAD);
        route.update(p(53., 0.), 10., 1.);
        let noise = route.update(p(60., overshoot), 8., 1.);
        assert_eq!((noise.side, noise.sound), (NO_SIDE, NONE));
        assert!((route.along - 53.).abs() < 0.01);

        let approach = route.update(p(55., 0.), 4., 1.);
        assert_eq!((approach.side, approach.sound), (LEFT, LEFT_NOW));
        assert!((approach.distance_meters - 5.).abs() < 0.01);
        assert_eq!(route.update(p(60., 3.), 4., 1.).sound, NONE);
        let next = route.update(p(60., 8.), 4., 1.);
        assert_eq!((next.side, next.sound), (RIGHT, RIGHT_NOW));
        assert!((next.distance_meters - 7.).abs() < 0.01);
    }
}

#[test]
fn consecutive_outgoing_fixes_confirm_a_turn_even_without_a_now_cue() {
    let mut route = walk();
    assert_eq!(route.update(p(45., 0.), 4., 1.).sound, LEFT_AHEAD);
    assert_eq!(route.update(p(60., 2.), 4., 1.).sound, NONE);
    assert_eq!(route.update(p(60., 4.), 4., 1.).sound, NONE);
    assert!((route.along - 64.).abs() < 0.01);
    let drift = route.update(p(59., 0.), 4., 1.);
    assert_eq!((drift.side, drift.sound), (NO_SIDE, NONE));
    assert_eq!(route.update(p(60., 25.), 4., 12.).sound, RIGHT_AHEAD);
}

#[test]
fn past_corner_drift_does_not_display_a_completed_turn() {
    let mut route = walk();
    route.update(p(30., 0.), 3., 1.);
    assert_eq!(route.update(p(55., 0.), 3., 12.).sound, LEFT_NOW);
    for fix in [p(60., 3.), p(59., 0.), p(60., 5.)] {
        let progress = route.update(fix, 3., 1.);
        assert_eq!(
            (progress.status, progress.side, progress.sound),
            (TRACKING, NO_SIDE, NONE)
        );
        assert!((94.0..=102.0).contains(&progress.distance_meters));
    }
    let next = route.update(p(60., 27.), 3., 11.);
    assert_eq!((next.side, next.sound), (RIGHT, RIGHT_AHEAD));
}

#[test]
fn shortcut_fixes_straddling_a_corner_do_not_confirm_the_crossing() {
    let mut route = walk();
    route.update(p(20., 0.), 4., 1.);
    silent(route.shortcut(p(55., 0.), 4., 0.), UNCERTAIN);
    silent(route.shortcut(p(60., 3.), 4., 1.), UNCERTAIN);
    assert!((route.along - 20.).abs() < 0.01);
    assert_eq!(route.shortcut(p(56., 0.), 4., 1.).sound, LEFT_NOW);
}

#[test]
fn confirming_the_last_corner_can_also_confirm_arrival() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(40., 0.), p(40., 12.)]).unwrap();
    assert_eq!(route.update(p(30., 0.), 4., 1.).sound, LEFT_AHEAD);
    silent(route.update(p(40., 5.), 4., 1.), UNCERTAIN);
    assert_eq!(route.update(p(40., 6.), 4., 1.).sound, ARRIVAL);
}

#[test]
fn shortcut_confirms_forward_rejoin_before_skipping_turns() {
    let mut route = walk();
    route.update(p(20., 0.), 4., 1.);
    for (point, accuracy, dt) in [
        (p(20., 0.), 4., 0.),
        (p(24., 0.), 4., 1.),
        (p(44., 20.), 4., 1.),
        (p(60., 26.), 4., 1.),
        (p(60., 26.), 25., 1.),
        (p(60., 27.), 4., 1.),
        (p(60., 28.), 4., 6.),
    ] {
        silent(route.shortcut(point, accuracy, dt), UNCERTAIN);
        assert!((route.along - 20.).abs() < 0.01);
    }
    let next = route.shortcut(p(60., 29.), 4., 1.);
    assert_eq!((next.status, next.sound), (TRACKING, RIGHT_AHEAD));
    assert_eq!(route.update(p(60., 30.), 4., 1.).sound, NONE);
}

#[test]
fn missed_turn_goes_silent_then_recovers_without_late_turn() {
    let mut route = walk();
    assert_eq!(route.update(p(40., 0.), 4., 1.).sound, LEFT_AHEAD);
    assert_eq!(route.update(p(64., 0.), 4., 12.).sound, NONE);
    silent(route.update(p(72., 0.), 4., 1.), UNCERTAIN);
    silent(route.update(p(82., 0.), 4., 1.), UNCERTAIN);
    silent(route.update(p(86., 0.), 4., 1.), OFF_ROUTE);
    let reentry = route.update(p(51., 0.), 4., 1.);
    assert_eq!((reentry.status, reentry.sound), (TRACKING, NONE));
    assert_eq!(route.update(p(60., 4.), 4., 1.).sound, NONE);
    assert_eq!(route.update(p(59., 0.), 4., 1.).sound, NONE);
    let next = route.update(p(60., 25.), 4., 12.);
    assert_eq!((next.side, next.sound), (RIGHT, RIGHT_AHEAD));
}

#[test]
fn direct_now_never_backfills_ahead() {
    let mut route = walk();
    route.update(p(25., 0.), 4., 1.);
    assert_eq!(route.update(p(54., 0.), 4., 15.).sound, LEFT_NOW);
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
fn forward_spike_does_not_ratchet_progress_or_consume_a_turn() {
    for (mut route, expected) in [(straight(), vec![]), (walk(), vec![LEFT_AHEAD, LEFT_NOW])] {
        route.update(p(20., 0.), 4., 1.);
        silent(route.update(p(47., 0.), 4., 1.), UNCERTAIN);
        assert!((route.along - 20.).abs() < 0.01);
        let mut cues = Vec::new();
        for x in 21..=56 {
            let y = if x % 2 == 0 { 2. } else { -2. };
            let progress = route.update(p(x as f64, y), 4., 1.);
            assert_eq!(progress.status, TRACKING);
            assert!((route.along - x as f64).abs() < 0.01);
            if progress.sound != NONE {
                cues.push(progress.sound);
            }
        }
        assert_eq!(cues, expected);
    }
}

#[test]
fn origin_anchors_progress_and_elapsed_time_allows_a_longer_step() {
    let mut route = straight();
    route.update(p(0., 0.), 4., 0.);
    silent(route.update(p(25., 0.), 4., 1.), UNCERTAIN);
    assert_eq!(route.along, 0.);
    assert_eq!(route.update(p(1., 0.), 4., 1.).status, TRACKING);
    assert_eq!(route.update(p(17., 0.), 4., 5.).status, TRACKING);
    assert!((route.along - 17.).abs() < 0.01);
}

#[test]
fn stationary_drift_and_poor_fixes_do_not_confirm_a_jump() {
    let mut route = walk();
    for _ in 0..3 {
        for x in [0., 1., -2., 3., 0.] {
            let fix = route.update(p(x, 2.), 4., 1.);
            assert_eq!((fix.status, fix.sound), (TRACKING, NONE));
        }
        silent(route.update(p(36., 0.), 4., 1.), UNCERTAIN);
        silent(route.update(p(37., 0.), 25., 1.), UNCERTAIN);
        silent(route.update(p(38., 0.), 4., 1.), UNCERTAIN);
        assert!(route.along <= 3.01);
    }
    for x in [4., 6., 8.] {
        assert_eq!(route.update(p(x, 0.), 4., 1.).status, TRACKING);
    }
    silent(route.update(p(9., 31.), 4., 1.), UNCERTAIN);
    silent(route.update(p(9., 33.), 4., 1.), OFF_ROUTE);
    assert_eq!(route.update(p(10., 1.), 4., 1.).status, TRACKING);
    assert!((route.along - 10.).abs() < 0.01);
}

#[test]
fn implausible_endpoint_jump_does_not_count_as_arrival_evidence() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(60., 0.)]).unwrap();
    route.update(p(15., 0.), 4., 1.);
    silent(route.update(p(55., 0.), 4., 1.), UNCERTAIN);
    assert_eq!(route.update(p(56., 0.), 4., 1.).sound, NONE);
    assert_eq!(route.update(p(57., 0.), 4., 1.).sound, ARRIVAL);
}

#[test]
fn batch_arrival_respects_step_limit_but_allows_a_gap() {
    for dt in [2., 20.] {
        let mut route = AirCompassRoute::new(&[p(0., 0.), p(60., 0.)]).unwrap();
        route.update(p(15., 0.), 4., 1.);
        let result = route.update_with_prior(p(56., 0.), 4., dt, Some((p(55., 0.), 4.)));
        if dt == 2. {
            silent(result, UNCERTAIN);
            assert!((route.along - 15.).abs() < 0.01);
        } else {
            assert_eq!((result.status, result.sound), (ARRIVED, ARRIVAL));
        }
    }
}

#[test]
fn parallel_return_just_beyond_ten_meters_is_still_ambiguous() {
    let mut route =
        AirCompassRoute::new(&[p(0., 0.), p(60., 0.), p(60., 14.), p(0., 14.)]).unwrap();
    for _ in 0..3 {
        silent(route.update(p(5., 11.), 8., 1.), AMBIGUOUS);
        assert_eq!(route.along, 0.);
    }
    for x in 5..=35 {
        let progress = route.update(p(x as f64, 0.), 4., 1.);
        assert_eq!(progress.status, TRACKING);
        assert!((route.along - x as f64).abs() < 0.01);
    }
    assert_eq!(route.turns.front().unwrap().emitted, LEFT_AHEAD);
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
        assert_eq!(aircompass_route_progress_meters(ptr::null()), 0.);
        let empty = aircompass_route_forecast(ptr::null());
        assert_eq!(empty.length_meters, 0.);
        assert_eq!((empty.first_cue_meters, empty.sound), (0., NONE));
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
