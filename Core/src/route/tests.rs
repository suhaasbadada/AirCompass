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
    assert_eq!((progress.event, progress.side), (NONE, NO_SIDE));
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
        let progress = route.update(fix, 4.);
        if progress.event != NONE {
            cues.push((progress.side, progress.event));
        }
    }
    assert_eq!(
        cues,
        [(LEFT, AHEAD), (LEFT, NOW), (RIGHT, AHEAD), (RIGHT, NOW)]
    );
    assert!(route.arrived);
}

#[test]
fn drift_and_reentry_do_not_replay_or_reverse_cues() {
    let mut route = walk();
    let start = route.update(p(0., 0.), 4.);
    assert!((start.distance_meters - 60.).abs() < 0.01);
    assert_eq!(route.update(p(35., 0.), 4.).event, AHEAD);
    silent(route.update(p(37., 27.), 5.), UNCERTAIN);
    assert_eq!(route.update(p(38., 1.), 4.).event, NONE);
    // A coarse fix inside the now zone can't consume the cue.
    assert_eq!(route.update(p(55., 0.), 10.).event, NONE);
    assert_eq!(route.update(p(55., 0.), 4.).event, NOW);
    for fix in [p(51., 1.), p(56., 0.), p(60., 3.), p(59., 0.)] {
        assert_eq!(route.update(fix, 4.).event, NONE);
    }
    let next = route.update(p(60., 28.), 4.);
    assert_eq!((next.side, next.event), (RIGHT, AHEAD));
    assert!((next.distance_meters - 22.).abs() < 0.01);
}

#[test]
fn missed_turn_goes_silent_then_recovers_without_late_turn() {
    let mut route = walk();
    assert_eq!(route.update(p(40., 0.), 4.).event, AHEAD);
    assert_eq!(route.update(p(64., 0.), 4.).event, NONE);
    silent(route.update(p(72., 0.), 4.), UNCERTAIN);
    silent(route.update(p(82., 0.), 4.), UNCERTAIN);
    silent(route.update(p(86., 0.), 4.), OFF_ROUTE);
    let reentry = route.update(p(51., 0.), 4.);
    assert_eq!((reentry.status, reentry.event), (TRACKING, NONE));
    assert_eq!(route.update(p(60., 4.), 4.).event, NONE);
    assert_eq!(route.update(p(59., 0.), 4.).event, NONE);
    let next = route.update(p(60., 25.), 4.);
    assert_eq!((next.side, next.event), (RIGHT, AHEAD));
}

#[test]
fn direct_now_never_backfills_ahead() {
    let mut route = walk();
    route.update(p(25., 0.), 4.);
    assert_eq!(route.update(p(54., 0.), 4.).event, NOW);
    assert_eq!(route.update(p(49., 0.), 4.).event, NONE);
}

#[test]
fn invalid_fixes_and_isolated_jump_leave_turns_intact() {
    let mut route = walk();
    silent(route.update(p(110., 50.), 4.), UNCERTAIN);
    for accuracy in [-1., 11., f64::INFINITY, f64::NAN] {
        silent(route.update(p(40., 0.), accuracy), UNCERTAIN);
    }
    silent(route.update(p(f64::NAN, 0.), 4.), UNCERTAIN);
    silent(route.update(p(0., f64::INFINITY), 4.), UNCERTAIN);
    let progress = route.update(p(40., 0.), 4.);
    assert_eq!((progress.side, progress.event), (LEFT, AHEAD));
}

#[test]
fn arrival_requires_consecutive_reliable_fixes_near_the_endpoint() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(40., 0.)]).unwrap();
    for (x, accuracy) in [(36., 4.), (39., 10.), (39., 4.), (50., 4.), (40., 4.)] {
        let progress = route.update(p(x, 0.), accuracy);
        assert_ne!(progress.status, ARRIVED);
        assert_eq!((progress.side, progress.event), (NO_SIDE, NONE));
    }
    silent(route.update(p(41., 0.), 4.), ARRIVED);
    silent(route.update(p(30., 0.), 4.), ARRIVED);
}

#[test]
fn loop_does_not_arrive_at_start_or_skip_at_a_crossing() {
    let mut route =
        AirCompassRoute::new(&[p(0., 0.), p(40., 40.), p(0., 40.), p(40., 0.), p(0., 0.)]).unwrap();
    for fix in [p(0., 0.), p(1., 0.), p(15., 15.), p(20., 19.)] {
        let progress = route.update(fix, 4.);
        assert_eq!((progress.status, progress.side), (TRACKING, LEFT));
    }
}

#[test]
fn reversal_has_no_arbitrary_left_or_right() {
    let mut route = AirCompassRoute::new(&[p(0., 0.), p(40., 0.), p(0., 0.)]).unwrap();
    let progress = route.update(p(35., 0.), 4.);
    assert_eq!((progress.side, progress.event), (NO_SIDE, NONE));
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
        let progress = aircompass_route_update(route, points[1], 4.);
        assert!((progress.distance_meters - 22.24).abs() < 0.1);
        aircompass_route_free(route);
        aircompass_route_free(ptr::null_mut());
        silent(
            aircompass_route_update(ptr::null_mut(), points[0], 4.),
            UNCERTAIN,
        );
    }
}
