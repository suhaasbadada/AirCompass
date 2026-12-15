import Combine
import MapKit

private final class TestLocationManager: CLLocationManager {
    private(set) var listening = false
    var permission: CLAuthorizationStatus = .authorizedAlways
    override var authorizationStatus: CLAuthorizationStatus { permission }
    override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    override func startUpdatingLocation() { listening = true }
    override func stopUpdatingLocation() { listening = false }
}

@main
struct QuietStartTests {
    @MainActor static func main() async {
        func point(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: north / 111_195, longitude: east / 111_195)
        }
        func option(_ points: [CLLocationCoordinate2D], seconds: Double) -> WalkingRoute {
            let path = MKPolyline(coordinates: points, count: points.count)
            return WalkingRoute(polyline: path, distance: 200, expectedTravelTime: seconds)!
        }

        let start = point(0, 0), end = point(60, 140)
        let fast = option([start, point(60, 0), end], seconds: 160)
        let quiet = option([start, point(0, 140), end], seconds: 180)
        let duplicate = option([start, point(60, 0), end], seconds: 200)
        let choices = WalkingRoute.choices([quiet, duplicate, fast])
        precondition(choices.map(\.id) == [fast.id, quiet.id])
        precondition(WalkingRoute.quieterAlternative(in: choices) == quiet.id)
        precondition(fast.firstCue?.cue == .leftAhead && quiet.firstCue?.cue == .rightAhead)
        precondition(abs(fast.firstCue!.seconds - 24) < 0.1)
        precondition(abs(quiet.firstCue!.seconds - 99) < 0.1)
        precondition(quiet.expectedTravelTime - fast.expectedTravelTime == 20)
        precondition(fast.tracker.progressMeters == 0 && quiet.tracker.progressMeters == 0)
        precondition(WalkingRoute.quieterAlternative(in: [fast]) == nil)

        let immediate = option([start, point(20, 0), point(20, 100)], seconds: 100)
        precondition(immediate.firstCue?.seconds == 0)
        let straight = option([start, point(0, 200)], seconds: 100)
        precondition(straight.firstCue?.cue == .arrival && abs(straight.firstCue!.seconds - 96) < 0.1)
        let overlap = option([start, point(0, 100), start], seconds: 120)
        precondition(overlap.firstCue == nil)
        precondition(WalkingRoute.quieterAlternative(in: [overlap, quiet]) == nil)

        // Exercise selection through the actual session. No location manager,
        // directions request or audio output is needed for this rehearsal.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = WalkHistory(directory: directory)
        let trialHistory = WalkHistory(directory: directory.appendingPathComponent("practice"))
        let sample = WalkingRoute.practice()!
        let excerpt = await sample.openingSounds()
        precondition(excerpt.map(\.cue) == [.leftAhead, .leftNow, .rightAhead, .rightNow, .arrival])
        precondition(sample.tracker.progressMeters == 0)
        let canceled = Task { @MainActor in await sample.openingSounds() }
        canceled.cancel()
        let canceledEvents = await canceled.value
        precondition(canceledEvents.isEmpty)
        let trial = WalkSession(history: trialHistory, makeManager: { fatalError("Practice requested GPS") },
                                directions: { _, _ in fatalError("Practice requested directions") })
        var heard: [Cue] = []
        let trialAudio = trial.cues.sink { heard.append($0) }
        defer { trialAudio.cancel() }
        trial.practice()
        precondition(trial.practicing && trial.simulation?.speed == 5 && trial.destination == nil)
        trial.leaveForeground(background: true)
        trial.advanceSimulation(seconds: 100)
        precondition(heard.isEmpty && trial.simulation?.state == .paused)
        trial.resumeSimulation()
        for _ in 0..<270 { trial.advanceSimulation(seconds: 0.1) }
        precondition(heard == [.leftAhead, .leftNow, .rightAhead, .rightNow, .arrival])
        precondition(trial.simulation?.state == .arrived && trialHistory.records.count == 1)
        precondition(trialHistory.records[0].isSimulation)
        trial.endSimulation()
        precondition(!trial.practicing && trial.phase == .idle && trial.route == nil)
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = WalkSession(history: history, preferences: preferences)
        var triggered: [Cue] = []
        let subscription = session.cues.sink { triggered.append($0) }
        defer { subscription.cancel() }
        session.preview([quiet, fast, duplicate])
        precondition(session.route?.id == fast.id && session.choices.count == 2)
        session.chooseRoute(quiet.id)
        session.simulate()
        session.chooseRoute(fast.id)
        precondition(session.route?.id == quiet.id && session.isGuiding)
        session.setSpeed(10)
        session.advanceSimulation(seconds: 2)
        preferences.set(true, forKey: "pocketMode")
        session.leaveForeground(background: true)
        session.advanceSimulation(seconds: 500)
        precondition(!session.isGuiding && history.records.isEmpty)
        session.resumeSimulation()
        for _ in 0..<180 { session.advanceSimulation(seconds: 0.1) }
        precondition(!session.isGuiding && session.simulation?.state == .arrived)
        precondition(session.location == nil && session.route?.tracker.progressMeters == 0)
        precondition(triggered == [.rightAhead, .rightNow, .arrival])
        session.endSimulation()
        precondition(session.phase == .preview && history.records.count == 1)
        let saved = history.records[0]
        var unlocked = false
        let protectedDirectory = directory.appendingPathComponent("protected")
        let protectedHistory = WalkHistory(directory: protectedDirectory, canAccessArchive: { unlocked })
        protectedHistory.add(saved)
        protectedHistory.flushPending()
        precondition(!FileManager.default.fileExists(atPath: protectedDirectory.path))
        unlocked = true
        protectedHistory.flushPending()
        protectedHistory.flushPending()
        precondition(WalkHistory(directory: protectedDirectory).records == [saved])
        precondition(saved.completed && saved.isSimulation && saved.events.map(\.cue) == triggered)
        precondition((137...141).contains(saved.activeDuration) && saved.progressMeters > 192)

        session.chooseRoute(fast.id)
        session.simulate()
        session.advanceSimulation(seconds: 25)
        session.pause()
        session.endSimulation()
        let records = WalkHistory(directory: directory).records
        precondition(records.count == 2 && records.allSatisfy(\.isSimulation))
        precondition(!records[0].completed && records[0].events.map(\.cue) == [.leftAhead])
        precondition(!session.isGuiding && session.route?.tracker.progressMeters == 0)
        preferences.set(false, forKey: "saveRehearsals")
        preferences.set(5, forKey: "simulationSpeed")
        session.simulate()
        precondition(session.simulation?.speed == 5)
        session.setSpeed(2)
        session.restartSimulation()
        precondition(session.simulation?.speed == 5)
        session.advanceSimulation(seconds: 5)
        session.endSimulation()
        precondition(WalkHistory(directory: directory).records.count == 2)
        precondition(DistanceUnits.imperial.format(1609.344) == "1 mi")
        precondition(DistanceUnits.imperial.format(10, accuracy: true) == "33 ft")
        precondition(DistanceUnits.metric.format(1000) == "1 km")
        let manager = TestLocationManager()
        let live = WalkSession(history: history, preferences: preferences, makeManager: { manager })
        let destination = MKMapItem.forCurrentLocation()
        live.select(destination)
        live.preview([fast, quiet])
        live.start()
        live.leaveForeground(background: true)
        precondition(live.pocketMode && manager.listening)
        live.replan()
        precondition(live.replanning && !live.pocketMode && live.destination === destination)
        live.cancelRequest()
        precondition(live.phase == .paused && !manager.listening && live.route?.id == fast.id)
        live.replan()
        live.preview([])
        precondition(live.phase == .paused && live.choices.count == 2 && live.route?.id == fast.id)
        preferences.set(false, forKey: "pocketMode")
        live.start()
        live.leaveForeground(background: true)
        precondition(live.phase == .paused && !manager.listening)
        live.replan()
        live.locationManager(manager, didFailWithError: CLError(.network))
        precondition(live.phase == .paused && live.destination === destination && !manager.listening)
        live.replan()
        live.preview([quiet])
        precondition(live.phase == .preview && live.route?.id == quiet.id && live.destination === destination)
        live.end()

        // Drive the real Core Location delegate and Rust matcher without GPS or
        // network calls. A late answer after rejoining must be discarded.
        var instant = Date()
        let original = option([start, point(60, 0), end], seconds: 160)
        let replacement = option([point(30, 40), point(30, 140), end], seconds: 100)
        var requests = 0
        var reply: CheckedContinuation<[WalkingRoute], Never>?
        let (started, signal) = AsyncStream<Void>.makeStream()
        preferences.set(true, forKey: "pocketMode")
        let automatic = WalkSession(history: history, preferences: preferences, makeManager: { manager },
                                    now: { instant }, directions: { _, target in
            precondition(target === destination)
            requests += 1
            if requests == 1 {
                return await withCheckedContinuation {
                    reply = $0
                    signal.yield()
                    signal.finish()
                }
            }
            if requests == 2 { throw CLError(.network) }
            return [replacement]
        })
        func feed(_ east: Double, _ north: Double, accuracy: Double = 4) {
            instant.addTimeInterval(1)
            let fix = CLLocation(coordinate: point(east, north), altitude: 0, horizontalAccuracy: accuracy,
                                 verticalAccuracy: 2, timestamp: instant)
            automatic.locationManager(manager, didUpdateLocations: [fix])
        }
        automatic.select(destination)
        automatic.preview([original])
        automatic.start()
        automatic.leaveForeground(background: true)
        feed(12, 0)
        precondition(!automatic.guidance.isEmpty)
        let initial = automatic.remaining!
        precondition(abs(initial.meters - 188) < 0.5 && abs(initial.seconds - 150.4) < 0.5)
        automatic.locationManager(manager, didFailWithError: CLError(.locationUnknown))
        precondition(automatic.location == nil && automatic.guidance.isEmpty && manager.listening && automatic.remaining == nil)
        feed(14, 0)
        precondition(!automatic.guidance.isEmpty)
        manager.permission = .denied
        automatic.locationManagerDidChangeAuthorization(manager)
        precondition(automatic.needsLocationSettings && automatic.phase == .paused && !manager.listening)
        manager.permission = .authorizedAlways
        automatic.locationManagerDidChangeAuthorization(manager)
        precondition(!automatic.needsLocationSettings && automatic.phase == .paused)
        automatic.start()
        precondition(manager.listening && automatic.route?.id == original.id)
        feed(20, 0)
        for _ in 0..<8 { feed(30, 40, accuracy: 25) }
        precondition(automatic.remaining == nil)
        feed(30, 40)
        precondition(automatic.rerouteTask == nil)
        for _ in 0..<4 { feed(30, 40) }
        let late = automatic.rerouteTask!
        for await _ in started { break }
        feed(21, 0)
        reply!.resume(returning: [replacement])
        await late.value
        precondition(automatic.route?.id == original.id && automatic.rerouteTask == nil)
        for _ in 0..<5 { feed(30, 40) }
        await automatic.rerouteTask!.value
        precondition(automatic.route?.id == original.id && manager.listening)
        for _ in 0..<19 { feed(30, 40) }
        precondition(automatic.rerouteTask == nil && requests == 2)
        feed(30, 40)
        await automatic.rerouteTask!.value
        precondition(automatic.route?.id == replacement.id && automatic.pocketMode && manager.listening)
        precondition(abs(automatic.remaining!.seconds - 100) < 0.1)
        feed(30, 55)
        automatic.toggleShortcut()
        precondition(automatic.remaining == nil)
        for _ in 0..<25 { feed(65, 70) }
        precondition(automatic.takingShortcut && automatic.rerouteTask == nil && requests == 3)
        feed(30, 100)
        precondition(automatic.takingShortcut)
        feed(30, 101)
        precondition(!automatic.takingShortcut && automatic.route?.id == replacement.id)
        precondition(automatic.pocketMode && manager.listening)
        feed(30, 106)
        automatic.end()
        precondition(!manager.listening && history.records.filter { !$0.isSimulation }.count == 1)
        precondition((39...43).contains(history.records.first(where: { !$0.isSimulation })!.progressMeters))
        print("Quiet Start, simulation, protected history, Pocket mode, rerouting and shortcut rejoin passed")
    }
}
