import CoreLocation
import MapKit
import SwiftUI

// One tracker per preview. Pause/resume keep it alive so cues don't repeat.
final class RouteTracker {
    private let handle: OpaquePointer
    private var lastFix = Date.distantPast
    private var continuous = false

    init?(_ polyline: MKPolyline) {
        guard (2...16_384).contains(polyline.pointCount) else { return nil }
        let points = UnsafeBufferPointer(start: polyline.points(), count: polyline.pointCount).map {
            AirCompassPoint($0.coordinate)
        }
        guard let route = aircompass_route_create(points, UInt32(points.count)) else { return nil }
        handle = route
    }

    deinit { aircompass_route_free(handle) }

    var progressMeters: Double { aircompass_route_progress_meters(handle) }
    var forecast: AirCompassForecast { aircompass_route_forecast(handle) }

    func breakContinuity() { continuous = false }

    func update(_ fix: CLLocation, at now: Date = Date(), shortcut: Bool = false,
                prior: CLLocation? = nil) -> AirCompassProgress? {
        guard fix.timestamp > lastFix else { return nil }
        guard fix.isFresh(at: now) else {
            breakContinuity()
            return nil
        }
        let elapsed = continuous ? fix.timestamp.timeIntervalSince(lastFix) : 0
        let previousTime = lastFix
        continuous = true
        lastFix = fix.timestamp
        if shortcut {
            return aircompass_route_shortcut(handle, AirCompassPoint(fix.coordinate), fix.horizontalAccuracy, elapsed)
        }
        if let prior, prior.timestamp > previousTime, prior.timestamp < fix.timestamp, prior.isFresh(at: now) {
            return aircompass_route_update_batch(handle, AirCompassPoint(fix.coordinate), fix.horizontalAccuracy,
                                                 elapsed, AirCompassPoint(prior.coordinate), prior.horizontalAccuracy)
        }
        return aircompass_route_update(handle, AirCompassPoint(fix.coordinate), fix.horizontalAccuracy, elapsed)
    }
}

private extension AirCompassPoint {
    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

extension CLLocation {
    static let freshnessWindow: TimeInterval = 5

    var isStationary: Bool {
        (0...0.4).contains(speed) && (0...0.5).contains(speedAccuracy)
    }

    func isFresh(at now: Date = Date()) -> Bool {
        (0...Self.freshnessWindow).contains(now.timeIntervalSince(timestamp)) &&
            CLLocationCoordinate2DIsValid(coordinate) && horizontalAccuracy.isFinite && horizontalAccuracy >= 0
    }
}

// Core Location course is clockwise from true north, independent of which
// way the phone is held. Never derive it from two jittering positions.
struct WalkBearing: Equatable {
    let degrees: Double

    init?(_ reading: Double, accuracy: Double, previous: Self? = nil) {
        guard (0..<360).contains(reading), (0...25).contains(accuracy) else { return nil }
        guard let previous else { degrees = reading; return }
        let delta = Self.difference(reading, previous.degrees)
        // Suppress tiny shifts, but don't smooth across a real corner.
        let step = abs(delta) < 5 ? 0 : abs(delta) < 35 ? delta / 2 : delta
        degrees = (previous.degrees + step + 360).truncatingRemainder(dividingBy: 360)
    }

    init?(courseOf fix: CLLocation, at now: Date, previous: Self?) {
        guard fix.isFresh(at: now), fix.horizontalAccuracy <= 10,
              fix.speed.isFinite, fix.speed >= 0.8, fix.speedAccuracy >= 0,
              fix.speed - fix.speedAccuracy >= 0.4 else { return nil }
        self.init(fix.course, accuracy: fix.courseAccuracy, previous: previous)
    }

    var cardinal: String {
        ["N", "NE", "E", "SE", "S", "SW", "W", "NW"][Int((degrees + 22.5) / 45) % 8]
    }

    // SwiftUI annotations face the screen. Only the difference between
    // course and the rendered camera heading belongs on the arrow.
    func relative(to heading: Double) -> Double { Self.difference(degrees, heading) }

    private static func difference(_ angle: Double, _ reference: Double) -> Double {
        let delta = (angle - reference).truncatingRemainder(dividingBy: 360)
        return (delta + 540).truncatingRemainder(dividingBy: 360) - 180
    }

    init?(from a: MKMapPoint, to b: MKMapPoint) {
        let width = MKMapSize.world.width
        let east = b.x - a.x - ((b.x - a.x) / width).rounded() * width
        let north = a.y - b.y // Mercator y increases southward.
        guard hypot(east, north) > 0 else { return nil }
        self.init((atan2(east, north) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360), accuracy: 0)
    }

    // A route frame is for the camera only, never a measured direction or
    // a navigation cue. Use matched progress, not the nearest parallel leg.
    static func frame(_ line: MKPolyline, at meters: Double) -> (coordinate: CLLocationCoordinate2D, bearing: Self)? {
        let points = UnsafeBufferPointer(start: line.points(), count: line.pointCount)
        var remaining = meters
        var last: (CLLocationCoordinate2D, Self)?
        for (a, end) in zip(points, points.dropFirst()) {
            var b = end
            let width = MKMapSize.world.width
            b.x += ((a.x - b.x) / width).rounded() * width
            let length = a.distance(to: b)
            if length > 0.5, let bearing = Self(from: a, to: b) {
                if length > remaining {
                    let fraction = remaining / length
                    var x = a.x + fraction * (b.x - a.x)
                    x -= floor(x / width) * width
                    let point = MKMapPoint(x: x, y: a.y + fraction * (b.y - a.y))
                    return (point.coordinate, bearing)
                }
                last = (end.coordinate, bearing)
            }
            remaining = max(0, remaining - length)
        }
        return last
    }
}

// Display state only: never feed camera orientation back into matching.
struct WalkFollow {
    enum Mode { case inactive, following, exploring, overview }
    private(set) var mode = Mode.inactive
    var enabled: Bool { mode == .following }
    private(set) var heading: WalkBearing?
    private(set) var travel: WalkBearing?
    private var pending: WalkBearing?
    private var lastSample: Date?
    private var lastCenter: CLLocation?
    private var lastHeading: Double?

    mutating func loseCourse() {
        travel = nil
        pending = nil
        lastSample = nil
    }

    mutating func select(_ mode: Mode) {
        self.mode = mode
        lastCenter = nil
    }

    // Enter perspective even before GPS is acquired. The route coordinate
    // is not published as a location or used to draw a walker.
    mutating func routeCamera(_ line: MKPolyline, at progress: Double) -> MapCamera? {
        guard enabled, let frame = WalkBearing.frame(line, at: progress) else { return nil }
        loseCourse()
        heading = frame.bearing
        return Self.perspective(frame.coordinate, along: frame.bearing)
    }

    mutating func observe(_ fix: CLLocation, at now: Date, tangent: @autoclosure () -> WalkBearing?) {
        guard fix.isFresh(at: now), fix.horizontalAccuracy <= 10 else { loseCourse(); return }
        if let lastSample {
            guard fix.timestamp > lastSample else { return }
            if fix.timestamp.timeIntervalSince(lastSample) > CLLocation.freshnessWindow { loseCourse() }
        }
        lastSample = fix.timestamp
        let measured = WalkBearing(courseOf: fix, at: now, previous: travel)
        guard let direction = measured ?? tangent() else {
            travel = nil
            pending = nil
            return
        }
        // A single bad course must not spin the map. A second, distinct
        // reading confirms a corner or a genuine reversal even at low speed.
        if let heading, abs(direction.relative(to: heading.degrees)) >= 55,
           pending.map({ abs(direction.relative(to: $0.degrees)) > 30 }) ?? true {
            pending = direction
            travel = nil
            return
        }
        pending = nil
        travel = measured
        heading = direction
    }

    mutating func camera(at fix: CLLocation, simulated: WalkBearing? = nil) -> MapCamera? {
        guard enabled else { return nil }
        if let simulated { heading = simulated }
        guard let heading else { return nil }
        if let lastCenter, let lastHeading {
            let threshold = simulated != nil ? 2 : fix.isStationary
                ? max(10, lastCenter.horizontalAccuracy + fix.horizontalAccuracy)
                : min(8, max(4, fix.horizontalAccuracy))
            let turning = abs(heading.relative(to: lastHeading)) >= 5
            guard turning || lastCenter.distance(from: fix) >= threshold else { return nil }
        }
        lastCenter = fix
        self.lastHeading = heading.degrees
        return Self.perspective(fix.coordinate, along: heading)
    }

    // At 60° pitch this puts the walker about 70% down a portrait map
    // and keeps both the immediate corner and the road beyond in view.
    static func perspective(_ coordinate: CLLocationCoordinate2D, along bearing: WalkBearing) -> MapCamera {
        var center = MKMapPoint(coordinate)
        let offset = 32 * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        let radians = bearing.degrees * .pi / 180
        center.x += sin(radians) * offset
        center.y -= cos(radians) * offset
        center.x -= floor(center.x / MKMapSize.world.width) * MKMapSize.world.width
        return MapCamera(centerCoordinate: center.coordinate, distance: 175, heading: bearing.degrees, pitch: 60)
    }
}

extension AirCompassProgress {
    var cue: Cue? { Cue(rawValue: sound) }
}

// A virtual walk owns its own tracker and never reads the device clock or GPS.
final class WalkSimulation {
    enum State { case playing, paused, arrived, unsupported }

    private let polyline: MKPolyline
    private let path: [(point: MKMapPoint, along: Double)]
    private var tracker: RouteTracker
    private var segment = 1
    private(set) var elapsed = 0.0
    private var nextFix = 0.0
    private var endpointFixes = 0
    private var lastProgress: AirCompassProgress?
    // Tracker events, not a claim that iOS played them. Independent of saved history.
    private(set) var recentCues: [Cue] = []
    private var turnAround: Double?
    private let backtrackMeters = 26.0

    let length: Double
    var progressMeters: Double { tracker.progressMeters }
    private(set) var distance = 0.0
    private(set) var state = State.playing
    var speed = 1 {
        didSet { if ![1, 2, 5, 10].contains(speed) { speed = oldValue } }
    }
    var isBacktracking: Bool { turnAround != nil }
    var bearing: WalkBearing? {
        let a = path[segment - 1].point, b = path[segment].point
        return isBacktracking ? WalkBearing(from: b, to: a) : WalkBearing(from: a, to: b)
    }
    var canBacktrack: Bool { state == .playing && !isBacktracking && distance >= backtrackMeters }

    init?(_ polyline: MKPolyline) {
        guard let tracker = RouteTracker(polyline) else { return nil }
        let points = UnsafeBufferPointer(start: polyline.points(), count: polyline.pointCount)
        var path = [(point: points[0], along: 0.0)]
        let width = MKMapSize.world.width
        for var point in points.dropFirst() {
            let previous = path[path.count - 1]
            // Keep adjacent points on the same copy of the map across the date line.
            point.x += ((previous.point.x - point.x) / width).rounded() * width
            let along = previous.along + previous.point.distance(to: point)
            guard along.isFinite else { return nil }
            if along > previous.along { path.append((point, along)) }
        }
        guard path.count > 1 else { return nil }
        self.polyline = polyline
        self.tracker = tracker
        self.path = path
        length = path[path.count - 1].along
    }

    var coordinate: CLLocationCoordinate2D {
        let a = path[segment - 1], b = path[segment]
        let t = (distance - a.along) / (b.along - a.along)
        let x = a.point.x + t * (b.point.x - a.point.x)
        let width = MKMapSize.world.width
        return MKMapPoint(x: x - floor(x / width) * width,
                          y: a.point.y + t * (b.point.y - a.point.y)).coordinate
    }

    func pause() {
        if state == .playing { state = .paused }
    }

    func play() {
        if state == .paused { state = .playing }
    }

    func restart() {
        guard let fresh = RouteTracker(polyline) else { state = .unsupported; return }
        tracker = fresh
        segment = 1
        elapsed = 0
        nextFix = 0
        endpointFixes = 0
        lastProgress = nil
        recentCues.removeAll()
        turnAround = nil
        distance = 0
        speed = 1
        state = .playing
    }

    func backtrack() {
        if canBacktrack { turnAround = distance - backtrackMeters }
    }

    private func move(to time: Double) {
        let meters = (time - elapsed) * 1.4
        elapsed = time
        if let target = turnAround {
            distance -= meters
            if distance <= target {
                distance = target + (target - distance)
                turnAround = nil
            }
        } else {
            distance = min(length, distance + meters)
        }
        while distance > path[segment].along { segment += 1 }
        while distance < path[segment - 1].along { segment -= 1 }
    }

    func advance(seconds: Double) -> AirCompassProgress? {
        let end = elapsed + seconds * Double(speed)
        guard state == .playing, seconds > 0, end.isFinite else { return nil }
        // Sample once per virtual second regardless of frame rate or playback speed.
        // Discard unused wall time at a cue so playback can wait for audio.
        while nextFix <= end {
            move(to: nextFix)
            let time = Date(timeIntervalSinceReferenceDate: nextFix)
            nextFix += 1
            let fix = CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 3,
                                 verticalAccuracy: 1, timestamp: time)
            guard let progress = tracker.update(fix, at: time) else { state = .unsupported; return nil }
            lastProgress = progress
            lastProgress?.sound = AIRCOMPASS_CUE_NONE
            if progress.status == AIRCOMPASS_ROUTE_ARRIVED {
                state = .arrived
            } else if distance == length {
                // Allow a pending jump and two consecutive fixes to confirm arrival.
                endpointFixes += 1
                if endpointFixes >= 3 { state = .unsupported }
            }
            if let cue = progress.cue {
                recentCues.append(cue)
                if recentCues.count > 5 { recentCues.removeFirst() }
                return progress
            }
            if state != .playing { return progress }
        }
        move(to: end)
        return lastProgress
    }
}
