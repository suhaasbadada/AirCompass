import CoreLocation
import MapKit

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

    func isFresh(at now: Date = Date()) -> Bool {
        (0...Self.freshnessWindow).contains(now.timeIntervalSince(timestamp)) &&
            CLLocationCoordinate2DIsValid(coordinate) && horizontalAccuracy.isFinite && horizontalAccuracy >= 0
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
