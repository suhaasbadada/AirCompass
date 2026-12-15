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

    func breakContinuity() { continuous = false }

    func update(_ fix: CLLocation, at now: Date = Date()) -> AirCompassProgress? {
        guard fix.timestamp > lastFix else { return nil }
        guard fix.isFresh(at: now) else {
            breakContinuity()
            return nil
        }
        let elapsed = continuous ? fix.timestamp.timeIntervalSince(lastFix) : 0
        continuous = true
        lastFix = fix.timestamp
        return aircompass_route_update(handle, AirCompassPoint(fix.coordinate), fix.horizontalAccuracy, elapsed)
    }
}

private extension AirCompassPoint {
    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

extension CLLocation {
    func isFresh(at now: Date = Date()) -> Bool {
        (0...5).contains(now.timeIntervalSince(timestamp)) &&
            CLLocationCoordinate2DIsValid(coordinate) && horizontalAccuracy.isFinite && horizontalAccuracy >= 0
    }
}

extension AirCompassProgress {
    var cue: Cue? { Cue(rawValue: sound) }
}
