import MapKit

// Independent of the walk listener: never prompt or wait for a fix to search.
@MainActor
final class SearchLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager: CLLocationManager
    private var pending = false
    private var latest: CLLocation?
    var onFix: (() -> Void)?

    init(_ manager: CLLocationManager) {
        self.manager = manager
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    private var authorized: Bool {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: true
        default: false
        }
    }

    func reference(at now: Date, refresh: Bool) -> CLLocation? {
        guard authorized else { return nil }
        if let fix = [latest, manager.location].compactMap({ $0 })
            .filter({ $0.isFresh(at: now) && $0.horizontalAccuracy <= 200 })
            .max(by: { $0.timestamp < $1.timestamp }) { return fix }
        if refresh && !pending {
            pending = true
            manager.requestLocation()
        }
        return nil
    }

    func stop() {
        onFix = nil
        manager.delegate = nil
        if pending { manager.stopUpdatingLocation() }
        pending = false
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard pending else { return }
        pending = false
        guard authorized else { return }
        latest = locations.max { $0.timestamp < $1.timestamp }
        onFix?()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        pending = false
    }
}

enum PlaceSearch {
    static func prefersNearby(_ query: String) -> Bool {
        !query.contains(",") && !query.contains("，") && !query.localizedCaseInsensitiveContains(" in ")
    }

    static func region(for query: String, near reference: CLLocation?) -> MKCoordinateRegion? {
        // Never constrain a city-qualified search to the neighborhood.
        guard let reference, prefersNearby(query) else { return nil }
        return MKCoordinateRegion(center: reference.coordinate, latitudinalMeters: 16_000, longitudinalMeters: 16_000)
    }

    static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func ranked(_ items: [MKMapItem], query: String, near reference: CLLocation?) -> [MKMapItem] {
        let words = key(query).split { $0.isWhitespace || $0.isPunctuation }
        var matches: [(item: MKMapItem, name: String, point: CLLocation, score: Int, distance: Double)] = []
        for item in items {
            let name = key(item.name ?? item.placemark.title ?? "")
            guard !name.isEmpty, let point = item.placemark.location,
                  CLLocationCoordinate2DIsValid(point.coordinate),
                  !matches.contains(where: { $0.name == name && $0.point.distance(from: point) < 15 }) else { continue }
            let description = name + " " + key(item.placemark.title ?? "")
            let score = words.filter { description.contains($0) }.count
            matches.append((item, name, point, score, reference?.distance(from: point) ?? 0))
        }
        // Preserve Maps' relevance order for ties, including unlocated searches.
        guard region(for: query, near: reference) != nil else { return matches.map(\.item) }
        return matches.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.distance < $1.distance
        }.map(\.item)
    }
}

// These previews exist only in memory. The first cue is planned by the
// same Rust tracker that will provide live guidance if this route is chosen.
struct WalkingRoute: Identifiable {
    struct FirstCue {
        let cue: Cue
        let seconds: TimeInterval
    }

    let id = UUID()
    let polyline: MKPolyline
    let distance: Double
    let expectedTravelTime: TimeInterval
    let tracker: RouteTracker
    let firstCue: FirstCue?

    // Synthetic coordinates for a schematic only. Never submit these to Maps.
    static func practice() -> WalkingRoute? {
        let step = 60.0 / 111_195
        let points = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: step),
            CLLocationCoordinate2D(latitude: step, longitude: step),
            CLLocationCoordinate2D(latitude: step, longitude: 2 * step)
        ]
        return WalkingRoute(polyline: MKPolyline(coordinates: points, count: points.count),
                            distance: 180, expectedTravelTime: 180 / 1.4)
    }

    // Use an isolated tracker: listening must not advance the real walk.
    // Bound both virtual time and segment scans, including dense map geometry.
    @MainActor func openingSounds() async -> [WalkEvent] {
        guard let preview = WalkSimulation(polyline) else { return [] }
        let seconds = min(600, 1_000_000 / polyline.pointCount)
        var events: [WalkEvent] = []
        while preview.state == .playing, events.count < 6, preview.elapsed < Double(seconds) {
            guard !Task.isCancelled else { return [] }
            let slice = min(12.0, Double(seconds) - preview.elapsed)
            guard let progress = preview.advance(seconds: slice) else { break }
            if let cue = progress.cue {
                events.append(WalkEvent(cue: cue, offset: preview.elapsed))
            }
            await Task.yield()
        }
        return events
    }

    @MainActor static func directions(from start: MKMapItem, to destination: MKMapItem) async throws -> [WalkingRoute] {
        let request = MKDirections.Request()
        request.source = start
        request.destination = destination
        request.transportType = .walking
        request.requestsAlternateRoutes = true
        let response = try await MKDirections(request: request).calculate()
        return response.routes.filter { $0.transportType == .walking }.compactMap {
            WalkingRoute(polyline: $0.polyline, distance: $0.distance, expectedTravelTime: $0.expectedTravelTime)
        }
    }

    init?(polyline: MKPolyline, distance: Double, expectedTravelTime: TimeInterval) {
        guard distance.isFinite, distance > 0, expectedTravelTime.isFinite, expectedTravelTime > 0,
              let tracker = RouteTracker(polyline) else { return nil }
        self.polyline = polyline
        self.distance = distance
        self.expectedTravelTime = expectedTravelTime
        self.tracker = tracker
        let plan = tracker.forecast
        if let cue = Cue(rawValue: plan.sound), plan.length_meters > 0,
           (0...plan.length_meters).contains(plan.first_cue_meters) {
            let fraction = plan.first_cue_meters / plan.length_meters
            firstCue = FirstCue(cue: cue, seconds: expectedTravelTime * fraction)
        } else {
            firstCue = nil
        }
    }

    static func choices(_ routes: [WalkingRoute]) -> [WalkingRoute] {
        var result: [WalkingRoute] = []
        for route in routes.sorted(by: { $0.expectedTravelTime < $1.expectedTravelTime }) {
            guard !result.contains(where: { other in
                let count = route.polyline.pointCount
                guard other.polyline.pointCount == count else { return false }
                let a = route.polyline.points(), b = other.polyline.points()
                return (0..<count).allSatisfy { a[$0].x == b[$0].x && a[$0].y == b[$0].y }
            }) else { continue }
            result.append(route)
        }
        return result
    }

    // Break ties in favor of the fastest. Don't promise a quieter start when
    // the fastest route has no reliable forecast to compare against.
    static func quieterAlternative(in choices: [WalkingRoute]) -> UUID? {
        guard let fastest = choices.first?.firstCue else { return nil }
        var longest = fastest.seconds.rounded()
        var best: UUID?
        for route in choices.dropFirst() {
            if let first = route.firstCue, first.seconds.rounded() > longest {
                longest = first.seconds.rounded()
                best = route.id
            }
        }
        return best
    }
}
