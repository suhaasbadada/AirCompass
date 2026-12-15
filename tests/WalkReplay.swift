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
        func makeTracker(_ path: [CLLocationCoordinate2D]) -> RouteTracker {
            RouteTracker(MKPolyline(coordinates: path, count: path.count))!
        }
        var tracker = makeTracker([point(0, 0), point(60, 0), point(60, 60)])
        let forecast = tracker.forecast
        precondition(forecast.sound == AIRCOMPASS_CUE_LEFT_AHEAD)
        precondition(abs(forecast.first_cue_meters - 30) < 0.1 && tracker.progressMeters == 0)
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
        precondition(fix(3, 40, 0)?.cue == .leftAhead)
        precondition(abs(tracker.progressMeters - 40) < 0.1)
        precondition(fix(3, 55, 0) == nil && fix(2, 55, 0) == nil)
        precondition(fix(4, 41, 0)?.sound == AIRCOMPASS_CUE_NONE)
        let turn = fix(5, 55, 0)!.cue!
        precondition(turn == .leftNow)
        let buffer = try turn.buffer()
        precondition(buffer.frameLength == 14_640)
        let channels = buffer.floatChannelData!
        precondition(abs(channels[0][8_000]) > 7 * abs(channels[1][8_000]))
        precondition(fix(6, 60, 25)?.side == AIRCOMPASS_SIDE_NONE)
        precondition(fix(7, 60, 58)?.status == AIRCOMPASS_ROUTE_TRACKING)
        let arrival = fix(8, 60, 59)!
        precondition(arrival.status == AIRCOMPASS_ROUTE_ARRIVED && arrival.cue == .arrival)
        precondition(fix(9, 60, 59)?.sound == AIRCOMPASS_CUE_NONE)

        tracker = makeTracker([point(0, 0), point(60, 0), point(0, 25)])
        precondition(fix(0, 36, 0, accuracy: 9)?.cue == nil)
        precondition(fix(1, 38, 0)?.cue == .uTurn)
        precondition(fix(2, 40, 0)?.cue == nil)
        tracker = makeTracker([point(0, 0), point(60, 0), point(0, 0)])
        precondition(fix(0, 38, 0)?.status == AIRCOMPASS_ROUTE_AMBIGUOUS)

        for pause in [true, false] {
            tracker = makeTracker([point(0, 0), point(100, 0)])
            var cues: [Cue] = []
            for second in 0...26 {
                if pause && second == 13 { tracker.breakContinuity() }
                let position = fix(Double(second), 40 - Double(second), 0)!
                if let cue = position.cue { cues.append(cue) }
            }
            precondition(cues == (pause ? [] : [.wrongWay]))
        }
        for cue in [Cue.uTurn, .wrongWay, .arrival] {
            let preview = try cue.buffer()
            precondition((0.30...0.45).contains(cue.duration))
            precondition(preview.frameLength == UInt32((cue.duration * Cue.rate).rounded()))
            let stereo = preview.floatChannelData!
            precondition(stereo[0][1234] == stereo[1][1234] && stereo[0][1234] != 0)
        }
        print("MapKit → Rust → Swift walking replay passed")
    }
}
