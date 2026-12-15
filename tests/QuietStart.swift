import Combine
import MapKit

private final class TestLocationManager: CLLocationManager {
    private(set) var listening = false
    var permission: CLAuthorizationStatus = .authorizedAlways
    override var authorizationStatus: CLAuthorizationStatus { permission }
    var cached: CLLocation?
    override var location: CLLocation? { cached }
    override func requestLocation() { fatalError("Unexpected GPS request in replay") }
    var accuracy: CLAccuracyAuthorization = .fullAccuracy
    override var accuracyAuthorization: CLAccuracyAuthorization { accuracy }
    override func requestWhenInUseAuthorization() {}
    override func startUpdatingLocation() { listening = true }
    override func stopUpdatingLocation() { listening = false }
}

@main
struct QuietStartTests {
    // Exercise the real ranking → selection → preview → live session path.
    // Supply synthetic search responses, directions, time and GPS only.
    @MainActor static func outdoorReplay(history: WalkHistory, preferences: UserDefaults) async {
        func point(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: north / 111_195, longitude: east / 111_195)
        }
        func place(_ east: Double, _ city: String) -> MKMapItem {
            let item = MKMapItem(placemark: MKPlacemark(coordinate: point(east, 140), addressDictionary: ["City": city]))
            item.name = "River Market"
            return item
        }
        let nearby = place(60, "Riverside"), distant = place(8000, "Lakeside")
        let endpoint = nearby.placemark.coordinate
        func route(_ points: [CLLocationCoordinate2D]) -> WalkingRoute {
            WalkingRoute(polyline: MKPolyline(coordinates: points, count: points.count),
                         distance: 200, expectedTravelTime: 150)!
        }
        let original = route([point(0, 0), point(60, 0), endpoint])
        let manager = TestLocationManager()
        var instant = Date(timeIntervalSinceReferenceDate: 500)
        var requests = 0
        let walk = WalkSession(history: history, preferences: preferences, makeManager: { manager }, now: { instant },
                               directions: { start, destination in
            precondition(destination === nearby)
            requests += 1
            if requests == 1 { return [original] }
            let here = start.placemark.coordinate
            return [route([here, CLLocationCoordinate2D(latitude: endpoint.latitude, longitude: here.longitude), endpoint])]
        })
        var cues: [Cue] = []
        let subscription = walk.cues.sink { cues.append($0) }
        defer { subscription.cancel() }
        func fix(_ east: Double, _ north: Double, accuracy: Double = 4, age: Double = 0, speed: Double = 1) -> CLLocation {
            CLLocation(coordinate: point(east, north), altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 2,
                       course: -1, courseAccuracy: -1, speed: speed, speedAccuracy: 0.2,
                       timestamp: instant.addingTimeInterval(-age))
        }
        func feed(_ x: Double, _ y: Double, speed: Double = 1) {
            instant.addTimeInterval(1)
            walk.locationManager(manager, didUpdateLocations: [fix(x, y, speed: speed)])
        }
        manager.cached = fix(0, 0)
        walk.resolvePlaces = { _ in [distant, nearby, nearby] }
        walk.search("riv mar")
        for await phase in walk.$phase.values where phase != .searching { break }
        let matches = walk.results
        precondition(matches.count == 2 && matches.first === nearby && matches.last === distant)
        precondition(nearby.placemark.locality != distant.placemark.locality)
        let reference = walk.resultReference!
        precondition((150...155).contains(reference.distance(from: nearby.placemark.location!)))
        precondition(reference.distance(from: distant.placemark.location!) > 7900)
        walk.select(matches[0])
        walk.useLocation()
        feed(0, 0)
        for await phase in walk.$phase.values where phase != .routing { break }
        precondition(walk.phase == .preview && walk.route?.id == original.id && !manager.listening)
        walk.start()
        for x in 0...20 { feed(Double(x), x.isMultiple(of: 2) ? 2 : -2) }
        feed(47, 0)
        precondition(original.tracker.progressMeters < 21 && cues.isEmpty && walk.remaining == nil && !walk.canFollowFix)
        feed(21, 0)
        for i in 0..<15 {
            feed(21, i.isMultiple(of: 2) ? 24 : 26, speed: 0)
            precondition(walk.rerouteTask == nil && walk.remaining == nil && walk.guidance.isEmpty)
            precondition(!walk.status.hasPrefix("Off route") && !walk.canFollowFix)
        }
        feed(22, 0)
        precondition(walk.remaining != nil)
        feed(22, 25)
        instant.addTimeInterval(1)
        walk.locationManager(manager, didUpdateLocations: [fix(22, 25, accuracy: 30, age: 0.5), fix(22, 25)])
        precondition(!walk.status.contains("Off route") && walk.guidance.isEmpty)
        feed(23, 0)
        instant.addTimeInterval(6)
        walk.locationManager(manager, didUpdateLocations: [fix(24, 0, age: 6)])
        precondition(walk.location == nil && walk.remaining == nil && walk.guidance.isEmpty && walk.status.contains("GPS"))
        for x in 24...58 { feed(Double(x), x.isMultiple(of: 2) ? 1 : -1) }
        precondition(cues == [.leftAhead, .leftNow])
        walk.pause()
        feed(60, 0)
        precondition(!manager.listening && walk.location == nil)
        walk.start()
        for y in 0...50 { feed(y.isMultiple(of: 2) ? 59 : 61, Double(y)) }
        precondition(requests == 1 && walk.route?.id == original.id && walk.rerouteTask == nil)
        var west = 60
        for x in (20..<60).reversed() {
            west = x
            feed(Double(x), 50)
            if let task = walk.rerouteTask { await task.value; break }
        }
        let recovery = 40 - west // seconds since the first >19 m lateral offset
        precondition((3...12).contains(recovery) && requests == 2 && walk.route?.id != original.id)
        let replacement = walk.route!.polyline
        let endpointError = replacement.points()[replacement.pointCount - 1].distance(to: MKMapPoint(endpoint))
        precondition(walk.destination === nearby && endpointError < 0.1)
        for y in 51...140 { feed(Double(west), Double(y)) }
        for x in (west + 1)...60 { feed(Double(x), 140) }
        precondition(walk.phase == .arrived && !manager.listening && requests == 2)
        precondition(cues == [.leftAhead, .leftNow, .rightAhead, .rightNow, .arrival])
        print("Outdoor: two same-name places, 15 s stationary drift, zero false replans; detour recovered in \(recovery) s; exact endpoint, 4 correct turn cues and one arrival")
        walk.end()

        let parallel = route([point(0, 0), point(60, 0), point(60, 14), point(0, 14)])
        walk.select(nearby)
        walk.preview([parallel])
        walk.start()
        feed(5, 0)
        for i in 0..<16 {
            instant.addTimeInterval(1)
            walk.locationManager(manager, didUpdateLocations: [fix(5, i.isMultiple(of: 2) ? 11 : 7, accuracy: 8)])
            precondition(walk.remaining == nil && walk.guidance.isEmpty && walk.rerouteTask == nil)
            precondition(!walk.canFollowFix && walk.phase == .walking && parallel.tracker.progressMeters < 5.1)
        }
        feed(6, 0)
        precondition(walk.remaining != nil && walk.canFollowFix && requests == 2 && cues.count == 5)
        print("Parallel legs: 16 ambiguous fixes, no false progress, cues or reroutes; recovered on next clear fix")
        walk.end()
    }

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
        let acceptanceHistory = WalkHistory(directory: directory.appendingPathComponent("outdoor"))
        await outdoorReplay(history: acceptanceHistory, preferences: preferences)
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
        manager.accuracy = .reducedAccuracy
        live.locationManagerDidChangeAuthorization(manager)
        precondition(live.needsLocationSettings && live.phase == .preview && !manager.listening)
        manager.accuracy = .fullAccuracy
        manager.permission = .denied
        live.locationManagerDidChangeAuthorization(manager)
        precondition(live.needsLocationSettings && !manager.listening)
        manager.permission = .authorizedAlways
        live.locationManagerDidChangeAuthorization(manager)
        precondition(!live.needsLocationSettings && !manager.listening)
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
        manager.permission = .notDetermined
        live.locationManagerDidChangeAuthorization(manager)
        precondition(live.phase == .paused && !manager.listening && live.route?.id == fast.id,
                     "Permission reset left replan listening")
        live.replan()
        live.locationManagerDidChangeAuthorization(manager)
        precondition(live.replanning && !manager.listening, "Canceled the initial permission prompt")
        manager.permission = .authorizedAlways
        live.locationManagerDidChangeAuthorization(manager)
        precondition(live.replanning && manager.listening)
        live.preview([quiet])
        precondition(live.phase == .preview && live.route?.id == quiet.id && live.destination === destination)
        live.end()

        // Drive the real Core Location delegate and Rust matcher without GPS or
        // network calls. A late answer after rejoining must be discarded.
        var instant = Date(timeIntervalSinceReferenceDate: 1_000)
        let original = option([start, point(60, 0), end], seconds: 160)
        let replacement = option([point(30, 40), point(30, 140), end], seconds: 100)
        var requests = 0
        let (pending, signal) = AsyncStream<CheckedContinuation<[WalkingRoute], Never>>.makeStream()
        var replies = pending.makeAsyncIterator()
        preferences.set(true, forKey: "pocketMode")
        let automatic = WalkSession(history: history, preferences: preferences, makeManager: { manager },
                                    now: { instant }, directions: { _, target in
            precondition(target === destination)
            requests += 1
            if requests == 2 { throw CLError(.network) }
            if requests == 3 { return [replacement] }
            return await withCheckedContinuation { signal.yield($0) }
        })
        func fix(_ east: Double, _ north: Double, age: Double = 0, accuracy: Double = 4) -> CLLocation {
            CLLocation(coordinate: point(east, north), altitude: 0, horizontalAccuracy: accuracy,
                       verticalAccuracy: 2, timestamp: instant.addingTimeInterval(-age))
        }
        func feed(_ east: Double, _ north: Double, accuracy: Double = 4) {
            instant.addTimeInterval(1)
            automatic.locationManager(manager, didUpdateLocations: [fix(east, north, accuracy: accuracy)])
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
        let deniedStatus = automatic.status
        manager.permission = .authorizedAlways
        automatic.locationManagerDidChangeAuthorization(manager)
        precondition(!automatic.needsLocationSettings && automatic.phase == .paused)
        precondition(automatic.status != deniedStatus && !manager.listening, "Stale permission warning")
        automatic.start()
        precondition(manager.listening && automatic.route?.id == original.id)
        feed(20, 0)
        for _ in 0..<8 { feed(30, 40, accuracy: 25) }
        precondition(automatic.remaining == nil)
        feed(30, 40)
        precondition(automatic.rerouteTask == nil)
        for _ in 0..<4 { feed(30, 40) }
        let late = automatic.rerouteTask!
        let reply = await replies.next()!
        feed(21, 0)
        reply.resume(returning: [replacement])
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

        // A suspended Pocket walk may receive callbacks before its GPS watchdog runs.
        preferences.set(false, forKey: "saveWalks")
        var signals: [Cue] = []
        let output = automatic.cues.sink { signals.append($0) }
        defer { output.cancel() }
        automatic.select(destination)
        automatic.preview([option([start, point(40, 0)], seconds: 30)])
        automatic.start()
        automatic.leaveForeground(background: true)
        feed(35, 0)
        instant.addTimeInterval(6)
        automatic.locationManager(manager, didUpdateLocations: [fix(39, 0, age: 4)])
        precondition(automatic.phase == .walking && signals.isEmpty, "Delayed fix confirmed stale arrival")
        precondition(automatic.remaining != nil)
        instant.addTimeInterval(2)
        automatic.locationManager(manager, didUpdateLocations: [fix(40, 0, age: 6)])
        precondition(automatic.location == nil && automatic.guidance.isEmpty && automatic.remaining == nil)
        feed(36, 0)
        automatic.pause()
        instant.addTimeInterval(1)
        automatic.start()
        automatic.locationManager(manager, didUpdateLocations: [fix(40, 0, age: 0.5)])
        precondition(automatic.location == nil && automatic.guidance.isEmpty)
        feed(37, 0)
        automatic.locationManager(manager, didUpdateLocations: [fix(40, 0), fix(40, 0, age: 1), fix(40, 0, age: -1)])
        precondition(automatic.phase == .walking && signals.isEmpty)
        instant.addTimeInterval(1)
        automatic.locationManager(manager, didUpdateLocations: [fix(38, 0), fix(40, 0, age: 2)])
        precondition(automatic.phase == .arrived && signals == [.arrival] && !manager.listening)
        feed(39, 0)
        precondition(signals == [.arrival])
        automatic.end()

        signals.removeAll()
        automatic.select(destination)
        automatic.preview([option([start, point(40, 0)], seconds: 30)])
        automatic.start()
        automatic.leaveForeground(background: true)
        feed(10, 0)
        instant.addTimeInterval(7)
        automatic.locationManager(manager, didUpdateLocations: [fix(36, 0), fix(36, 0)])
        precondition(automatic.phase == .walking && signals.isEmpty)
        instant.addTimeInterval(7)
        automatic.locationManager(manager, didUpdateLocations: [fix(36, 0, age: 2), fix(39, 0, age: 1),
                                                                 fix(25, 0)])
        precondition(automatic.phase == .walking && signals.isEmpty, "Old batch entries caused arrival")
        instant.addTimeInterval(7)
        automatic.locationManager(manager, didUpdateLocations: [fix(39, 0), fix(36, 0, age: 1)])
        precondition(automatic.phase == .arrived && signals == [.arrival] && !manager.listening,
                     "Two fresh endpoint fixes in one callback must confirm arrival")
        automatic.end()

        // Fresh by age, but captured while navigation was suspended. Neither
        // the whole batch nor a prior fix in a mixed batch may confirm arrival.
        for shortcut in [true, false] {
            signals.removeAll()
            automatic.select(destination)
            automatic.preview([option([start, point(40, 0)], seconds: 30)])
            automatic.start()
            feed(30, 0)
            if shortcut { automatic.toggleShortcut() }
            instant.addTimeInterval(4)
            let queued = [fix(36, 0, age: 2), fix(39, 0, age: 1)]
            if shortcut { automatic.toggleShortcut() }
            else { automatic.locationManager(manager, didFailWithError: CLError(.locationUnknown)) }
            automatic.locationManager(manager, didUpdateLocations: queued)
            precondition(automatic.phase == .walking && signals.isEmpty, "Queued fixes crossed a guidance boundary")
            instant.addTimeInterval(1)
            automatic.locationManager(manager, didUpdateLocations: queued + [fix(39, 0)])
            precondition(automatic.phase == .walking && signals.isEmpty, "Pre-recovery fix confirmed arrival")
            feed(40, 0)
            precondition(automatic.phase == .arrived && signals == [.arrival])
            automatic.end()
        }

        // Thirty minutes without a cue must not suppress the first turn.
        signals.removeAll()
        automatic.select(destination)
        automatic.preview([option([start, point(1840, 0), point(1840, 100)], seconds: 1940)])
        automatic.start()
        automatic.leaveForeground(background: true)
        for meter in 1...1800 { feed(Double(meter), 0) }
        precondition(signals.isEmpty && automatic.pocketMode && manager.listening)
        for meter in 1801...1840 { feed(Double(meter), 0) }
        precondition(signals == [.leftAhead, .leftNow])
        automatic.end()
        signals.removeAll()

        // The fastest candidate matches the new fix but ends at the wrong
        // place. Another matches the request position only, before we moved.
        let wrong = option([point(30, 40), point(30, 59)], seconds: 15)
        let outdated = option([point(30, 40), point(60, 40), end], seconds: 90)
        func newRoute() -> WalkingRoute {
            option([point(30, 40), point(30, 80), point(60, 80), end], seconds: 120)
        }
        let current = newRoute()
        automatic.select(destination)
        automatic.preview([option([start, point(60, 0), end], seconds: 160)])
        automatic.start()
        for _ in 0..<5 { feed(30, 40) }
        let delayed = automatic.rerouteTask!
        let answer = await replies.next()!
        for north in 41...55 { feed(30, Double(north)) }
        answer.resume(returning: [wrong, outdated, current])
        await delayed.value
        precondition(automatic.route?.id == current.id, "Accepted a route to the wrong endpoint")
        precondition(signals == [.rightAhead])
        feed(30, 56)
        precondition(automatic.phase == .walking && automatic.remaining != nil)
        automatic.end()

        // Briefly retracing a street and then recovering must not replan.
        // Continuing past the single warning should request a new path.
        for recoverBeforeReply in [true, false] {
            signals.removeAll()
            let outbound = option([start, point(0, 140), end], seconds: 180)
            automatic.select(destination)
            automatic.preview([outbound])
            automatic.start()
            let before = requests
            for y in 0...70 { feed(0, Double(y)) }
            for y in (60..<70).reversed() { feed(0, Double(y)) }
            for y in 61...75 { feed(0, Double(y)) }
            precondition(signals.isEmpty && automatic.rerouteTask == nil && automatic.remaining != nil)
            for y in (36..<75).reversed() {
                feed(0, Double(y))
                if automatic.rerouteTask != nil { break }
            }
            let pendingRoute = automatic.rerouteTask!
            let reply = await replies.next()!
            let y = automatic.location!.coordinate.latitude * 111_195
            precondition((40...53).contains(y) && signals == [.wrongWay] && automatic.guidance.isEmpty)
            let back = option([point(0, y), point(0, 140), end], seconds: 90)
            let onward = option([point(0, y), point(0, -20), point(60, -20), end], seconds: 210)
            if recoverBeforeReply {
                for step in 1...8 { feed(0, y + Double(step)) }
                precondition(pendingRoute.isCancelled && automatic.rerouteTask == nil)
            } else {
                for step in 1...6 { feed(0, y - Double(step)) }
            }
            reply.resume(returning: [back, onward])
            await pendingRoute.value
            if recoverBeforeReply {
                for step in 9...30 { feed(0, y + Double(step)) }
                precondition(automatic.route?.id == outbound.id)
            } else {
                precondition(automatic.route?.id == onward.id)
                for step in 7...27 { feed(0, y - Double(step)) }
            }
            precondition(signals == [.wrongWay] && requests == before + 1 && automatic.remaining != nil)
            precondition(automatic.destination === destination && automatic.rerouteTask == nil)
            print("Retrace: 10 m recovery silent; sustained reversal requested at \(Int((75 - y).rounded())) m, one warning, one request, late reply \(recoverBeforeReply ? "discarded" : "adopted onward route")")
            automatic.end()
        }
        signals.removeAll()

        // The selected alternative ends 60 m from the fastest route. Maps
        // snaps each replacement another 22 m east, 44 m in total.
        let selected = option([start, point(60, 0), end], seconds: 160)
        let nearby = option([point(30, 40), point(82, 140)], seconds: 100)
        let drifted = option([point(-20, 40), point(104, 140)], seconds: 90)
        automatic.select(destination)
        automatic.preview([option([start, point(0, 140)], seconds: 120), selected])
        automatic.chooseRoute(selected.id)
        automatic.start()
        for _ in 0..<5 { feed(30, 40) }
        let firstReroute = automatic.rerouteTask!
        let firstAnswer = await replies.next()!
        firstAnswer.resume(returning: [nearby])
        await firstReroute.value
        precondition(automatic.route?.id == nearby.id)
        for _ in 0..<20 { feed(-20, 40) }
        let secondReroute = automatic.rerouteTask!
        let secondAnswer = await replies.next()!
        secondAnswer.resume(returning: [drifted])
        await secondReroute.value
        precondition(automatic.route?.id == nearby.id && automatic.remaining == nil,
                     "Consecutive reroutes drifted 44 m from the selected endpoint")

        automatic.replan()
        automatic.preview([drifted])
        precondition(automatic.phase == .paused && automatic.route?.id == nearby.id)
        automatic.replan()
        let valid = option([point(-20, 40), end], seconds: 110)
        let alternate = option([point(-20, 40), point(82, 140)], seconds: 130)
        automatic.preview([drifted, valid, alternate])
        precondition(automatic.phase == .preview && automatic.choices.map(\.id) == [valid.id, alternate.id])
        automatic.chooseRoute(alternate.id)
        automatic.start()
        automatic.replan()
        automatic.preview([drifted])
        precondition(automatic.phase == .paused && automatic.route?.id == alternate.id)
        automatic.end()

        automatic.select(MKMapItem.forCurrentLocation())
        automatic.preview([drifted])
        automatic.start()
        automatic.replan()
        automatic.preview([option([start, point(104, 140)], seconds: 150)])
        precondition(automatic.phase == .preview, "A new walk inherited the previous endpoint")
        automatic.end()

        // Each lookup ignores cancellation. The session must release its
        // waiter even before the provider replies, including across resume.
        let savedRoute = option([start, point(60, 0), end], seconds: 160)
        automatic.select(destination)
        automatic.preview([savedRoute])
        automatic.start()
        signals.removeAll()
        for revoke in [true, false] {
            feed(12, 0)
            automatic.toggleShortcut()
            automatic.locationManager(manager, didFailWithError: CLError(.locationUnknown))
            precondition(automatic.takingShortcut && automatic.status.contains("Shortcut") && automatic.location == nil)
            automatic.replan()
            precondition(automatic.replanning && !automatic.takingShortcut && automatic.location == nil)
            let findingStart = automatic.status
            automatic.locationManager(manager, didFailWithError: CLError(.locationUnknown))
            precondition(automatic.status == findingStart && automatic.waitingForStart)
            automatic.locationManager(manager, didUpdateLocations: [fix(30, 40)])
            let lookup = await replies.next()!
            if revoke {
                manager.accuracy = .reducedAccuracy
                automatic.locationManagerDidChangeAuthorization(manager)
            } else {
                automatic.leaveForeground(background: true)
            }
            precondition(automatic.phase == .paused && !manager.listening && automatic.needsLocationSettings == revoke)
            let pausedStatus = automatic.status
            automatic.cancelRequest() // A queued "Keep original route" after cancellation.
            precondition(automatic.phase == .paused && automatic.route?.id == savedRoute.id, "Late cancel ended walk")
            precondition(automatic.status == pausedStatus && automatic.location == nil && automatic.guidance.isEmpty)
            manager.accuracy = .fullAccuracy
            automatic.locationManagerDidChangeAuthorization(manager)
            precondition(!automatic.needsLocationSettings && !manager.listening)
            precondition((automatic.status != pausedStatus) == revoke)
            instant.addTimeInterval(1)
            automatic.start()
            lookup.resume(returning: [newRoute()])
            automatic.locationManager(manager, didUpdateLocations: [fix(30, 40, age: 1)])
            precondition(automatic.location == nil && automatic.remaining == nil && signals.isEmpty)
        }
        automatic.replan()
        automatic.locationManager(manager, didUpdateLocations: [fix(30, 40)])
        let canceledReplan = await replies.next()!
        automatic.cancelRequest()
        precondition(automatic.phase == .paused && automatic.route?.id == savedRoute.id)
        automatic.start()
        canceledReplan.resume(returning: [newRoute()])
        for cancel in [automatic.toggleShortcut, automatic.pause, automatic.end] {
            for _ in 0..<5 { feed(30, 40) }
            let task = automatic.rerouteTask!
            let lateAnswer = await replies.next()!
            cancel()
            precondition(automatic.rerouteTask == nil && task.isCancelled)
            if automatic.phase == .paused { automatic.start() }
            await task.value
            lateAnswer.resume(returning: [newRoute()])
            if automatic.takingShortcut {
                feed(60, 100)
                instant.addTimeInterval(6)
                automatic.locationManager(manager, didUpdateLocations: [fix(60, 102, age: 4)])
                precondition(automatic.takingShortcut && automatic.guidance.isEmpty)
                automatic.toggleShortcut()
            }
            precondition(automatic.route?.id == savedRoute.id || automatic.phase == .idle)
            precondition(automatic.guidance.isEmpty && signals.isEmpty)
        }
        precondition(!manager.listening && automatic.phase == .idle)

        // Drive deadlines explicitly, with no wall-clock wait or network.
        typealias Alarm = (deadline: ContinuousClock.Instant, trigger: AsyncStream<Void>.Continuation)
        let (alarms, schedule) = AsyncStream<Alarm>.makeStream()
        var timers = alarms.makeAsyncIterator()
        let timed = WalkSession(history: history, preferences: preferences, makeManager: { manager },
                                now: { instant }, waitUntil: { deadline in
            let (ticks, alarm) = AsyncStream<Void>.makeStream()
            schedule.yield((deadline, alarm))
            for await _ in ticks { break }
            try Task.checkCancellation()
        }, directions: { _, _ in
            await withCheckedContinuation { signal.yield($0) }
        })
        timed.select(destination)
        timed.searchForStart()
        timed.select(destination)
        let lookup = await replies.next()!
        let initialTimer = await timers.next()!
        initialTimer.trigger.finish()
        for await phase in timed.$phase.values where phase == .origin { break }
        precondition(timed.route == nil && timed.manualStart == nil && !manager.listening)
        lookup.resume(returning: [newRoute()])
        timed.preview([savedRoute])
        timed.start()
        timed.replan()
        timed.locationManager(manager, didUpdateLocations: [fix(0, 0)])
        let replan = await replies.next()!
        let replanTimer = await timers.next()!
        replanTimer.trigger.finish()
        for await phase in timed.$phase.values where phase == .paused { break }
        precondition(timed.route?.id == savedRoute.id && !manager.listening)
        replan.resume(returning: [newRoute()])

        timed.start()
        instant.addTimeInterval(5)
        timed.locationManager(manager, didUpdateLocations: [fix(12, 0, age: 4)])
        let gps = await timers.next()!
        precondition(!timed.guidance.isEmpty && gps.deadline <= ContinuousClock.now.advanced(by: .seconds(1)))
        instant.addTimeInterval(1)
        gps.trigger.finish()
        for await location in timed.$location.values where location == nil { break }
        precondition(timed.guidance.isEmpty && timed.remaining == nil && manager.listening)

        func deviate(_ seconds: Int) {
            for _ in 0..<seconds {
                instant.addTimeInterval(1)
                timed.locationManager(manager, didUpdateLocations: [fix(30, 40)])
            }
        }
        deviate(5)
        let hung = timed.rerouteTask!
        let ignored = await replies.next()!
        let first = await timers.next()!, second = await timers.next()!
        let network = first.deadline > second.deadline ? first : second
        deviate(25) // Accurate off-route updates keep GPS alive, not the lookup.
        network.trigger.finish()
        await hung.value
        precondition(timed.rerouteTask == nil && timed.route?.id == savedRoute.id && timed.pocketMode)
        deviate(19)
        precondition(timed.rerouteTask == nil)
        deviate(1)
        let retry = timed.rerouteTask!
        let latest = await replies.next()!
        ignored.resume(returning: [newRoute()])
        instant.addTimeInterval(6)
        latest.resume(returning: [newRoute()])
        await retry.value
        precondition(timed.location == nil && timed.guidance.isEmpty && timed.remaining == nil)
        precondition(timed.route?.id == savedRoute.id && timed.rerouteTask == nil && manager.listening)
        timed.end()
        print("Quiet Start, simulation, protected history, Pocket GPS, rerouting, deadlines and shortcut rejoin passed")
    }
}
