import CoreLocation
import MapKit
import SwiftUI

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
        func bearing(_ degrees: Double, speed: Double = 1.4, accuracy: Double = 8,
                     age: Double = 0, previous: WalkBearing? = nil) -> WalkBearing? {
            let sample = CLLocation(coordinate: point(0, 0), altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 2,
                                    course: degrees, courseAccuracy: accuracy, speed: speed, speedAccuracy: 0.2,
                                    timestamp: start)
            return WalkBearing(courseOf: sample, at: start.addingTimeInterval(age), previous: previous)
        }
        for (degrees, cardinal) in [(0.0, "N"), (90.0, "E"), (180.0, "S"), (270.0, "W")] {
            let direction = bearing(degrees)!
            precondition(direction.degrees == degrees && direction.cardinal == cardinal)
        }
        let north = bearing(359)!
        precondition(bearing(1, previous: north) == north)
        precondition(bearing(9, previous: north)?.degrees == 4)
        precondition(bearing(351, previous: bearing(1))?.degrees == 356)
        precondition(bearing(90, previous: north)?.cardinal == "E")
        precondition(bearing(270, previous: bearing(90))?.cardinal == "W")
        precondition(bearing(190, speed: 0.2, previous: north) == nil)
        precondition(bearing(-1) == nil && bearing(360) == nil && bearing(.nan) == nil)
        precondition(bearing(90, accuracy: -1) == nil && bearing(90, accuracy: 60) == nil)
        precondition(bearing(90, age: 6) == nil)

        // Use the actual follow policy and MapCamera, including its forward
        // offset. A route tangent may orient the map, never the GPS arrow.
        func sample(_ time: Double, _ course: Double, speed: Double = 1.4,
                    error: Double = 4, courseError: Double = 8) -> CLLocation {
            CLLocation(coordinate: point(0, 0), altitude: 0, horizontalAccuracy: error, verticalAccuracy: 2,
                       course: course, courseAccuracy: courseError, speed: speed, speedAccuracy: 0.2,
                       timestamp: start.addingTimeInterval(time))
        }
        for (x, y, angle) in [(0.0, 1.0, 0.0), (1, 0, 90), (0, -1, 180), (-1, 0, 270)] {
            let path = [point(0, 0), point(0, 0), point(x * 60, y * 60), point((x - y) * 60, (y + x) * 60)]
            let line = MKPolyline(coordinates: path, count: path.count)
            let tangent = WalkBearing.frame(line, at: 0)!.bearing
            precondition(abs(tangent.relative(to: angle)) < 0.01)
            let next = WalkBearing.frame(line, at: 65)!
            precondition(abs(next.bearing.relative(to: angle - 90)) < 0.01)
            precondition(MKMapPoint(next.coordinate).distance(to: MKMapPoint(point(60*x - 5*y, 60*y + 5*x))) < 0.2)
            var follow = WalkFollow()
            follow.select(.following)
            let startup = follow.routeCamera(line, at: 0)!
            precondition(startup.pitch == 60 && startup.distance == 175 && follow.travel == nil)
            precondition(abs(tangent.relative(to: startup.heading)) < 0.01)
            let stopped = sample(0, 270, speed: 0)
            follow.observe(stopped, at: start, tangent: tangent)
            let camera = follow.camera(at: stopped)!
            precondition(camera.pitch == 60 && abs(tangent.relative(to: camera.heading)) < 0.01)
            precondition(follow.travel == nil)
            let offset = camera.centerCoordinate
            precondition((31...33).contains((offset.longitude * x + offset.latitude * y) * 111_195))
            let moving = sample(1, angle)
            follow.observe(moving, at: moving.timestamp, tangent: nil)
            precondition(abs(follow.travel!.relative(to: camera.heading)) < 0.01)
            precondition(abs(follow.travel!.relative(to: angle - 90) - 90) < 0.01)
            // With no usable course after a corner, follow the matched road
            // after corroboration, without implying a measured heading.
            for second in [2.0, 3] {
                let fix = sample(second, -1)
                follow.observe(fix, at: fix.timestamp, tangent: next.bearing)
                precondition(follow.travel == nil)
                if second == 2 { precondition(follow.camera(at: fix) == nil) }
                else { precondition(abs(next.bearing.relative(to: follow.camera(at: fix)!.heading)) < 0.01) }
            }
            follow.select(.overview)
            precondition(follow.routeCamera(line, at: 65) == nil && follow.camera(at: moving) == nil)
            follow.select(.following)
            let recovered = follow.routeCamera(line, at: 65)!
            precondition(recovered.pitch == 60 && abs(next.bearing.relative(to: recovered.heading)) < 0.01)
        }
        var follow = WalkFollow()
        follow.select(.following)
        func observe(_ fix: CLLocation) {
            follow.observe(fix, at: fix.timestamp, tangent: nil)
        }
        let first = sample(0, 359)
        observe(first)
        let initial = follow.camera(at: first)!
        for (i, angle) in [1.0, 358, 2, 356, 0, 179, 359].enumerated() {
            let fix = sample(Double(i + 1), angle)
            observe(fix)
            precondition(follow.camera(at: fix) == nil && follow.heading!.relative(to: initial.heading) == 0)
            if angle == 179 { precondition(follow.travel == nil) }
        }
        let turning = sample(8, 89)
        observe(turning)
        observe(turning) // Two view updates cannot corroborate one GPS sample.
        precondition(follow.travel == nil && follow.camera(at: turning) == nil)
        let east = sample(9, 90)
        observe(east)
        precondition(follow.camera(at: east)?.heading == 90)
        for fix in [sample(10, 270, speed: 0), sample(11, 180, error: 40), sample(12, 210, courseError: 65)] {
            observe(fix)
            precondition(follow.travel == nil && follow.heading?.degrees == 90)
        }
        follow.observe(east, at: start.addingTimeInterval(16), tangent: nil)
        precondition(follow.travel == nil && follow.heading?.degrees == 90)
        follow.select(.exploring)
        observe(sample(17, 269))
        let west = sample(18, 270)
        observe(west)
        precondition(follow.camera(at: west) == nil && follow.travel?.degrees == 270)
        follow.select(.following)
        precondition(follow.camera(at: west)?.heading == 270)
        print("Perspective: 60° pitch, 32 m lead, four cardinal starts, marker alignment, wrap/noise, stop, loss, turns with and without course, overview, pan and recenter passed")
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
        precondition(fix(22, 40, 0)?.cue == .leftAhead)
        precondition(abs(tracker.progressMeters - 40) < 0.1)
        precondition(fix(22, 55, 0) == nil && fix(21, 55, 0) == nil)
        precondition(fix(23, 41, 0)?.sound == AIRCOMPASS_CUE_NONE)
        let turn = fix(30, 55, 0)!.cue!
        precondition(turn == .leftNow)
        let buffer = try turn.buffer()
        precondition(buffer.frameLength == 14_640)
        let channels = buffer.floatChannelData!
        precondition(abs(channels[0][8_000]) > 7 * abs(channels[1][8_000]))
        precondition(fix(45, 60, 25)?.side == AIRCOMPASS_SIDE_NONE)
        precondition(fix(62, 60, 58)?.status == AIRCOMPASS_ROUTE_TRACKING)
        let arrival = fix(63, 60, 59)!
        precondition(arrival.status == AIRCOMPASS_ROUTE_ARRIVED && arrival.cue == .arrival)
        precondition(fix(64, 60, 59)?.sound == AIRCOMPASS_CUE_NONE)

        // Travel north, east, south and west. Map projections have a downward
        // y axis; the real bridge must still emit the correct relative turns.
        for (east, north) in [(0.0, 1.0), (1.0, 0.0), (0.0, -1.0), (-1.0, 0.0)] {
            for sign in [-1.0, 1.0] {
                tracker = makeTracker([point(0, 0), point(60 * east, 60 * north),
                                       point(60 * (east - sign * north), 60 * (north + sign * east))])
                var heard: [Cue] = []
                for step in 0...58 {
                    let d = Double(step)
                    if let cue = fix(d, east * d, north * d)?.cue { heard.append(cue) }
                }
                precondition(heard == (sign > 0 ? [.leftAhead, .leftNow] : [.rightAhead, .rightNow]))
            }
        }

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
        print("True course, north wrap, eight cardinal turns and MapKit → Rust → Swift walking replay passed")
    }
}
