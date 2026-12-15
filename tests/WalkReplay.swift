import CoreLocation
import MapKit

// Exercise the real MapKit → Rust → AVFoundation path without a location
// manager, network requests or an audio output.
@main
struct WalkReplay {
    static func main() throws {
        func point(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: north / 111_195, longitude: east / 111_195)
        }
        let path = [point(0, 0), point(60, 0), point(60, 60)]
        let tracker = RouteTracker(MKPolyline(coordinates: path, count: path.count))!
        let start = Date(timeIntervalSince1970: 1_000)
        func fix(_ seconds: Double, _ east: Double, _ north: Double, accuracy: Double = 4,
                 age: Double = 0) -> AirCompassProgress? {
            let time = start.addingTimeInterval(seconds)
            let sample = CLLocation(coordinate: point(east, north), altitude: 0,
                                    horizontalAccuracy: accuracy, verticalAccuracy: 1, timestamp: time)
            return tracker.update(sample, at: time.addingTimeInterval(age))
        }

        precondition(fix(0, 0, 0)?.status == AIRCOMPASS_ROUTE_TRACKING)
        precondition(fix(1, 40, 0, age: 8) == nil)
        precondition(fix(2, 40, 0, accuracy: 80)?.status == AIRCOMPASS_ROUTE_UNCERTAIN)
        let ahead = fix(3, 40, 0)!.cue!
        precondition(ahead.side == .left && !ahead.now)
        precondition(fix(3, 55, 0) == nil && fix(2, 55, 0) == nil)
        precondition(fix(4, 41, 0)?.event == AIRCOMPASS_EVENT_NONE)
        let turn = fix(5, 55, 0)!.cue!
        precondition(turn.side == .left && turn.now)
        let buffer = try Cue.buffer(turn.side, now: turn.now)
        precondition(buffer.frameLength == 27_840)
        let channels = buffer.floatChannelData!
        precondition(abs(channels[0][16_000]) > 7 * abs(channels[1][16_000]))
        precondition(fix(6, 60, 25)?.side == AIRCOMPASS_SIDE_NONE)
        precondition(fix(7, 60, 58)?.status == AIRCOMPASS_ROUTE_TRACKING)
        precondition(fix(8, 60, 59)?.status == AIRCOMPASS_ROUTE_ARRIVED)
        print("MapKit → Rust → Swift walking replay passed")
    }
}
