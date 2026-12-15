use std::{collections::VecDeque, ptr, slice};

const UNCERTAIN: u32 = 0;
const TRACKING: u32 = 1;
const OFF_ROUTE: u32 = 2;
const ARRIVED: u32 = 3;

const LEFT: u32 = 0;
const RIGHT: u32 = 1;
const NO_SIDE: u32 = 2;

const NONE: u32 = 0;
const AHEAD: u32 = 1;
const NOW: u32 = 2;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AirCompassPoint {
    latitude: f64,
    longitude: f64,
}

#[repr(C)]
pub struct AirCompassProgress {
    status: u32,
    side: u32,
    distance_meters: f64,
    event: u32,
}

impl AirCompassProgress {
    fn silent(status: u32) -> Self {
        Self {
            status,
            side: NO_SIDE,
            distance_meters: 0.0,
            event: NONE,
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

struct Turn {
    along: f64,
    angle: f64,
    emitted: u32,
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
        // Keep one peak per corner, including rounded corners. Discard
        // reversals only afterwards so their shoulders don't suggest a side.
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
    turns.retain(|turn| turn.angle.abs() <= 150.0);
    turns
}

pub struct AirCompassRoute {
    origin: AirCompassPoint,
    path: Vec<Vertex>,
    turns: VecDeque<Turn>,
    along: f64,
    pending_jump: Option<f64>,
    far_fixes: u8,
    near_end: bool,
    arrived: bool,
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
        Some(Self {
            origin,
            turns: turns(&path),
            path,
            along: 0.0,
            pending_jump: None,
            far_fixes: 0,
            near_end: false,
            arrived: false,
        })
    }

    fn locate(&self, fix: XY) -> (f64, f64) {
        let mut best = f64::INFINITY;
        let mut location = (0.0, f64::INFINITY);
        for segment in self.path.windows(2) {
            let (a, b) = (segment[0], segment[1]);
            let d = b.point.delta(a.point);
            let t = (fix.delta(a.point).dot(d) / d.dot(d)).clamp(0.0, 1.0);
            let along = a.along + t * (b.along - a.along);
            let offset = fix.distance(a.point.interpolate(b.point, t));
            // At crossings prefer continuity over a marginally closer leg.
            let score = offset + 0.1 * (along - self.along).abs().min(40.0);
            if score < best {
                best = score;
                location = (along, offset);
            }
        }
        location
    }

    fn update(&mut self, point: AirCompassPoint, accuracy: f64) -> AirCompassProgress {
        if self.arrived {
            return AirCompassProgress::silent(ARRIVED);
        }
        let was_near = std::mem::take(&mut self.near_end);
        let pending = self.pending_jump.take();
        let far = std::mem::take(&mut self.far_fixes);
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
            return AirCompassProgress::silent(if far > 0 { OFF_ROUTE } else { UNCERTAIN });
        }
        if offset > 8.0 || along < self.along - 10.0 {
            return uncertain;
        }
        // A single jump must not consume turns or snap to the destination.
        if along > self.along + 50.0 && !pending.is_some_and(|s| (s - along).abs() <= 10.0) {
            self.pending_jump = Some(along);
            return uncertain;
        }
        self.along = self.along.max(along);
        let end = self.path[self.path.len() - 1]; // new requires a nonzero path
        self.near_end =
            end.along - along <= 8.0 && fix.distance(end.point) <= 8.0 && accuracy <= 8.0;
        if self.near_end && was_near {
            self.arrived = true;
            return AirCompassProgress::silent(ARRIVED);
        }

        // Allow drift around the corner without announcing the following
        // turn early. Never emit a stale cue from the outgoing leg.
        while self.turns.front().is_some_and(|t| along > t.along + 6.0) {
            self.turns.pop_front();
        }
        let mut result = AirCompassProgress::silent(TRACKING);
        result.distance_meters = end.along - along;
        if let Some(turn) = self.turns.front_mut() {
            result.side = if turn.angle > 0.0 { LEFT } else { RIGHT };
            let remaining = turn.along - along;
            result.distance_meters = remaining.max(0.0);
            // A missed turn can project exactly onto the corner from beyond it.
            // Also avoid firing NOW if jitter puts us back on the approach.
            if self.along <= turn.along
                && remaining <= 30.0
                && offset <= 5.0
                && (remaining > 0.01 || offset <= 1.0)
            {
                let event = if remaining <= 8.0 { NOW } else { AHEAD };
                if event > turn.emitted && (event != NOW || accuracy <= 8.0) {
                    turn.emitted = event;
                    result.event = event;
                }
            }
        }
        result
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
/// A non-null route must be a live, exclusively borrowed handle from create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aircompass_route_update(
    route: *mut AirCompassRoute,
    point: AirCompassPoint,
    horizontal_accuracy_meters: f64,
) -> AirCompassProgress {
    // SAFETY: The caller grants exclusive access for this call.
    match unsafe { route.as_mut() } {
        Some(route) => route.update(point, horizontal_accuracy_meters),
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
