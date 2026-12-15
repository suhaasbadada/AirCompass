import Combine
import CoreLocation
import MapKit

enum DistanceUnits: String {
    case metric, imperial

    static var current: Self {
        UserDefaults.standard.string(forKey: "distanceUnits").flatMap(Self.init(rawValue:)) ?? .metric
    }

    func format(_ meters: Double, accuracy: Bool = false) -> String {
        let large = meters / (self == .metric ? 1000 : 1609.344)
        if large >= 1 && !accuracy {
            return large.formatted(.number.precision(.fractionLength(0...2))) + (self == .metric ? " km" : " mi")
        }
        let small = self == .metric ? meters : meters / 0.3048
        return small.rounded(accuracy ? .up : .toNearestOrAwayFromZero).formatted() + (self == .metric ? " m" : " ft")
    }
}

@MainActor
final class WalkSession: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    enum Phase { case idle, searching, origin, routing, preview, walking, paused, arrived, simulation }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var results: [MKMapItem] = []
    @Published private(set) var submittedQuery: String?
    @Published private(set) var destination: MKMapItem?
    @Published private(set) var manualStart: MKMapItem?
    @Published private(set) var simulation: WalkSimulation?
    @Published private(set) var choices: [WalkingRoute] = []
    @Published private(set) var route: WalkingRoute?
    @Published private(set) var location: CLLocation?
    @Published private(set) var status = "Search for a destination to preview a walking route."
    @Published private(set) var guidance = ""
    @Published private(set) var guidanceSymbol = "figure.walk"
    let cues = PassthroughSubject<Cue, Never>()

    private let history: WalkHistory
    private let preferences: UserDefaults
    private let makeManager: () -> CLLocationManager
    private var recorder: WalkRecorder?
    // Real time is monotonic. Rehearsals record the virtual walk, independent
    // of playback speed and time spent paused or off screen.
    private var clock: TimeInterval { simulation?.elapsed ?? ProcessInfo.processInfo.systemUptime }

    init(history: WalkHistory, preferences: UserDefaults = .standard,
         makeManager: @escaping () -> CLLocationManager = { CLLocationManager() }) {
        self.history = history
        self.preferences = preferences
        self.makeManager = makeManager
        super.init()
    }

    private var savesHistory: Bool {
        preferences.object(forKey: simulation == nil ? "saveWalks" : "saveRehearsals") as? Bool ?? true
    }

    private func beginRecording() {
        guard savesHistory else { return }
        recorder = WalkRecorder(simulated: simulation != nil, startedAt: Date(), now: clock)
    }

    private func finishRecording(completed: Bool) {
        guard let recorder else { return }
        self.recorder = nil
        if savesHistory, let record = recorder.finish(completed: completed, at: clock) {
            history.add(record)
        }
    }

    var isGuiding: Bool { phase == .walking || simulation?.state == .playing }
    var pocketMode: Bool { phase == .walking && preferences.bool(forKey: "pocketMode") }

    func leaveForeground(background: Bool) {
        guard !pocketMode else { return }
        if background { leaveScreen() } else { pause() }
    }
    var choosingStart: Bool { destination != nil && (phase == .idle || phase == .searching) }
    var waitingForStart: Bool { phase == .routing && manualStart == nil && location == nil }
    var replanning: Bool { phase == .routing && route != nil }

    // Searching for both endpoints and simulating require no location manager.
    private lazy var manager: CLLocationManager = {
        let manager = makeManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.activityType = .fitness
        return manager
    }()
    private var tracker: RouteTracker? { route?.tracker }
    private var request: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var listeningSince: Date?

    func search(_ query: String) {
        guard phase == .idle, !query.isEmpty else { return }
        phase = .searching
        submittedQuery = query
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
                status = results.isEmpty ? "No matches. Try another address."
                    : choosingStart ? "Choose a starting point." : "Choose a destination."
            } catch {
                guard let self, !Task.isCancelled else { return }
                phase = .idle
                status = "Search failed. \(error.localizedDescription)"
            }
        }
    }

    func select(_ item: MKMapItem) {
        guard phase == .idle else { return }
        submittedQuery = nil
        results = []
        if let destination {
            manualStart = item
            calculateRoute(from: item, to: destination)
            return
        }
        destination = item
        phase = .origin
        status = "Use your location to walk, or search for a start to simulate without GPS."
    }

    func searchForStart() {
        guard phase == .origin || (waitingForStart && !replanning) else { return }
        stopListening()
        phase = .idle
        status = "Search for a starting point for the simulation."
    }

    func useLocation() {
        guard phase == .origin else { return }
        phase = .routing
        checkPermission()
    }

    func replan() {
        guard phase == .walking || phase == .paused, destination != nil else { return }
        pause()
        // Retain the paused route and recorder until a replacement is available.
        phase = .routing
        checkPermission()
    }

    func cancelRequest() {
        if replanning {
            fail("New route canceled. Your original walk is paused.")
        } else {
            end()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus != .notDetermined { checkPermission() }
    }

    private func checkPermission() {
        guard manualStart == nil, phase == .routing || phase == .walking else { return }
        guard manager.authorizationStatus != .notDetermined else {
            status = "Allow location while using AirCompass to find your starting point."
            manager.requestWhenInUseAuthorization()
            return
        }
        guard manager.authorizationStatus != .denied, manager.authorizationStatus != .restricted,
              manager.accuracyAuthorization == .fullAccuracy else {
            fail("Enable While Using the App and Precise Location in Settings, or search for a simulation start.")
            return
        }
        if (phase == .routing && location == nil) || phase == .walking {
            status = phase == .walking ? "Waiting for GPS accuracy of ±\(DistanceUnits.current.format(10)) or better…" : "Finding a starting point…"
            listeningSince = Date()
            #if os(iOS)
            manager.showsBackgroundLocationIndicator = pocketMode
            manager.allowsBackgroundLocationUpdates = pocketMode
            manager.pausesLocationUpdatesAutomatically = !pocketMode
            #endif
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
            calculateRoute(from: MKMapItem(placemark: MKPlacemark(coordinate: fix.coordinate)), to: destination)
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

    private func calculateRoute(from start: MKMapItem, to destination: MKMapItem) {
        phase = .routing
        status = "Finding a walking route…"
        let directions = MKDirections.Request()
        directions.source = start
        directions.destination = destination
        directions.transportType = .walking
        directions.requestsAlternateRoutes = true
        request = Task { [weak self] in
            do {
                let response = try await MKDirections(request: directions).calculate()
                guard let self, !Task.isCancelled else { return }
                let walks = response.routes.filter { $0.transportType == .walking }
                guard !walks.isEmpty else {
                    fail("No walking route found. Try another destination.")
                    return
                }
                preview(walks.compactMap {
                    WalkingRoute(polyline: $0.polyline, distance: $0.distance, expectedTravelTime: $0.expectedTravelTime)
                })
            } catch {
                if !Task.isCancelled { self?.fail("Walking directions failed. \(error.localizedDescription)") }
            }
        }
    }

    func preview(_ routes: [WalkingRoute]) {
        let options = WalkingRoute.choices(routes)
        guard let fastest = options.first else {
            fail("No supported walking routes. Try another destination.")
            return
        }
        if replanning {
            stopListening()
            finishRecording(completed: false)
        }
        choices = options
        route = fastest
        phase = .preview
        status = manualStart == nil ? "Check the route and headphones. Simulate indoors or start a live walk."
            : "Simulation only · Starting at \(manualStart?.name ?? "the chosen place"). No GPS needed."
    }

    func chooseRoute(_ id: UUID) {
        guard phase == .preview, let choice = choices.first(where: { $0.id == id }) else { return }
        route = choice
    }

    func start() {
        guard phase == .preview || phase == .paused, manualStart == nil, tracker != nil else { return }
        if phase == .preview { beginRecording() } else { recorder?.resume(at: clock) }
        phase = .walking
        location = nil
        checkPermission()
    }

    func pause() {
        if isGuiding { recorder?.pause(at: clock) }
        if let simulation, simulation.state == .playing {
            simulation.pause()
            status = "Simulation paused."
            return
        }
        guard phase == .walking else { return }
        stopListening()
        phase = .paused
        guidance = ""
        location = nil
        status = "Location updates and cues paused."
    }

    func leaveScreen() {
        pause()
        if phase == .searching || phase == .routing { cancelRequest() }
    }

    func end() {
        finishRecording(completed: false)
        submittedQuery = nil
        request?.cancel()
        request = nil
        stopListening()
        phase = .idle
        choices = []
        simulation = nil
        manualStart = nil
        route = nil
        location = nil
        destination = nil
        results = []
        guidance = ""
        status = "Search for a destination to preview a walking route."
    }

    private func stopListening() {
        tracker?.breakContinuity()
        if listeningSince != nil {
            listeningSince = nil
            manager.stopUpdatingLocation()
            #if os(iOS)
            manager.allowsBackgroundLocationUpdates = false
            manager.showsBackgroundLocationIndicator = false
            #endif
        }
        timeout?.cancel()
        timeout = nil
    }

    private func fail(_ message: String) {
        stopListening()
        request?.cancel()
        if replanning {
            location = nil
            phase = .paused
            status = message
            return
        }
        finishRecording(completed: false)
        manualStart = nil
        choices = []
        location = nil
        route = nil
        guidance = ""
        phase = .origin
        status = message
    }

    func simulate() {
        guard phase == .preview, let route else { return }
        guard let replay = WalkSimulation(route.polyline) else {
            status = "This route cannot be simulated. Try another route."
            return
        }
        stopListening()
        location = nil
        simulation = replay
        replay.speed = preferences.integer(forKey: "simulationSpeed")
        beginRecording()
        phase = .simulation
        status = "Following a virtual walker. No live GPS."
    }

    func resumeSimulation() {
        guard let simulation, simulation.state == .paused else { return }
        simulation.play()
        recorder?.resume(at: clock)
        status = "Resuming simulation…"
    }

    func setSpeed(_ speed: Int) {
        objectWillChange.send()
        simulation?.speed = speed
    }

    func backtrack() {
        objectWillChange.send()
        simulation?.backtrack()
    }

    func restartSimulation() {
        guard let simulation else { return }
        finishRecording(completed: false)
        simulation.restart()
        simulation.speed = preferences.integer(forKey: "simulationSpeed")
        beginRecording()
        guidance = ""
        status = "Restarting simulation…"
    }

    func endSimulation() {
        guard simulation != nil else { return }
        finishRecording(completed: false)
        simulation = nil
        guidance = ""
        phase = .preview
        status = manualStart == nil ? "Simulation ended. Start a live walk or simulate again."
            : "Simulation ended. Choose a new destination to start a live walk."
    }

    func advanceSimulation(seconds: Double) {
        guard let simulation, simulation.state == .playing else { return }
        if let progress = simulation.advance(seconds: seconds) { apply(progress) }
        if simulation.state == .unsupported {
            finishRecording(completed: false)
            guidance = ""
            status = "Simulation stopped. The route endpoint could not be confirmed."
        }
    }

    private func apply(_ progress: AirCompassProgress) {
        recorder?.observe(progressMeters: simulation?.progressMeters ?? tracker?.progressMeters ?? 0,
                          cue: progress.cue, at: clock)
        guidance = ""
        switch progress.status {
        case AIRCOMPASS_ROUTE_ARRIVED:
            finishRecording(completed: true)
            if simulation == nil {
                stopListening()
                phase = .arrived
            }
            guidance = Cue.arrival.name
            guidanceSymbol = Cue.arrival.symbol
            status = simulation == nil ? "Near the end of the route. Check your destination." : "Simulated arrival."
        case AIRCOMPASS_ROUTE_WRONG_WAY:
            guidance = Cue.wrongWay.name
            guidanceSymbol = Cue.wrongWay.symbol
            status = "Moving back along the route. Check the map before changing direction."
        case AIRCOMPASS_ROUTE_AMBIGUOUS:
            status = "Two parts of the route are too close to tell apart. Check the map. Cues are silent."
        case AIRCOMPASS_ROUTE_OFF_ROUTE:
            status = simulation == nil ? "Off route. Return to the line or find a new route from here. Cues are silent."
                : "Off route. Cues are silent."
        case AIRCOMPASS_ROUTE_TRACKING:
            status = "Following the walking route."
            let distance = DistanceUnits.current.format(Double(progress.distance_meters))
            switch progress.side {
            case AIRCOMPASS_SIDE_U_TURN:
                guidance = "U-turn in \(distance)"
                guidanceSymbol = Cue.uTurn.symbol
            case AIRCOMPASS_SIDE_LEFT, AIRCOMPASS_SIDE_RIGHT:
                let left = progress.side == AIRCOMPASS_SIDE_LEFT
                guidance = "\(left ? "Left" : "Right") in \(distance)"
                guidanceSymbol = left ? Cue.leftAhead.symbol : Cue.rightAhead.symbol
            default:
                guidanceSymbol = "figure.walk"
                guidance = "\(distance) to the end"
            }
        default:
            if let location, location.horizontalAccuracy > 10 {
                let units = DistanceUnits.current
                let accuracy = units.format(location.horizontalAccuracy, accuracy: true)
                status = "GPS is ±\(accuracy). Cues need ±\(units.format(10)) or better. Try open sky."
            } else {
                status = "Route match uncertain even with good accuracy. Check the map. Cues are silent."
            }
        }
        if let cue = progress.cue { cues.send(cue) }
    }
}
