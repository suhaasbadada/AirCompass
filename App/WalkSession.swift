import Combine
import CoreLocation
import MapKit

extension WalkSession: @preconcurrency MKLocalSearchCompleterDelegate {
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard completer === self.completer else { return }
        var seen = Set<String>()
        suggestions = completer.results.filter {
            let name = PlaceSearch.key($0.title)
            return !name.isEmpty && seen.insert(name + "\n" + PlaceSearch.key($0.subtitle)).inserted
        }
        phase = .idle
        status = suggestions.isEmpty ? "No suggestions. Try adding a city or press Search."
            : choosingStart ? "Choose a starting point." : "Choose a destination."
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        guard completer === self.completer else { return }
        phase = .idle
        if suggestions.isEmpty { status = "Suggestions unavailable. Press Search to try again." }
    }
}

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
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    private(set) var resultReference: CLLocation?
    private var searchLocation: SearchLocation?
    private var completer: MKLocalSearchCompleter?
    private var localSearch: MKLocalSearch?
    var resolvePlaces: @MainActor (MKLocalSearch) async throws -> [MKMapItem] = { try await $0.start().mapItems }
    private var searchTask: Task<Void, Never>?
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
    let simulationOnly: Bool
    private let preferences: UserDefaults
    private let makeManager: () -> CLLocationManager
    private let now: () -> Date
    private let waitUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    typealias Directions = @MainActor (MKMapItem, MKMapItem) async throws -> [WalkingRoute]
    private let directions: Directions
    private(set) var rerouteTask: Task<Void, Never>?
    private var offRouteStart: CLLocation?
    private var retracing = false
    private var warnedOnDeparture = false
    private var lastMatchedFix: CLLocation?
    private var retryAfter = Date.distantPast
    private var walkEndpoint: MKMapPoint?
    // Add progress from previous routes and subtract bypassed stretches.
    private var progressOffset = 0.0
    private var recorder: WalkRecorder?
    // Real time is monotonic. Rehearsals record the virtual walk, independent
    // of playback speed and time spent paused or off screen.
    private var clock: TimeInterval { simulation?.elapsed ?? ProcessInfo.processInfo.systemUptime }

    convenience init(history: WalkHistory, simulationOnly: Bool = false, preferences: UserDefaults = .standard,
                     makeManager: @escaping () -> CLLocationManager = { CLLocationManager() },
                     now: @escaping () -> Date = Date.init,
                     directions: @escaping Directions = WalkingRoute.directions) {
        self.init(history: history, simulationOnly: simulationOnly, preferences: preferences, makeManager: makeManager, now: now,
                  waitUntil: { try await Task.sleep(until: $0, clock: .continuous) }, directions: directions)
    }

    init(history: WalkHistory, simulationOnly: Bool = false, preferences: UserDefaults, makeManager: @escaping () -> CLLocationManager,
         now: @escaping () -> Date, waitUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void,
         directions: @escaping Directions) {
        self.history = history
        self.simulationOnly = simulationOnly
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
        warnedOnDeparture = false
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
    // Always plot the raw fix and its accuracy. Don't swing the camera or
    // show a course on a single jump or an unresolved parallel-leg match.
    var canFollowFix: Bool {
        guard phase == .walking, let location, location.isFresh(at: now()),
              location.horizontalAccuracy <= 10 else { return false }
        return matched || takingShortcut || (offRouteStart != nil && !location.isStationary)
    }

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

    // Search never starts the live walk listener.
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

    private func cancelSearchWork() {
        searchTask?.cancel()
        searchTask = nil
        localSearch?.cancel()
        localSearch = nil
        completer?.delegate = nil
        completer?.cancel()
        completer = nil
        searchLocation?.onFix = nil
    }

    private func resetSearch() {
        cancelSearchWork()
        searchLocation?.stop()
        searchLocation = nil
        resultReference = nil
        submittedQuery = nil
        suggestions = []
        results = []
    }

    func clearSearch() {
        guard phase == .idle || phase == .searching else { return }
        resetSearch()
        phase = .idle
        status = choosingStart ? "Search for a starting point for the simulation."
            : "Search for a destination to preview a walking route."
    }

    private func searchReference(refresh: Bool) -> CLLocation? {
        if let destination { return destination.placemark.location }
        guard !simulationOnly else { return nil }
        if refresh && searchLocation == nil { searchLocation = SearchLocation(makeManager()) }
        return searchLocation?.reference(at: now(), refresh: refresh)
    }

    func suggest(_ text: String) {
        guard phase == .idle || phase == .searching else { return }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { clearSearch(); return }
        guard query != submittedQuery else { return }
        cancelSearchWork()
        results = []
        suggestions = []
        resultReference = nil
        submittedQuery = query
        phase = .searching
        status = "Searching Apple Maps…"
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            let nearby = PlaceSearch.prefersNearby(query)
            let reference = nearby ? searchReference(refresh: true) : nil
            showSuggestions(query, near: reference)
            if nearby && reference == nil {
                searchLocation?.onFix = { [weak self] in
                    guard let self, submittedQuery == query, let fix = searchReference(refresh: false) else { return }
                    showSuggestions(query, near: fix)
                }
            }
        }
    }

    private func showSuggestions(_ query: String, near reference: CLLocation?) {
        completer?.delegate = nil
        completer?.cancel()
        // Each generation gets its own sender so an older callback (even
        // for the same text after backspacing) can't replace newer results.
        let source = MKLocalSearchCompleter()
        completer = source
        source.delegate = self
        source.resultTypes = [.pointOfInterest, .address]
        if let region = PlaceSearch.region(for: query, near: reference) { source.region = region }
        source.queryFragment = query
    }

    func search(_ text: String, completion: MKLocalSearchCompletion? = nil) {
        guard phase == .idle || phase == .searching else { return }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { clearSearch(); return }
        if let completion {
            guard submittedQuery == query, suggestions.contains(where: { $0 === completion }) else { return }
        } else if localSearch != nil && submittedQuery == query { return }
        cancelSearchWork()
        submittedQuery = query
        results = []
        suggestions = []
        resultReference = nil
        phase = .searching
        status = "Searching Apple Maps…"
        let request = completion.map { MKLocalSearch.Request(completion: $0) } ?? MKLocalSearch.Request()
        if completion == nil {
            request.naturalLanguageQuery = query
            if PlaceSearch.prefersNearby(query) {
                let reference = searchReference(refresh: true)
                if let region = PlaceSearch.region(for: query, near: reference) {
                    request.region = region
                } else {
                    // A fast submit may beat the first authorized fix. Replace
                    // only this unlocated request, never a subsequent choice.
                    searchLocation?.onFix = { [weak self] in
                        guard let self, submittedQuery == query, searchReference(refresh: false) != nil else { return }
                        cancelSearchWork()
                        self.search(query)
                    }
                }
            }
        }
        request.resultTypes = [.pointOfInterest, .address]
        let search = MKLocalSearch(request: request)
        localSearch = search
        searchTask = Task { [weak self, resolvePlaces] in
            do {
                guard !Task.isCancelled else { return }
                let items = try await resolvePlaces(search)
                guard let self, !Task.isCancelled, localSearch === search else { return }
                localSearch = nil
                resultReference = searchReference(refresh: false)
                results = PlaceSearch.ranked(items, query: query, near: resultReference)
                phase = .idle
                if completion != nil, results.count == 1 { select(results[0]); return }
                status = results.isEmpty ? "No matches. Try a place name, street or city."
                    : choosingStart ? "Choose a starting point." : "Choose a destination."
            } catch {
                guard let self, !Task.isCancelled, localSearch === search else { return }
                localSearch = nil
                phase = .idle
                status = (error as? MKError)?.code == .placemarkNotFound
                    ? "No matches. Try a place name, street or city." : "Search failed. \(error.localizedDescription)"
            }
        }
    }

    func select(_ item: MKMapItem) {
        guard phase == .idle else { return }
        resetSearch()
        if let destination {
            manualStart = item
            calculateRoute(from: item, to: destination)
            return
        }
        destination = item
        phase = .origin
        if simulationOnly { searchForStart() }
        else { status = "Preview a walking route from your location." }
    }

    func searchForStart() {
        guard phase == .origin || (waitingForStart && !replanning) else { return }
        needsLocationSettings = false
        stopListening()
        phase = .idle
        status = "Search for a starting point for the simulation."
    }

    func useLocation() {
        guard !simulationOnly, phase == .origin else { return }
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
        lastMatchedFix = nil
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
        if phase == .searching { clearSearch(); return }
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
            status = phase == .walking ? "Finding your position…" : "Finding a starting point…"
            listeningSince = now()
            #if os(iOS)
            manager.desiredAccuracy = phase == .walking ? kCLLocationAccuracyBestForNavigation : kCLLocationAccuracyBest
            manager.distanceFilter = kCLDistanceFilterNone
            manager.showsBackgroundLocationIndicator = pocketMode
            manager.allowsBackgroundLocationUpdates = pocketMode
            // The freshness watchdog needs updates even at a long stop.
            manager.pausesLocationUpdatesAutomatically = phase != .walking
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
        lastMatchedFix = nil
        cancelReroute()
        tracker?.breakContinuity()
        guidance = ""
        location = nil
        status = takingShortcut ? "Shortcut · Waiting for fresh GPS to confirm you’ve rejoined ahead."
            : "Waiting for GPS…"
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
            // A poor reading inside a delivered batch must break consecutive
            // jump, off-route, shortcut and arrival evidence too. Never replay
            // an older good reading as a maneuver.
            let last = location?.timestamp ?? .distantPast
            if let poor = locations.lazy.filter({
                $0.timestamp >= listeningSince && $0.timestamp > last && $0.timestamp < fix.timestamp &&
                    ($0.horizontalAccuracy > 10 || !$0.isFresh(at: time))
            }).max(by: { $0.timestamp < $1.timestamp }) {
                cancelReroute()
                _ = tracker.update(poor, at: time, shortcut: takingShortcut)
            }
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
            let backwards = progress.status == AIRCOMPASS_ROUTE_WRONG_WAY
            let departing = backwards || progress.status == AIRCOMPASS_ROUTE_OFF_ROUTE
            if !departing || backwards != retracing { cancelReroute() }
            apply(progress)
            if departing { considerReroute(fix, backwards: backwards) }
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
        offRouteStart = nil
        retracing = false
        rerouteTask?.cancel()
        rerouteTask = nil
    }

    private func considerReroute(_ fix: CLLocation, backwards: Bool) {
        guard let destination else { return }
        // Rust already requires consecutive accurate, distant fixes. Let the
        // walker rejoin briefly before sending a new request to Apple Maps.
        if offRouteStart == nil { offRouteStart = fix }
        retracing = backwards
        // A wrong-way sound is a single warning, not a standing order to
        // turn around. Keep listening for a recovery or a continued detour.
        if backwards { guidance = "" }
        guard rerouteTask == nil else {
            status = "Finding a new route…"
            return
        }
        guard fix.timestamp >= retryAfter else {
            status = "Off route · Retrying soon"
            return
        }
        guard let first = offRouteStart else { return }
        // A cluster of stationary readings just outside the route corridor
        // isn't good evidence of a detour. Give it time to settle, keeping
        // guidance silent. A moving departure can still replan promptly.
        let clustered = fix.distance(from: first) <= max(6, fix.horizontalAccuracy + first.horizontalAccuracy)
        let elapsed = fix.timestamp.timeIntervalSince(first.timestamp)
        if backwards && clustered {
            status = "Checking direction…"
            return
        }
        let nearby = lastMatchedFix.map { first.distance(from: $0) < 32 } ?? false
        if clustered && (fix.isStationary || (nearby && elapsed < 10)) {
            status = "Checking position…"
            return
        }
        guard elapsed >= 3 else { return }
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
        var options = routeOptions(routes)
        if retracing, let lastMatchedFix {
            // Prefer a viable continuation over immediately sending the
            // walker back along the path they just chose to leave.
            let from = MKMapPoint(lastMatchedFix.coordinate), here = MKMapPoint(latest.coordinate)
            func reverses(_ option: WalkingRoute) -> Bool {
                let path = option.polyline
                for index in 1..<path.pointCount {
                    let p = path.points()[index]
                    if p.distance(to: here) < 10 { continue }
                    return (here.x - from.x) * (p.x - here.x) + (here.y - from.y) * (p.y - here.y) < 0
                }
                return false
            }
            options.sort { !reverses($0) && reverses($1) }
        }
        for candidate in options {
            guard let match = candidate.tracker.update(latest, at: time),
                  match.status == AIRCOMPASS_ROUTE_TRACKING else { continue }
            progressOffset += original.tracker.progressMeters
            choices = [candidate]
            route = candidate
            offRouteStart = nil
            retracing = false
            apply(match)
            status = "Route updated."
            return
        }
        status = "No reliable route · Retrying soon"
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
        status = manualStart == nil ? "Check the route and headphones."
            : "Simulation only · Starting at \(manualStart?.name ?? "the chosen place"). No GPS needed."
        refreshPreviewAccess()
    }

    // Live previews already used GPS for routing. Reading authorization here
    // neither starts another fix nor prompts during a rehearsal.
    private func refreshPreviewAccess() {
        guard !simulationOnly, manualStart == nil, destination != nil, !practicing else { return }
        let access = manager.authorizationStatus
        needsLocationSettings = access == .denied || access == .restricted ||
            (access != .notDetermined && manager.accuracyAuthorization != .fullAccuracy)
        if needsLocationSettings {
            status = "Allow location while using AirCompass and turn on Precise Location."
        } else if access == .notDetermined {
            status = "Start walk will ask for location access."
        } else {
            status = "Location permission ready. Check your headphones before walking."
        }
    }

    func chooseRoute(_ id: UUID) {
        guard phase == .preview, let choice = choices.first(where: { $0.id == id }) else { return }
        route = choice
    }

    func start() {
        guard !simulationOnly, phase == .preview || phase == .paused, manualStart == nil, let route else { return }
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
        if submittedQuery != nil { clearSearch() }
    }

    func end() {
        practicing = false
        needsLocationSettings = false
        finishRecording(completed: false)
        resetSearch()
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
        lastMatchedFix = nil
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
        resetSearch()
        practicing = true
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
        status = "Simulation ended. Choose a route or simulate again."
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
        var cue = progress.cue
        if simulation == nil {
            if matched {
                lastMatchedFix = location
                if (tracker?.progressMeters ?? 0) >= 20 { warnedOnDeparture = false }
            }
            if cue == .wrongWay || cue == .uTurn {
                if warnedOnDeparture { cue = nil }
                warnedOnDeparture = true
            }
        }
        recorder?.observe(progressMeters: simulation?.progressMeters ?? (progressOffset + (tracker?.progressMeters ?? 0)),
                          cue: cue, at: clock)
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
            status = "Paths overlap · Check map"
        case AIRCOMPASS_ROUTE_OFF_ROUTE:
            status = simulation == nil ? "Checking position…"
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
                guidance = simulation == nil ? "Follow route" : "\(distance) to the end"
            }
        default:
            if let location, location.horizontalAccuracy > 10 {
                status = "Weak GPS · Cues paused"
            } else {
                status = "Checking route…"
            }
        }
        if let cue { cues.send(cue) }
    }
}
