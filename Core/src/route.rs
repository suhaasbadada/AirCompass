use crate::{ARRIVAL, LEFT_AHEAD, LEFT_NOW, RIGHT_AHEAD, RIGHT_NOW, U_TURN, WRONG_WAY};
use std::{collections::VecDeque, ptr, slice};

const UNCERTAIN: u32 = 0;
const TRACKING: u32 = 1;
const OFF_ROUTE: u32 = 2;
const ARRIVED: u32 = 3;
const BACKTRACKING: u32 = 4;
const AMBIGUOUS: u32 = 5;

const LEFT: u32 = 0;
const RIGHT: u32 = 1;
const NO_SIDE: u32 = 2;
const REVERSAL: u32 = 3;

const NONE: u32 = 0;
const TURN_AHEAD_METERS: f64 = 30.0;
const REVERSAL_AHEAD_METERS: f64 = 25.0;
const ARRIVAL_METERS: f64 = 8.0;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AirCompassPoint {
    latitude: f64,
    longitude: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct AirCompassForecast {
    length_meters: f64,
    first_cue_meters: f64,
    sound: u32,
}

#[repr(C)]
pub struct AirCompassProgress {
    status: u32,
    side: u32,
    distance_meters: f64,
    sound: u32,
}

impl AirCompassProgress {
    fn silent(status: u32) -> Self {
        Self {
            status,
            side: NO_SIDE,
            distance_meters: 0.0,
            sound: NONE,
        }
    }
}

#[derive(Clone, Copy)]
struct XY {
    east: f64,
    north: f64,
}

impl AirCompassPoint {
    // Local metric plane for walking distances, wrapping at the date line.
    fn project(self, origin: Self) -> Option<XY> {
        if !(-85.0..=85.0).contains(&self.latitude) || !(-180.0..=180.0).contains(&self.longitude) {
            return None;
        }
        let longitude = (self.longitude - origin.longitude + 540.0) % 360.0 - 180.0;
        Some(XY {
            east: 6_371_000.0 * longitude.to_radians() * origin.latitude.to_radians().cos(),
            north: 6_371_000.0 * (self.latitude - origin.latitude).to_radians(),
        })
    }
}

impl XY {
    fn delta(self, from: Self) -> Self {
        Self {
            east: self.east - from.east,
            north: self.north - from.north,
        }
    }

    fn dot(self, other: Self) -> f64 {
        self.east * other.east + self.north * other.north
    }

    fn distance(self, other: Self) -> f64 {
        let d = self.delta(other);
        d.dot(d).sqrt()
    }

    fn interpolate(self, other: Self, t: f64) -> Self {
        Self {
            east: self.east + t * (other.east - self.east),
            north: self.north + t * (other.north - self.north),
        }
    }
}

#[derive(Clone, Copy)]
struct Vertex {
    point: XY,
    along: f64,
}

#[derive(Clone)]
struct Turn {
    along: f64,
    angle: f64,
    emitted: u32,
}

impl Turn {
    fn reversal(&self) -> bool {
        self.angle.abs() >= 150.0
    }

    fn guidance(
        &mut self,
        along: f64,
        furthest: f64,
        offset: f64,
        accuracy: f64,
    ) -> AirCompassProgress {
        let mut result = AirCompassProgress::silent(TRACKING);
        let remaining = self.along - along;
        result.distance_meters = remaining.max(0.0);
        if self.reversal() {
            if accuracy > 5.0 || offset > 4.0 {
                return AirCompassProgress::silent(UNCERTAIN);
            }
            // At the tip the two legs may be indistinguishable. Never issue a
            // late reversal or infer one from motion against the route.
            if remaining < 10.0 && self.emitted == NONE {
                return AirCompassProgress::silent(AMBIGUOUS);
            }
            result.side = REVERSAL;
            if (10.0..=REVERSAL_AHEAD_METERS).contains(&remaining)
                && self.emitted == NONE
                && along >= furthest
            {
                result.sound = U_TURN;
                self.emitted = U_TURN;
            }
            return result;
        }
        result.side = if self.angle > 0.0 { LEFT } else { RIGHT };
        // A missed turn can project exactly onto the corner from beyond it.
        // Never backfill an ahead cue after entering the now zone.
        if furthest <= self.along
            && remaining <= TURN_AHEAD_METERS
            && offset <= 5.0
            && (remaining > 0.01 || offset <= 1.0)
        {
            let now = remaining <= 8.0;
            let due = if now {
                accuracy <= 8.0 && !matches!(self.emitted, LEFT_NOW | RIGHT_NOW)
            } else {
                self.emitted == NONE
            };
            if due {
                result.sound = match (result.side, now) {
                    (LEFT, false) => LEFT_AHEAD,
                    (LEFT, true) => LEFT_NOW,
                    (_, false) => RIGHT_AHEAD,
                    (_, true) => RIGHT_NOW,
                };
                self.emitted = result.sound;
            }
        }
        result
    }
}

// Measure headings over 12 m of path, not a pair of tiny map segments.
fn arm<'a>(corner: Vertex, vertices: impl Iterator<Item = &'a Vertex>) -> Option<XY> {
    let mut prev = corner;
    for &v in vertices {
        let length = (v.along - corner.along).abs();
        if length >= 12.0 {
            let t = (length - 12.0) / (v.along - prev.along).abs();
            return Some(v.point.interpolate(prev.point, t));
        }
        prev = v;
    }
    ((prev.along - corner.along).abs() >= 8.0).then_some(prev.point)
}

fn turns(path: &[Vertex]) -> VecDeque<Turn> {
    let mut turns = VecDeque::<Turn>::new();
    for (i, &v) in path.iter().enumerate() {
        let Some(before) = arm(v, path[..i].iter().rev()) else {
            continue;
        };
        let Some(after) = arm(v, path[i + 1..].iter()) else {
            continue;
        };
        let a = v.point.delta(before);
        let b = after.delta(v.point);
        let cross = a.east * b.north - a.north * b.east;
        let angle = cross.atan2(a.dot(b)).to_degrees();
        if angle.abs() < 50.0 {
            continue;
        }
        // Keep one peak per corner, including rounded corners.
        if let Some(last) = turns.back()
            && v.along - last.along < 12.0
        {
            if angle.abs() <= last.angle.abs() {
                continue;
            }
            turns.pop_back();
        }
        turns.push_back(Turn {
            along: v.along,
            angle,
            emitted: NONE,
        });
    }
    turns
}

// Evidence of walking back comes only from a continuous series of accurate
// positions along the route. Heading and device orientation play no part.
struct Motion {
    start: f64,
    previous: f64,
    low: f64,
    seconds: f64,
    drops: u8,
}

impl Motion {
    fn observe(&mut self, along: f64, dt: f64) -> bool {
        if (self.previous - along).abs() > 3.0 * dt + 2.0
            || along > self.low + 3.0
            || self.seconds + dt > 35.0
        {
            *self = Self::new(along);
            return false;
        }
        self.previous = along;
        self.seconds += dt;
        if self.low - along < 2.0 {
            return false;
        }
        self.low = along;
        self.drops = self.drops.saturating_add(1);
        self.drops >= 4 && self.seconds >= 8.0 && self.start - along >= 18.0
    }

    fn new(along: f64) -> Self {
        Self {
            start: along,
            previous: along,
            low: along,
            seconds: 0.0,
            drops: 0,
        }
    }
}

pub struct AirCompassRoute {
    origin: AirCompassPoint,
    path: Vec<Vertex>,
    turns: VecDeque<Turn>,
    forecast: AirCompassForecast,
    along: f64,
    has_match: bool,
    pending_jump: Option<f64>,
    far_fixes: u8,
    near_end: bool,
    arrived: bool,
    motion: Option<Motion>,
    warned_at: Option<f64>,
    last_reversal: Option<f64>,
}

impl AirCompassRoute {
    fn new(points: &[AirCompassPoint]) -> Option<Self> {
        let &origin = points.first()?;
        let mut path = Vec::with_capacity(points.len());
        let mut prev = origin.project(origin)?;
        let mut along = 0.0;
        path.push(Vertex { point: prev, along });
        for (i, p) in points.iter().enumerate().skip(1) {
            let point = p.project(origin)?;
            let distance = point.distance(prev);
            // Thin noisy chains and duplicates, preserving the destination.
            if distance < 0.01 || (distance < 3.0 && i + 1 < points.len()) {
                continue;
            }
            along += distance;
            path.push(Vertex { point, along });
            prev = point;
        }
        if !(10.0..=50_000.0).contains(&along) {
            return None;
        }
        let mut route = Self {
            origin,
            turns: turns(&path),
            path,
            forecast: AirCompassForecast::default(),
            along: 0.0,
            has_match: false,
            pending_jump: None,
            far_fixes: 0,
            near_end: false,
            arrived: false,
            motion: None,
            warned_at: None,
            last_reversal: None,
        };
        route.forecast = route.plan_forecast(along);
        Some(route)
    }

    // Check just the opening of the first cue window, assuming accurate
    // on-path fixes. Run guidance on a copy so no live cue is consumed.
    fn plan_forecast(&self, length_meters: f64) -> AirCompassForecast {
        let (along, sound) = if let Some(mut turn) = self.turns.front().cloned() {
            let lead = if turn.reversal() {
                REVERSAL_AHEAD_METERS
            } else {
                TURN_AHEAD_METERS
            };
            let along = (turn.along - lead).max(0.0);
            (along, turn.guidance(along, along, 0.0, 0.0).sound)
        } else {
            (length_meters - ARRIVAL_METERS, ARRIVAL)
        };

        // The window opens before the endpoint, including on short routes.
        let i = self.path.partition_point(|v| v.along <= along);
        let (a, b) = (self.path[i - 1], self.path[i]);
        let t = (along - a.along) / (b.along - a.along);
        let fix = a.point.interpolate(b.point, t);
        if sound == NONE || self.ambiguous(fix, along, 0.0, 0.0) {
            return AirCompassForecast {
                length_meters,
                ..AirCompassForecast::default()
            };
        }
        AirCompassForecast {
            length_meters,
            first_cue_meters: along,
            sound,
        }
    }

    fn projections(&self, fix: XY) -> impl Iterator<Item = (f64, f64)> {
        self.path.windows(2).map(move |segment| {
            let (a, b) = (segment[0], segment[1]);
            let d = b.point.delta(a.point);
            let t = (fix.delta(a.point).dot(d) / d.dot(d)).clamp(0.0, 1.0);
            let along = a.along + t * (b.along - a.along);
            let offset = fix.distance(a.point.interpolate(b.point, t));
            (along, offset)
        })
    }

    fn ambiguous(&self, fix: XY, along: f64, offset: f64, accuracy: f64) -> bool {
        self.projections(fix).any(|(s, d)| {
            let separation = (s - along).abs();
            // Beyond the local corner window, a distant return leg can still
            // compete within the reported error. Exclude nearby vertices on
            // the same stretch of path, even on densely sampled routes.
            separation > 12.0
                && (d <= (offset + accuracy.max(5.0)).min(10.0)
                    || (separation > 2.0 * d && d <= offset + accuracy))
        })
    }

    fn locate(&self, fix: XY) -> (f64, f64) {
        let mut best = f64::INFINITY;
        let mut location = (0.0, f64::INFINITY);
        for (along, offset) in self.projections(fix) {
            let score = offset + 0.1 * (along - self.along).abs().min(40.0);
            if score < best {
                best = score;
                location = (along, offset);
            }
        }
        location
    }

    // During an intentional shortcut, do not consume turns or issue a cue
    // until two consecutive fixes agree on an unambiguous forward rejoin.
    fn shortcut(&mut self, point: AirCompassPoint, accuracy: f64, dt: f64) -> AirCompassProgress {
        let waiting = AirCompassProgress::silent(UNCERTAIN);
        let previous = self.pending_jump.take();
        self.motion = None;
        self.near_end = false;
        self.far_fixes = 0;
        let Some(fix) = point.project(self.origin) else {
            return waiting;
        };
        if !(0.0..=10.0).contains(&accuracy) {
            return waiting;
        }
        let (along, offset) = self.locate(fix);
        if offset > 8.0
            || (along < self.along + 12.0 && self.forecast.length_meters - along > ARRIVAL_METERS)
            || self.ambiguous(fix, along, offset, accuracy)
        {
            return waiting;
        }
        if dt > 0.0 && dt <= 5.0 && previous.is_some_and(|s| (s - along).abs() <= 10.0) {
            // Let update compare the two actual fixes across nearby turns.
            self.pending_jump = previous;
            self.update(point, accuracy, dt)
        } else {
            self.pending_jump = Some(along);
            waiting
        }
    }

    fn update(&mut self, point: AirCompassPoint, accuracy: f64, dt: f64) -> AirCompassProgress {
        self.update_with_prior(point, accuracy, dt, None)
    }

    fn update_with_prior(
        &mut self,
        point: AirCompassPoint,
        accuracy: f64,
        dt: f64,
        prior: Option<(AirCompassPoint, f64)>,
    ) -> AirCompassProgress {
        if self.arrived {
            return AirCompassProgress::silent(ARRIVED);
        }
        let continuous = dt > 0.0 && dt <= 5.0;
        let mut was_near = std::mem::take(&mut self.near_end) && continuous;
        let pending = self.pending_jump.take().filter(|_| continuous);
        let far = std::mem::take(&mut self.far_fixes);
        let previous = self.motion.take().filter(|_| continuous);
        let uncertain = AirCompassProgress::silent(UNCERTAIN);
        let Some(fix) = point.project(self.origin) else {
            return uncertain;
        };
        if !(0.0..=10.0).contains(&accuracy) {
            return uncertain;
        }
        let (along, offset) = self.locate(fix);
        if offset > 15.0 + accuracy {
            self.far_fixes = far.saturating_add(1);
            return AirCompassProgress::silent(if far > 0 && continuous {
                OFF_ROUTE
            } else {
                UNCERTAIN
            });
        }
        if offset > 8.0 {
            return uncertain;
        }
        // A second plausible leg could be a crossing or a path that doubles
        // back over itself. Never pick a direction or arrive by tie-breaking.
        if self.ambiguous(fix, along, offset, accuracy) {
            return AirCompassProgress::silent(AMBIGUOUS);
        }
        let confirmed = pending.filter(|s| (s - along).abs() <= 10.0);
        // Once anchored, allow brisk walking plus 12 m of GPS scatter.
        // A larger step needs corroboration and is not arrival evidence.
        // Keep the original acquisition limit for first fixes and gaps.
        let step_limit = if continuous && self.has_match {
            12.0 + 3.0 * dt
        } else {
            50.0
        };
        if along > self.along + step_limit && confirmed.is_none() {
            self.pending_jump = Some(along);
            return uncertain;
        }
        let end = self.path[self.path.len() - 1]; // new requires a nonzero path
        let near_end = end.along - along <= ARRIVAL_METERS
            && fix.distance(end.point) <= ARRIVAL_METERS
            && accuracy <= 8.0;
        // Only the newest fix can advance the walk or emit a cue. A batched
        // predecessor can corroborate arrival, never consume a turn.
        if near_end && let Some((point, accuracy)) = prior {
            was_near = point.project(self.origin).is_some_and(|p| {
                let (s, offset) = self.locate(p);
                (0.0..=8.0).contains(&accuracy)
                    && end.along - s <= ARRIVAL_METERS
                    && p.distance(end.point) <= ARRIVAL_METERS
                    && s <= self.along + step_limit
                    && !self.ambiguous(p, s, offset, accuracy)
            });
        }
        // Even a small jump onto the outgoing leg would permanently suppress
        // a pending now cue. Require both fixes to cross the same corner.
        if self.turns.iter().take_while(|t| t.along < along).any(|t| {
            self.along < t.along
                && !t.reversal()
                && !matches!(t.emitted, LEFT_NOW | RIGHT_NOW)
                && !confirmed.is_some_and(|s| s > t.along)
        }) {
            self.pending_jump = Some(along);
            self.near_end = near_end;
            return uncertain;
        }
        let near_reversal = self.last_reversal.is_some_and(|s| (along - s).abs() < 35.0)
            || self
                .turns
                .front()
                .is_some_and(|t| t.reversal() && (along - t.along).abs() < 35.0);
        if accuracy <= 5.0 && offset <= 4.0 && !near_reversal {
            let mut motion = previous;
            let backwards = motion.as_mut().is_some_and(|m| m.observe(along, dt));
            self.motion = Some(motion.unwrap_or_else(|| Motion::new(along)));
            if let Some(low) = self.warned_at {
                if along < low + 12.0 && along < self.along - 4.0 {
                    self.warned_at = Some(low.min(along));
                    // If they start returning, cancel any pending detour
                    // without rearming the warning on a few meters of drift.
                    if along > low + 4.0 {
                        return uncertain;
                    }
                    return AirCompassProgress::silent(BACKTRACKING);
                }
                self.warned_at = None;
            }
            if backwards {
                self.warned_at = Some(along);
                return AirCompassProgress {
                    sound: WRONG_WAY,
                    ..AirCompassProgress::silent(BACKTRACKING)
                };
            }
        }
        if along < self.along - 10.0 {
            return uncertain;
        }
        self.along = self.along.max(along);
        self.has_match = true;
        self.near_end = near_end;
        if self.near_end && was_near {
            self.arrived = true;
            return AirCompassProgress {
                sound: ARRIVAL,
                ..AirCompassProgress::silent(ARRIVED)
            };
        }

        // Allow drift around the corner without announcing the following
        // turn early. Never emit a stale cue from the outgoing leg.
        while self.turns.front().is_some_and(|t| along > t.along + 6.0) {
            if let Some(turn) = self.turns.pop_front()
                && turn.reversal()
            {
                self.last_reversal = Some(turn.along);
            }
        }
        // Keep the corner queued through the drift window, but don't display
        // a stale arrow (even if the next fix drifts back before the corner).
        if let Some(turn) = self.turns.front_mut()
            && (turn.reversal() || self.along <= turn.along)
        {
            return turn.guidance(along, self.along, offset, accuracy);
        }
        AirCompassProgress {
            distance_meters: end.along - along,
            ..AirCompassProgress::silent(TRACKING)
        }
    }
}

/// # Safety
/// For an in-range count, a non-null aligned pointer must reference `count`
/// initialized points in one readable allocation for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_create(
    points: *const AirCompassPoint,
    count: u32,
) -> *mut AirCompassRoute {
    if !(2..=16_384).contains(&count) || points.is_null() || !points.is_aligned() {
        return ptr::null_mut();
    }
    // SAFETY: Count is bounded; the caller supplies readable storage.
    let points = unsafe { slice::from_raw_parts(points, count as usize) };
    AirCompassRoute::new(points).map_or(ptr::null_mut(), |route| Box::into_raw(Box::new(route)))
}

/// # Safety
/// A non-null route must be a live handle from create, exclusively borrowed for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_shortcut(
    route: *mut AirCompassRoute,
    point: AirCompassPoint,
    accuracy: f64,
    dt: f64,
) -> AirCompassProgress {
    // SAFETY: The caller grants exclusive access for the duration of the update.
    match unsafe { route.as_mut() } {
        Some(route) => route.shortcut(point, accuracy, dt),
        None => AirCompassProgress::silent(UNCERTAIN),
    }
}

/// # Safety
/// A non-null route must be a live handle from create, shared read-only for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_progress_meters(route: *const AirCompassRoute) -> f64 {
    // SAFETY: The caller grants shared access for this call.
    unsafe { route.as_ref() }.map_or(0.0, |route| route.along)
}

/// # Safety
/// A non-null route must be a live handle from create, shared read-only for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_forecast(
    route: *const AirCompassRoute,
) -> AirCompassForecast {
    // SAFETY: The caller grants shared access for this call.
    unsafe { route.as_ref() }.map_or_else(AirCompassForecast::default, |route| route.forecast)
}

/// # Safety
/// A non-null route must be a live, exclusively borrowed handle from create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_update(
    route: *mut AirCompassRoute,
    point: AirCompassPoint,
    horizontal_accuracy_meters: f64,
    elapsed_seconds: f64,
) -> AirCompassProgress {
    // SAFETY: The caller grants exclusive access for this call.
    match unsafe { route.as_mut() } {
        Some(route) => route.update(point, horizontal_accuracy_meters, elapsed_seconds),
        None => AirCompassProgress::silent(UNCERTAIN),
    }
}

/// # Safety
/// Same exclusive handle rules as aircompass_route_update.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_update_batch(
    route: *mut AirCompassRoute,
    point: AirCompassPoint,
    accuracy: f64,
    elapsed: f64,
    prior: AirCompassPoint,
    prior_accuracy: f64,
) -> AirCompassProgress {
    // SAFETY: The caller grants exclusive access for this call.
    match unsafe { route.as_mut() } {
        Some(route) => {
            route.update_with_prior(point, accuracy, elapsed, Some((prior, prior_accuracy)))
        }
        None => AirCompassProgress::silent(UNCERTAIN),
    }
}

/// # Safety
/// A non-null route must be a live handle from create with no other users.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_free(route: *mut AirCompassRoute) {
    if !route.is_null() {
        // SAFETY: Ownership of the original Box is returned exactly once.
        unsafe { drop(Box::from_raw(route)) };
    }
}

#[cfg(test)]
mod tests;
