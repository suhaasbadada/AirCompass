import Combine
import CoreLocation
import MapKit

private extension WalkingRoute {
    var endpoint: MKMapPoint { polyline.points()[polyline.pointCount - 1] }
}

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
    @Published private(set) var takingShortcut = false
    @Published private(set) var practicing = false
    @Published private(set) var needsLocationSettings = false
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
    private let now: () -> Date
    private let waitUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    typealias Directions = @MainActor (MKMapItem, MKMapItem) async throws -> [WalkingRoute]
    private let directions: Directions
    private(set) var rerouteTask: Task<Void, Never>?
    private var offRouteSince: Date?
    private var retryAfter = Date.distantPast
    private var walkEndpoint: MKMapPoint?
    // Add progress from previous routes and subtract bypassed stretches.
    private var progressOffset = 0.0
    private var recorder: WalkRecorder?
    // Real time is monotonic. Rehearsals record the virtual walk, independent
    // of playback speed and time spent paused or off screen.
    private var clock: TimeInterval { simulation?.elapsed ?? ProcessInfo.processInfo.systemUptime }

    convenience init(history: WalkHistory, preferences: UserDefaults = .standard,
                     makeManager: @escaping () -> CLLocationManager = { CLLocationManager() },
                     now: @escaping () -> Date = Date.init,
                     directions: @escaping Directions = WalkingRoute.directions) {
        self.init(history: history, preferences: preferences, makeManager: makeManager, now: now,
                  waitUntil: { try await Task.sleep(until: $0, clock: .continuous) }, directions: directions)
    }

    init(history: WalkHistory, preferences: UserDefaults, makeManager: @escaping () -> CLLocationManager,
         now: @escaping () -> Date, waitUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void,
         directions: @escaping Directions) {
        self.history = history
        self.preferences = preferences
        self.makeManager = makeManager
        self.now = now
        self.waitUntil = waitUntil
        self.directions = directions
        super.init()
    }

    private var savesHistory: Bool {
        preferences.object(forKey: simulation == nil ? "saveWalks" : "saveRehearsals") as? Bool ?? true
    }

    private func beginRecording() {
        progressOffset = 0
        retryAfter = .distantPast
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

    struct Remaining {
        let meters: Double
        let seconds: TimeInterval
        let fractionComplete: Double
    }

    // Progress is a high-water mark, not a live position when walking back,
    // off-route or taking a shortcut. Hide estimates in all those states.
    private var matched = false
    var remaining: Remaining? {
        guard phase == .walking, matched, !takingShortcut, let route,
              location?.isFresh(at: now()) == true else { return nil }
        let fraction = min(1, route.tracker.progressMeters / route.tracker.forecast.length_meters)
        return Remaining(meters: route.distance * (1 - fraction),
                         seconds: route.expectedTravelTime * (1 - fraction), fractionComplete: fraction)
    }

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
    // Earliest usable sample for this guidance mode; nil when GPS is stopped.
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
        needsLocationSettings = false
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

    func toggleShortcut() {
        guard phase == .walking, let tracker else { return }
        cancelReroute()
        retryAfter = .distantPast
        tracker.breakContinuity()
        // A queued batch can still be fresh but belong to the previous mode.
        if listeningSince != nil { listeningSince = now() }
        matched = false
        takingShortcut.toggle()
        guidance = ""
        status = takingShortcut ? "Shortcut · Turn cues and rerouting are on hold until you rejoin ahead."
            : "Checking your position…"
    }

    func cancelRequest() {
        guard phase == .searching || phase == .routing else { return }
        if replanning {
            fail("New route canceled. Your original walk is paused.")
        } else {
            end()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if phase == .preview {
            refreshPreviewAccess()
            return
        }
        guard manager.authorizationStatus != .notDetermined else {
            // A reset during GPS or directions invalidates the request. An
            // initial permission prompt has neither a listener nor a fix yet.
            if phase == .walking, listeningSince != nil {
                pause()
            } else if phase == .routing, listeningSince != nil || location != nil {
                fail("Location access changed. Try again.")
            }
            return
        }
        if needsLocationSettings, manager.authorizationStatus != .denied, manager.authorizationStatus != .restricted,
           manager.accuracyAuthorization == .fullAccuracy {
            needsLocationSettings = false
            if phase == .paused { status = "Location access restored. Resume when ready." }
            if phase == .origin { status = "Location access restored. Try using your location again." }
        }
        checkPermission()
    }

    private func checkPermission() {
        guard manualStart == nil, phase == .routing || phase == .walking else { return }
        guard manager.authorizationStatus != .notDetermined else {
            needsLocationSettings = false
            status = "Allow location while using AirCompass to find your starting point."
            manager.requestWhenInUseAuthorization()
            return
        }
        guard manager.authorizationStatus != .denied, manager.authorizationStatus != .restricted,
              manager.accuracyAuthorization == .fullAccuracy else {
            locationDenied()
            return
        }
        needsLocationSettings = false
        guard listeningSince == nil else { return }
        if (phase == .routing && location == nil) || phase == .walking {
            status = phase == .walking ? "Waiting for GPS accuracy of ±\(DistanceUnits.current.format(10)) or better…" : "Finding a starting point…"
            listeningSince = now()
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
        let age = location.map { now().timeIntervalSince($0.timestamp) } ?? 0
        let seconds = phase == .routing ? 25 : max(0, CLLocation.freshnessWindow - age)
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        timeout = Task { [weak self, waitUntil] in
            guard !Task.isCancelled else { return }
            do { try await waitUntil(deadline) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if phase == .routing {
                fail("Couldn’t get an accurate starting point. Move into open sky and try again.")
            } else if phase == .walking {
                loseFix()
            }
        }
    }

    private func locationDenied() {
        needsLocationSettings = true
        let message = "Allow location while using AirCompass and turn on Precise Location. Then try again."
        if phase == .walking {
            pause()
            status = message
        } else {
            fail(message)
        }
    }

    private func loseFix() {
        // While routing we're still waiting for the first fix, under its own deadline.
        guard phase == .walking else { return }
        matched = false
        cancelReroute()
        tracker?.breakContinuity()
        guidance = ""
        location = nil
        status = takingShortcut ? "Shortcut · Waiting for fresh GPS to confirm you’ve rejoined ahead."
            : "Waiting for fresh GPS. Cues resume automatically when the route is clear."
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let listeningSince else { return }
        let time = now()
        // A callback can beat the watchdog when Pocket mode wakes up. Expire
        // the old match even if this batch contains only duplicate fixes.
        if phase == .walking, let location, !location.isFresh(at: time) { loseFix() }
        guard let fix = locations.lazy.filter({ $0.timestamp >= listeningSince && $0.isFresh(at: time) })
            .max(by: { $0.timestamp < $1.timestamp }) else { return }
        if phase == .routing, let destination {
            guard fix.horizontalAccuracy <= 30 else { return }
            stopListening()
            location = fix
            calculateRoute(from: Self.startItem(fix), to: destination)
        } else if phase == .walking, let tracker {
            let before = tracker.progressMeters
            let prior = locations.lazy.filter { $0.timestamp >= listeningSince && $0.timestamp < fix.timestamp }
                .max(by: { $0.timestamp < $1.timestamp })
            guard let progress = tracker.update(fix, at: time, shortcut: takingShortcut, prior: prior) else { return }
            location = fix
            armTimeout()
            if takingShortcut {
                guard tracker.progressMeters > before || progress.status == AIRCOMPASS_ROUTE_TRACKING else {
                    status = "Shortcut · Waiting for a clear match farther along the route."
                    return
                }
                progressOffset -= tracker.progressMeters - before
                takingShortcut = false
                apply(progress)
                if progress.status == AIRCOMPASS_ROUTE_TRACKING { status = "Back on route. Guidance resumed." }
                return
            }
            if progress.status != AIRCOMPASS_ROUTE_OFF_ROUTE { cancelReroute() }
            apply(progress)
            if progress.status == AIRCOMPASS_ROUTE_OFF_ROUTE { considerReroute(fix) }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard listeningSince != nil else { return }
        let code = (error as? CLError)?.code
        if code == .denied {
            locationDenied()
        } else if code == .locationUnknown || (phase == .walking && code == .network) {
            // Only an explicit failure invalidates queued samples. A late
            // watchdog can run just before a valid background batch arrives.
            if phase == .walking { listeningSince = now() }
            loseFix()
        } else {
            fail("Location unavailable. \(error.localizedDescription)")
        }
    }

    private static func startItem(_ fix: CLLocation) -> MKMapItem {
        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *) {
            return MKMapItem(location: fix, address: nil)
        }
        #endif
        return MKMapItem(placemark: MKPlacemark(coordinate: fix.coordinate))
    }

    private func calculateRoute(from start: MKMapItem, to destination: MKMapItem) {
        phase = .routing
        status = "Finding a walking route…"
        request = requestDirections(from: start, to: destination) { session, result in
            session.request = nil
            switch result {
            case .success(let walks): session.preview(walks)
            case .failure(let error): session.fail("Walking directions failed. \(error.localizedDescription)")
            }
        }
    }

    private typealias DirectionsResult = Result<[WalkingRoute], Error>

    // Race the lookup against a deadline without joining a provider that
    // ignores cancellation. Only the owning task can change session state.
    private func requestDirections(from start: MKMapItem, to destination: MKMapItem,
                                   complete: @escaping (WalkSession, DirectionsResult) -> Void) -> Task<Void, Never> {
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        return Task { [weak self, directions, waitUntil] in
            guard !Task.isCancelled else { return }
            let (results, sender) = AsyncStream<DirectionsResult>.makeStream()
            let lookup = Task {
                guard !Task.isCancelled else { return }
                do { sender.yield(.success(try await directions(start, destination))) }
                catch { sender.yield(.failure(error)) }
            }
            let timer = Task {
                do { try await waitUntil(deadline) } catch { return }
                sender.yield(.failure(URLError(.timedOut)))
            }
            defer {
                sender.finish()
                lookup.cancel()
                timer.cancel()
            }
            for await result in results {
                guard !Task.isCancelled, let self else { return }
                complete(self, ContinuousClock.now < deadline ? result : .failure(URLError(.timedOut)))
                return
            }
        }
    }

    private func cancelReroute() {
        offRouteSince = nil
        rerouteTask?.cancel()
        rerouteTask = nil
    }

    private func considerReroute(_ fix: CLLocation) {
        guard let destination else { return }
        // Rust already requires consecutive accurate, distant fixes. Let the
        // walker rejoin briefly before sending a new request to Apple Maps.
        if offRouteSince == nil { offRouteSince = fix.timestamp }
        guard rerouteTask == nil else {
            status = "Finding a new route…"
            return
        }
        guard fix.timestamp >= retryAfter else {
            status = "Still off route. Retrying automatically. Cues are silent."
            return
        }
        guard let since = offRouteSince, fix.timestamp.timeIntervalSince(since) >= 3 else { return }
        status = "Finding a new route…"
        rerouteTask = requestDirections(from: Self.startItem(fix), to: destination) { session, result in
            session.finishReroute((try? result.get()) ?? [])
        }
    }

    private func routeOptions(_ routes: [WalkingRoute]) -> [WalkingRoute] {
        let options = WalkingRoute.choices(routes)
        // Maps may snap the final segment differently. Measure every replacement
        // from the selected walk, so small shifts can't accumulate across replans.
        guard let walkEndpoint else { return options }
        return options.filter { $0.endpoint.distance(to: walkEndpoint) <= 30 }
    }

    private func finishReroute(_ routes: [WalkingRoute]) {
        rerouteTask = nil
        guard phase == .walking, let original = route else { return }
        let time = now()
        guard let latest = location, latest.isFresh(at: time) else { loseFix(); return }
        retryAfter = time.addingTimeInterval(20)
        for candidate in routeOptions(routes) {
            guard let match = candidate.tracker.update(latest, at: time),
                  match.status == AIRCOMPASS_ROUTE_TRACKING else { continue }
            progressOffset += original.tracker.progressMeters
            choices = [candidate]
            route = candidate
            offRouteSince = nil
            apply(match)
            status = "Route updated."
            return
        }
        status = "No reliable new route yet. Retrying automatically."
    }

    func preview(_ routes: [WalkingRoute]) {
        let options = routeOptions(routes)
        guard let fastest = options.first else {
            fail(replanning ? "No reliable route to your destination. Your original walk is paused."
                : "No supported walking routes. Try another destination.")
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
        refreshPreviewAccess()
    }

    // Live previews already used GPS for routing. Reading authorization here
    // neither starts another fix nor prompts during a rehearsal.
    private func refreshPreviewAccess() {
        guard manualStart == nil, destination != nil, !practicing else { return }
        let access = manager.authorizationStatus
        needsLocationSettings = access == .denied || access == .restricted ||
            (access != .notDetermined && manager.accuracyAuthorization != .fullAccuracy)
        if needsLocationSettings {
            status = "For live guidance, allow location while using AirCompass and turn on Precise Location. You can still simulate."
        } else if access == .notDetermined {
            status = "Start walk will ask for location access. Simulation needs no GPS."
        } else {
            status = "Location permission ready. Check your headphones before walking."
        }
    }

    func chooseRoute(_ id: UUID) {
        guard phase == .preview, let choice = choices.first(where: { $0.id == id }) else { return }
        route = choice
    }

    func start() {
        guard phase == .preview || phase == .paused, manualStart == nil, let route else { return }
        if walkEndpoint == nil { walkEndpoint = route.endpoint }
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
        cancelRequest()
    }

    func end() {
        practicing = false
        needsLocationSettings = false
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
        walkEndpoint = nil
        location = nil
        destination = nil
        results = []
        guidance = ""
        status = "Search for a destination to preview a walking route."
    }

    private func stopListening() {
        matched = false
        takingShortcut = false
        cancelReroute()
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
        walkEndpoint = nil
        guidance = ""
        phase = .origin
        status = message
    }

    func practice() {
        guard phase == .idle, destination == nil, let sample = WalkingRoute.practice() else { return }
        practicing = true
        results = []
        submittedQuery = nil
        preview([sample])
        simulate()
        if simulation == nil { end() }
    }

    private var startingSpeed: Int { practicing ? 5 : preferences.integer(forKey: "simulationSpeed") }

    func simulate() {
        guard phase == .preview, let route else { return }
        guard let replay = WalkSimulation(route.polyline) else {
            status = "This route cannot be simulated. Try another route."
            return
        }
        stopListening()
        location = nil
        needsLocationSettings = false
        simulation = replay
        replay.speed = startingSpeed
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
        simulation.speed = startingSpeed
        beginRecording()
        guidance = ""
        status = "Restarting simulation…"
    }

    func endSimulation() {
        guard simulation != nil else { return }
        if practicing { end(); return }
        finishRecording(completed: false)
        simulation = nil
        guidance = ""
        phase = .preview
        status = manualStart == nil ? "Simulation ended. Start a live walk or simulate again."
            : "Simulation ended. Choose a new destination to start a live walk."
        refreshPreviewAccess()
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
        matched = progress.status == AIRCOMPASS_ROUTE_TRACKING
        recorder?.observe(progressMeters: simulation?.progressMeters ?? (progressOffset + (tracker?.progressMeters ?? 0)),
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
            status = simulation == nil ? "Off route. Checking your position before rerouting…"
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
