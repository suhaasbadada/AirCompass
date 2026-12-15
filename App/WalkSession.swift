import Combine
import CoreLocation
import MapKit

@MainActor
final class WalkSession: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    enum Phase { case idle, searching, routing, preview, walking, paused, arrived }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var results: [MKMapItem] = []
    @Published private(set) var destination: MKMapItem?
    @Published private(set) var route: MKRoute?
    @Published private(set) var location: CLLocation?
    @Published private(set) var status = "Search for a destination to preview a walking route."
    @Published private(set) var guidance = ""
    @Published private(set) var guidanceSymbol = "figure.walk"
    let cues = PassthroughSubject<Cue, Never>()

    private let manager = CLLocationManager()
    private var tracker: RouteTracker?
    private var request: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var listeningSince: Date?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.activityType = .fitness
    }

    func search(_ query: String) {
        guard phase == .idle, !query.isEmpty else { return }
        phase = .searching
        results = []
        status = "Searching Apple Maps…"
        let search = MKLocalSearch.Request()
        search.naturalLanguageQuery = query
        request = Task { [weak self] in
            do {
                let response = try await MKLocalSearch(request: search).start()
                guard let self, !Task.isCancelled else { return }
                results = response.mapItems
                phase = .idle
                status = results.isEmpty ? "No matches. Try another address." : "Choose a destination."
            } catch {
                if !Task.isCancelled { self?.fail("Search failed. \(error.localizedDescription)") }
            }
        }
    }

    func select(_ item: MKMapItem) {
        guard phase == .idle else { return }
        destination = item
        phase = .routing
        if manager.authorizationStatus == .notDetermined {
            status = "Allow location while using AirCompass to find your starting point."
            manager.requestWhenInUseAuthorization()
        } else {
            checkPermission()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus != .notDetermined { checkPermission() }
    }

    private func checkPermission() {
        guard phase != .idle, phase != .searching else { return }
        guard manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways,
              manager.accuracyAuthorization == .fullAccuracy else {
            fail("Enable While Using the App and Precise Location in Settings, then select a destination.")
            return
        }
        if (phase == .routing && location == nil) || phase == .walking {
            status = "Waiting for a precise location…"
            listeningSince = Date()
            manager.startUpdatingLocation()
            armTimeout()
        }
    }

    private func armTimeout() {
        timeout?.cancel()
        let seconds = phase == .routing ? 25 : 10
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if phase == .routing {
                fail("Couldn’t get an accurate starting point. Move into open sky and try again.")
            } else if phase == .walking {
                guidance = ""
                location = nil
                status = "Location is stale. Cues are silent until GPS recovers."
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let listeningSince, let fix = locations.last, fix.timestamp >= listeningSince else { return }
        if phase == .routing, let destination {
            guard fix.isFresh(), fix.horizontalAccuracy <= 30 else { return }
            stopListening()
            location = fix
            calculateRoute(from: fix, to: destination)
        } else if phase == .walking, let progress = tracker?.update(fix) {
            location = fix
            armTimeout()
            apply(progress)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard listeningSince != nil else { return }
        if (error as? CLError)?.code == .locationUnknown {
            tracker?.breakContinuity()
            guidance = ""
            status = "Waiting for GPS. Cues are silent."
        } else {
            fail("Location unavailable. \(error.localizedDescription)")
        }
    }

    private func calculateRoute(from start: CLLocation, to destination: MKMapItem) {
        status = "Finding a walking route…"
        let directions = MKDirections.Request()
        directions.source = MKMapItem(placemark: MKPlacemark(coordinate: start.coordinate))
        directions.destination = destination
        directions.transportType = .walking
        request = Task { [weak self] in
            do {
                let response = try await MKDirections(request: directions).calculate()
                guard let self, !Task.isCancelled else { return }
                guard let walk = response.routes.first, walk.transportType == .walking else {
                    fail("No walking route found. Try another destination.")
                    return
                }
                guard let tracker = RouteTracker(walk.polyline) else {
                    fail("This route’s shape or length isn’t supported. Try another destination.")
                    return
                }
                self.tracker = tracker
                route = walk
                phase = .preview
                status = "Check the route and your headphones. Keep this screen open during your walk."
            } catch {
                if !Task.isCancelled { self?.fail("Walking directions failed. \(error.localizedDescription)") }
            }
        }
    }

    func start() {
        guard phase == .preview || phase == .paused, tracker != nil else { return }
        phase = .walking
        location = nil
        checkPermission()
    }

    func pause() {
        guard phase == .walking else { return }
        stopListening()
        phase = .paused
        guidance = ""
        location = nil
        status = "Location updates and cues paused."
    }

    func leaveScreen() {
        if phase == .walking { pause() }
        if phase == .searching || phase == .routing { end() }
    }

    func end() {
        request?.cancel()
        request = nil
        stopListening()
        phase = .idle
        tracker = nil
        route = nil
        location = nil
        destination = nil
        results = []
        guidance = ""
        status = "Search for a destination to preview a walking route."
    }

    private func stopListening() {
        tracker?.breakContinuity()
        listeningSince = nil
        manager.stopUpdatingLocation()
        timeout?.cancel()
        timeout = nil
    }

    private func fail(_ message: String) {
        let choices = results
        end()
        results = choices
        status = message
    }

    private func apply(_ progress: AirCompassProgress) {
        guidance = ""
        switch progress.status {
        case AIRCOMPASS_ROUTE_ARRIVED:
            stopListening()
            phase = .arrived
            guidance = Cue.arrival.name
            guidanceSymbol = Cue.arrival.symbol
            status = "Near the end of the route. Check your destination."
        case AIRCOMPASS_ROUTE_WRONG_WAY:
            guidance = Cue.wrongWay.name
            guidanceSymbol = Cue.wrongWay.symbol
            status = "Moving back along the route. Check the map before changing direction."
        case AIRCOMPASS_ROUTE_AMBIGUOUS:
            status = "Route sections overlap here. Check the map. Cues are silent."
        case AIRCOMPASS_ROUTE_OFF_ROUTE:
            status = "Off route. Return to the line or end this walk to plan another. Cues are silent."
        case AIRCOMPASS_ROUTE_TRACKING:
            status = "Following the walking route."
            let meters = Int(progress.distance_meters.rounded())
            switch progress.side {
            case AIRCOMPASS_SIDE_U_TURN:
                guidance = "U-turn in \(meters) m"
                guidanceSymbol = Cue.uTurn.symbol
            case AIRCOMPASS_SIDE_LEFT, AIRCOMPASS_SIDE_RIGHT:
                let left = progress.side == AIRCOMPASS_SIDE_LEFT
                guidance = "\(left ? "Left" : "Right") in \(meters) m"
                guidanceSymbol = left ? Cue.leftAhead.symbol : Cue.rightAhead.symbol
            default:
                guidanceSymbol = "figure.walk"
                guidance = "\(meters) m to the end"
            }
        default:
            status = "Position uncertain. Cues are silent until tracking improves."
        }
        if let cue = progress.cue { cues.send(cue) }
    }
}
