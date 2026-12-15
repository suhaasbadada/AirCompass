import CoreLocation
import MapKit
import SwiftUI

@main
struct SimulationReplay {
    static func main() {
        func point(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: north / 111_195, longitude: east / 111_195)
        }
        func walk(_ points: [CLLocationCoordinate2D]) -> WalkSimulation? {
            WalkSimulation(MKPolyline(coordinates: points, count: points.count))
        }
        func finish(_ walk: WalkSimulation, step: Double) -> [Cue] {
            var cues: [Cue] = []
            for _ in 0..<2_000 {
                if let cue = walk.advance(seconds: step)?.cue { cues.append(cue) }
                if walk.state != .playing { return cues }
            }
            preconditionFailure("Simulation failed to terminate")
        }

        let start = point(0, 0)
        precondition(walk([start]) == nil && walk([start, start]) == nil)
        precondition(walk([start, point(2, 0)]) == nil)
        let straight = walk([start, point(120, 0)])!
        var follow = WalkFollow()
        follow.select(.following)
        func camera(_ walk: WalkSimulation) -> MapCamera? {
            let p = walk.coordinate
            let result = follow.camera(at: CLLocation(latitude: p.latitude, longitude: p.longitude), simulated: walk.bearing)
            if let result { precondition(result.pitch == 60 && result.distance == 175) }
            return result
        }
        precondition(camera(straight)?.heading == 90)
        precondition(straight.state == .playing && straight.speed == 1 && !straight.canBacktrack)
        straight.backtrack()
        straight.speed = 3
        precondition(!straight.isBacktracking && straight.speed == 1)
        for invalid in [0, -1, Double.nan, .infinity] {
            precondition(straight.advance(seconds: invalid) == nil && straight.distance == 0)
        }
        var seconds = 0.0
        for speed in [1, 2, 5, 10] {
            straight.speed = speed
            for _ in 0..<20 { _ = straight.advance(seconds: 0.1) }
            seconds += 2 * Double(speed)
            precondition(abs(straight.distance - seconds * 1.4) < 0.001)
        }
        let before = straight.distance
        precondition(straight.canBacktrack)
        straight.backtrack()
        _ = straight.advance(seconds: 0.8)
        precondition(camera(straight)?.heading == 270)
        precondition(straight.isBacktracking && abs(straight.distance - (before - 11.2)) < 0.001)
        straight.pause()
        let frozen = straight.distance
        precondition(straight.advance(seconds: 300) == nil && straight.distance == frozen)
        straight.play()
        let warning = straight.advance(seconds: 30)
        precondition(warning?.cue == .wrongWay && warning?.status == AIRCOMPASS_ROUTE_WRONG_WAY)
        precondition(straight.isBacktracking && !straight.canBacktrack)
        let recovery = straight.advance(seconds: 3)
        precondition(camera(straight)?.heading == 90)
        precondition(!straight.isBacktracking && recovery?.status == AIRCOMPASS_ROUTE_TRACKING)
        precondition(finish(straight, step: 0.1) == [.arrival] && straight.state == .arrived)

        let corner = point(60, 0)
        let turns = walk([start, corner, corner, point(60, 50), point(110, 50)])!
        precondition(abs(turns.length - 160) < 1)
        precondition(turns.advance(seconds: 300)?.cue == .leftAhead)
        precondition((30...32).contains(turns.distance))
        turns.pause()
        turns.play()
        precondition(turns.advance(seconds: 0.1)?.sound == AIRCOMPASS_CUE_NONE)
        precondition(turns.recentCues == [.leftAhead])
        precondition(turns.advance(seconds: 300)?.cue == .leftNow)
        precondition(camera(turns)?.heading == 90)
        _ = turns.advance(seconds: 10)
        precondition(camera(turns)?.heading == 0)
        follow.select(.overview)
        precondition(camera(turns) == nil)
        precondition(abs(turns.coordinate.longitude - corner.longitude) < 1e-7)
        precondition(abs(turns.coordinate.latitude - point(60, 7).latitude) < 1e-5)
        precondition(finish(turns, step: 300) == [.rightAhead, .rightNow, .arrival])
        precondition(turns.state == .arrived && turns.length - turns.distance < 8)
        follow.select(.following)
        precondition(camera(turns)?.heading == 90)
        turns.play()
        precondition(turns.advance(seconds: 1) == nil)
        for speed in [1, 2, 5, 10] {
            turns.restart()
            precondition(turns.recentCues.isEmpty)
            precondition(turns.state == .playing && turns.distance == 0 && turns.speed == 1)
            turns.speed = speed
            let cues = finish(turns, step: 0.1)
            precondition(cues == [.leftAhead, .leftNow, .rightAhead, .rightNow, .arrival])
            precondition(turns.recentCues == cues)
        }

        let longer = walk([start, corner, point(60, 50), point(110, 50), point(110, 110)])!
        let sequence = finish(longer, step: 0.1)
        precondition(sequence.count > 5 && longer.recentCues == Array(sequence.suffix(5)))

        let overlap = walk([start, corner, start])!
        precondition(finish(overlap, step: 1).isEmpty)
        precondition(overlap.state == .unsupported && overlap.distance == overlap.length)
        let crossing = walk([CLLocationCoordinate2D(latitude: 0, longitude: 179.9999),
                             CLLocationCoordinate2D(latitude: 0, longitude: -179.9999)])!
        precondition(abs(crossing.length - 22.24) < 0.1)
        precondition(camera(crossing)?.heading == 90)
        _ = crossing.advance(seconds: 8)
        precondition(abs(crossing.coordinate.longitude) > 179.9999)
        precondition(finish(crossing, step: 1) == [.arrival])
        print("Synthetic walk simulation replay passed")
    }
}
