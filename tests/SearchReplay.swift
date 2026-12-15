import MapKit

// No live Maps searches, location reads, permission prompts or directions.
private final class SyntheticManager: CLLocationManager {
    var permission: CLAuthorizationStatus = .notDetermined
    var cached: CLLocation?
    var requests = 0
    var stops = 0
    override var authorizationStatus: CLAuthorizationStatus { permission }
    override var location: CLLocation? {
        precondition(permission == .authorizedAlways)
        return cached
    }
    override func requestWhenInUseAuthorization() { fatalError("Search prompted for permission") }
    override func startUpdatingLocation() { fatalError("Search started tracking") }
    override func requestLocation() { requests += 1 }
    override func stopUpdatingLocation() { stops += 1 }
}

@main
struct SearchReplay {
    @MainActor static func main() async {
        let now = Date(timeIntervalSince1970: 1000)
        func fix(_ age: Double, accuracy: Double = 20) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: 1, timestamp: now.addingTimeInterval(-age))
        }
        let manager = SyntheticManager()
        let location = SearchLocation(manager)
        for permission in [CLAuthorizationStatus.notDetermined, .restricted, .denied] {
            manager.permission = permission
            precondition(location.reference(at: now, refresh: true) == nil)
        }
        precondition(manager.requests == 0)
        manager.permission = .authorizedAlways
        for stale in [fix(6), fix(-1), fix(1, accuracy: -1), fix(1, accuracy: 500), fix(1, accuracy: 9000)] {
            manager.cached = stale
            precondition(location.reference(at: now, refresh: true) == nil)
        }
        precondition(manager.requests == 1)
        location.locationManager(manager, didUpdateLocations: [fix(1), fix(8)])
        precondition(location.reference(at: now, refresh: false)?.timestamp == fix(1).timestamp)
        manager.permission = .denied
        precondition(location.reference(at: now, refresh: false) == nil)
        location.stop()

        func item(_ name: String, _ east: Double) -> MKMapItem {
            let point = CLLocationCoordinate2D(latitude: 0, longitude: east / 111_195)
            let place = MKMapItem(placemark: MKPlacemark(coordinate: point))
            place.name = name
            return place
        }
        let near = item("Café  Azul", 180), duplicate = item("CAFE AZUL", 184)
        let far = item("Café Azul", 50_000), other = item("Azul Auto", 10)
        let places = [far, other, near, duplicate]
        for query in ["cafe azul", "CAFÉ", "café az"] {
            let ranked = PlaceSearch.ranked(places, query: query, near: fix(1))
            precondition(ranked.count == 3 && ranked.first === near && ranked.last === other)
        }
        for query in ["Café Azul, Madrid", "cafe in Madrid", "東京都，渋谷"] {
            precondition(PlaceSearch.region(for: query, near: fix(1)) == nil)
            precondition(PlaceSearch.ranked(places, query: query, near: fix(1)).first === far)
        }
        precondition(PlaceSearch.ranked(places, query: "cafe", near: nil).first === far)
        for query in ["123 Oak St", "駅", "pharmacy", "پیرس", "São Paulo"] {
            precondition(PlaceSearch.region(for: query, near: fix(1)) != nil)
        }

        let history = WalkHistory(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var creations = 0
        let session = WalkSession(history: history, makeManager: {
            creations += 1
            return manager
        }, now: { now })
        var pending = [CheckedContinuation<[MKMapItem], Error>]()
        session.resolvePlaces = { _ in try await withCheckedThrowingContinuation { pending.append($0) } }
        func wait(_ predicate: () -> Bool) async {
            for _ in 0..<1000 {
                if predicate() { return }
                await Task.yield()
            }
            fatalError("Search did not settle")
        }
        session.suggest(" c ")
        session.suggest("ca")
        session.suggest("   ")
        precondition(session.phase == .idle && session.submittedQuery == nil && creations == 0)
        manager.permission = .authorizedAlways
        manager.cached = fix(1)
        session.search("hotel")
        await wait { pending.count == 1 }
        session.search("cafe")
        session.search("cafe")
        await wait { pending.count == 2 }
        pending[1].resume(returning: places)
        await wait { session.phase == .idle }
        pending[0].resume(returning: [other])
        await Task.yield()
        precondition(session.results.first === near && session.submittedQuery == "cafe")
        session.select(far)
        session.searchForStart()
        session.search("cafe")
        await wait { pending.count == 3 }
        pending[2].resume(returning: places)
        await wait { session.phase == .idle }
        precondition(creations == 1 && session.results.first === far)
        session.search("missing")
        await wait { pending.count == 4 }
        pending[3].resume(returning: [])
        await wait { session.phase == .idle }
        precondition(session.results.isEmpty && session.status.contains("No matches"))
        session.search("offline")
        await wait { pending.count == 5 }
        pending[4].resume(throwing: URLError(.notConnectedToInternet))
        await wait { session.phase == .idle }
        precondition(session.results.isEmpty && session.status.contains("Search failed"))
        session.suggest("station")
        session.cancelRequest()
        precondition(session.choosingStart && session.submittedQuery == nil && creations == 1)
        session.end()
        manager.cached = nil
        session.search("park")
        session.leaveScreen()
        precondition(session.phase == .idle && manager.stops == 1 && manager.requests == 2)
        let practice = WalkingRoute.practice()!
        let simulator = WalkSession(history: history, simulationOnly: true, makeManager: {
            fatalError("Simulation setup touched location services")
        }, directions: { start, end in
            precondition(start === near && end === far)
            return [practice]
        })
        simulator.resolvePlaces = { _ in places }
        simulator.search("cafe")
        await wait { simulator.phase == .idle }
        precondition(simulator.results.first === far && simulator.resultReference == nil)
        simulator.select(far)
        precondition(simulator.choosingStart)
        simulator.search("azul")
        await wait { simulator.phase == .idle }
        precondition(simulator.results.first === far && simulator.resultReference != nil)
        simulator.select(near)
        await wait { simulator.phase == .preview }
        simulator.start()
        precondition(simulator.phase == .preview && simulator.manualStart === near)
        simulator.simulate()
        precondition(simulator.isGuiding && simulator.route?.id == practice.id)
        simulator.end()
        print("Search replay passed: authorization, bias, ranking, duplicate, cancellation, manual start, error and stale response")
    }
}
