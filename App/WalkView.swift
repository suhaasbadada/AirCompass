import CoreLocation
import MapKit
import SwiftUI
import UIKit

// The simulator must not touch a live route, its recorder or its GPS listener.
@MainActor
struct WalkSimulator: View {
    @StateObject private var session: WalkSession
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss

    init(history: WalkHistory) {
        _session = StateObject(wrappedValue: WalkSession(history: history, simulationOnly: true))
    }

    var body: some View {
        NavigationStack {
            WalkView(session: session)
                .navigationTitle("Simulate Walk")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .onReceive(session.cues) { cue in
            if phase == .active { audio.play(cue, kind: .simulation) }
        }
        .onChange(of: phase) { _, state in
            if state != .active { session.leaveForeground(background: state == .background) }
        }
    }
}

@MainActor
struct WalkView: View {
    @AppStorage("distanceUnits") private var units = DistanceUnits.metric
    @AppStorage("keepAwake") private var keepAwake = true
    @ObservedObject var session: WalkSession
    private var simulator: Bool { session.simulationOnly }
    @AppStorage("pocketMode") private var pocketMode = false
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var camera: MapCameraPosition = .automatic
    @State private var follow = WalkFollow()
    @State private var renderedHeading = 0.0
    @State private var confirmEnd = false
    @FocusState private var editing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize

    private var live: Bool { session.phase == .walking || session.phase == .paused }

    private let blue = Color(red: 0.46, green: 0.79, blue: 1)
    private let orange = Color(red: 1, green: 0.67, blue: 0.46)

    private var planning: Bool { session.phase == .idle || session.phase == .searching }
    private var home: Bool { planning && !session.choosingStart }
    private var showIntro: Bool { home && !editing && searchTerm.isEmpty }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var heading: String {
        switch session.phase {
        case .idle, .searching: session.choosingStart ? "Search for a start" : "Plan a walk"
        case .origin: "Where from?"
        case .routing: "Finding a route"
        case .preview: "Route preview"
        case .walking: "Walking"
        case .paused: "Walk paused"
        case .arrived: "Walk complete"
        case .simulation: session.practicing ? "Practice walk" : "Simulation · No GPS"
        }
    }

    var body: some View {
        ScrollViewReader { reader in
            walkContent
                .onChange(of: session.phase) { previous, current in
                    if current == .walking || current == .simulation || current == .arrived ||
                        current == .preview || (current == .idle && previous != .searching) {
                        reader.scrollTo("walkTop", anchor: .top)
                    }
                }
        }
    }

    private var planningContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if home {
                    if showIntro && !simulator {
                        Label("AirCompass", systemImage: "waveform")
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .frame(maxWidth: .infinity)
                        soundMark
                    }
                    Text("Where to?")
                        .font(.system(.largeTitle, design: .rounded, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Label(heading, systemImage: session.simulation == nil ? "figure.walk" : "play.circle.fill")
                        .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        .foregroundStyle(session.simulation == nil ? Color.primary : Color.rightInk)
                }
                if let destination = session.destination {
                    Text(destination.name ?? destination.placemark.title ?? "Destination")
                        .font(.headline).foregroundStyle(Color.leftInk)
                }
                if planning { searchField }
                if !session.guidance.isEmpty {
                    guidance
                }
                if !planning || session.submittedQuery == searchTerm {
                    HStack(alignment: .firstTextBaseline) {
                        if session.phase == .searching || session.phase == .routing {
                            ProgressView().accessibilityHidden(true)
                        }
                        Text(session.status)
                            .font(session.phase == .preview ? .subheadline : .body)
                    }
                }
                if session.needsLocationSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                    Button { openURL(settings) } label: {
                        Label("Open location settings", systemImage: "gearshape")
                            .frame(minHeight: 44)
                    }
                }
                if session.phase == .idle {
                    if session.submittedQuery == searchTerm { results }
                    if session.choosingStart {
                        Button("Change destination") {
                            query = ""
                            session.end()
                        }.frame(minHeight: 44)
                    }
                } else { controls }
                if showIntro && simulator {
                    Button(action: session.practice) {
                        HStack(spacing: 14) {
                            Image(systemName: "play.circle.fill").font(.title).foregroundStyle(Color.leftInk)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Try a practice walk").font(.headline)
                                Text("25 seconds · No GPS or internet").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.leading)
                        .padding(16).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
                    }.buttonStyle(.plain)
                    cueSamples
                }
                if (showIntro && simulator) || (!planning && (simulator || session.phase != .preview)) {
                    Label(audio.status, systemImage: "headphones")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if session.practicing, let walk = session.simulation {
                    practicePath(walk)
                } else if let route = session.route, !session.replanning {
                    preview(route)
                }
                if let walk = session.simulation, walk.state == .arrived {
                    cueReview(walk)
                }
                if session.phase == .preview {
                    Text("One pulse means ahead. A quick double means turn now.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .id("walkTop")
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var walkContent: some View {
        VStack(spacing: 0) {
            if live, let route = session.route {
                liveWalk(route)
            } else {
                planningContent
            }
        }
        .background(Color.walkBackground.ignoresSafeArea())
        .onAppear { audio.checkOutput() }
        .onChange(of: session.route?.id) { _, _ in
            if live {
                follow.loseCourse()
                if follow.enabled { recenter() }
            } else if session.simulation == nil {
                camera = .automatic
            }
        }
        .onChange(of: session.location?.timestamp) { _, _ in
            updatePosition()
        }
        .onChange(of: session.simulation?.distance) { _, _ in
            if session.simulation != nil { updatePosition() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if follow.enabled { recenter() }
                else { updatePosition() }
            } else { follow.loseCourse() }
        }
        .onChange(of: session.takingShortcut) { _, active in
            if active { audio.stop("Shortcut started.") }
            updatePosition()
        }
        .task(id: scenePhase == .active && session.simulation?.state == .playing) {
            guard scenePhase == .active, session.simulation?.state == .playing else { return }
            var last = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled && session.simulation?.state == .playing {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard !Task.isCancelled, scenePhase == .active else { return }
                let now = ProcessInfo.processInfo.systemUptime
                session.advanceSimulation(seconds: now - last)
                last = now
            }
        }
        .onChange(of: keepAwake && session.isGuiding && scenePhase == .active, initial: true) { _, active in
            UIApplication.shared.isIdleTimerDisabled = active
        }
        .onChange(of: session.simulation?.state) { _, state in
            if state == .paused || state == .unsupported { audio.stop("Simulation audio stopped.") }
        }
        .onChange(of: session.phase) { previous, current in
            if current != .walking && current != .paused { confirmEnd = false }
            if current == .walking || (current == .simulation && !session.practicing) {
                if previous != .paused {
                    follow = WalkFollow()
                    recenter()
                } else if follow.enabled {
                    recenter()
                }
            } else {
                follow.loseCourse()
            }
            if current == .preview || current == .idle || current == .arrived {
                follow = WalkFollow()
                camera = .automatic
            }
            if previous == .preview || previous == .simulation || previous == .arrived ||
                (previous == .walking && current != .arrived) {
                audio.stop("Walking cues stopped.")
            }
            if current == .walking || current == .preview || current == .simulation { audio.checkOutput() }
            if current == .preview || current == .origin || (current == .idle && session.submittedQuery == nil) {
                query = ""
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if simulator || session.isGuiding || session.phase == .preview || session.phase == .arrived || session.simulation != nil {
                audio.stop("Walking cues stopped.")
            }
            if simulator { session.end() }
            else { session.leaveScreen() }
        }
    }

    private func updatePosition(animated: Bool = true) {
        guard scenePhase == .active, !session.practicing else { return }
        let fix: CLLocation
        if let walk = session.simulation {
            fix = CLLocation(latitude: walk.coordinate.latitude, longitude: walk.coordinate.longitude)
        } else {
            guard session.canFollowFix, let location = session.location, let route = session.route else {
                follow.loseCourse()
                return
            }
            fix = location
            follow.observe(fix, at: Date(), tangent: session.remaining == nil ? nil
                           : WalkBearing.frame(route.polyline, at: route.tracker.progressMeters)?.bearing)
        }
        guard let target = follow.camera(at: fix, simulated: session.simulation?.bearing) else { return }
        if !animated { camera = .camera(target); return }
        let duration = session.simulation == nil ? 0.55 : 0.16
        withAnimation(.easeInOut(duration: duration)) { camera = .camera(target) }
    }

    private func recenter() {
        follow.select(.following)
        if session.simulation == nil, let route = session.route,
           (!session.canFollowFix || follow.heading == nil),
           let target = follow.routeCamera(route.polyline, at: route.tracker.progressMeters) {
            camera = .camera(target)
        }
        updatePosition(animated: false)
    }

    private func overview() {
        follow.select(.overview)
        camera = .automatic
    }

    // Only gestures written back by this map suspend follow. A stale
    // positionedByUser flag from the preview must not undo a new walk.
    private var mapPosition: Binding<MapCameraPosition> {
        Binding(get: { camera }, set: { position in
            if position.positionedByUser && (live || session.simulation != nil) {
                follow.select(.exploring)
            }
            camera = position
        })
    }

    private var guidance: some View {
        let ink: Color = switch session.guidanceSymbol {
        case Cue.leftAhead.symbol: .leftInk
        case Cue.rightAhead.symbol: .rightInk
        case Cue.uTurn.symbol: .pink
        default: .primary
        }
        return VStack(alignment: .leading, spacing: 12) {
            Label(session.guidance, systemImage: session.guidanceSymbol)
                .font(.system(.title, design: .rounded, weight: .bold))
                .foregroundStyle(ink).accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
    }

    private func search() {
        guard !searchTerm.isEmpty, planning else { return }
        editing = false
        session.search(searchTerm)
    }

    private var soundMark: some View {
        ZStack {
            RadialGradient(colors: [blue.opacity(0.23), .clear], center: .center,
                           startRadius: 0, endRadius: 122)
            HStack(spacing: 3) {
                ForEach(0..<41, id: \.self) { index in
                    let step = abs(index - 20)
                    Capsule()
                        .fill(index < 20 ? Color.leftInk : Color.rightInk)
                        .opacity(step < 11 ? 0 : 0.75)
                        .frame(maxWidth: 4)
                        .frame(height: [8, 20, 42, 26, 60, 34, 16, 28, 12, 5][max(0, step - 11)])
                }
            }
            ZStack {
                Circle().stroke(.primary.opacity(0.1))
                Circle().strokeBorder(.primary.opacity(0.34), style: StrokeStyle(lineWidth: 7, dash: [1, 8]))
                    .padding(7)
                Circle().fill(.background.shadow(.drop(color: .black.opacity(0.12), radius: 10, y: 5)))
                    .padding(23)
                Image(systemName: "headphones").font(.system(size: 56))
                    .foregroundStyle(LinearGradient(colors: [.leftInk, .rightInk],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
            }.frame(width: 156, height: 156)
        }
        .frame(height: 194)
        .accessibilityHidden(true)
    }

    private var cueSamples: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Try the turn sounds").font(.headline)
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                sample(.leftNow, "Left", blue, .leftInk)
                sample(.rightNow, "Right", orange, .rightInk)
            }
        }.padding(.top, 14)
    }

    private func sample(_ cue: Cue, _ title: String, _ tint: Color, _ ink: Color) -> some View {
        Button {
            audio.play(cue)
        } label: {
            HStack {
                Label(title, systemImage: cue.symbol).font(.headline)
                Spacer()
                Image(systemName: "speaker.wave.2.fill").font(.footnote)
            }
            .foregroundStyle(ink).padding(.horizontal, 16).frame(minHeight: 60)
            .background(tint.opacity(0.17), in: RoundedRectangle(cornerRadius: 18))
        }.accessibilityLabel("Play \(title.lowercased()) turn sound")
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).padding(.leading, 10)
            TextField(session.choosingStart ? "Starting place" : "Place or address", text: Binding(
                get: { query }, set: { query = $0; session.suggest($0) }
            ))
                .accessibilityLabel(session.choosingStart ? "Starting place" : "Destination")
                .autocorrectionDisabled()
                .textContentType(.fullStreetAddress)
                .focused($editing)
                .submitLabel(.search)
                .onSubmit(search)
                .frame(minHeight: 50)
            if !query.isEmpty {
                Button {
                    query = ""
                    session.clearSearch()
                    editing = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Clear search")
            }
            Button(action: search) {
                Image(systemName: "arrow.right").font(.headline)
                    .frame(width: 50, height: 50)
                    .background(blue, in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(.black)
            }
            .accessibilityLabel(session.choosingStart ? "Search for start" : "Search for destination")
            .disabled(searchTerm.isEmpty)
        }
        .padding(6)
        .background(.background, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(editing ? Color.leftInk : .primary.opacity(0.12)))
        .onAppear { query = session.submittedQuery ?? "" }
        .onChange(of: session.submittedQuery) { _, value in
            if value == nil { query = "" }
        }
    }

    @ViewBuilder private var results: some View {
        ForEach(session.suggestions, id: \.self) { suggestion in
            placeRow(suggestion.title, detail: suggestion.subtitle) {
                editing = false
                session.search(searchTerm, completion: suggestion)
            }
        }
        ForEach(session.results, id: \.self) { item in
            let address = item.placemark.title ?? item.placemark.locality ?? ""
            let title = item.name ?? address
            let distance = session.resultReference.flatMap { reference in
                item.placemark.location.map { units.format(reference.distance(from: $0)) }
            }
            placeRow(title, detail: address == title ? "" : address, distance: distance) {
                guard session.submittedQuery == searchTerm, session.results.contains(where: { $0 === item }) else { return }
                editing = false
                session.select(item)
            }
        }
    }

    private func placeRow(_ title: String, detail: String, distance: String? = nil,
                          select: @escaping () -> Void) -> some View {
        Button(action: select) {
            HStack {
                Image(systemName: "mappin.circle.fill").foregroundStyle(orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                    if let distance {
                        Text(session.choosingStart ? "\(distance) from destination" : "About \(distance) away")
                            .font(.caption).foregroundStyle(Color.leftInk)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44).padding(12)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var controls: some View {
        switch session.phase {
        case .origin:
            if simulator {
                action("Search for a start", "magnifyingglass", orange, session.searchForStart)
            } else {
                action("Use my location", "location.fill", blue, session.useLocation)
            }
            Button("Change destination", action: session.end)
        case .preview:
            if simulator {
                routeOptions
                action("Simulate Walk", "play.circle.fill", orange, session.simulate)
            } else {
                WalkReadiness(start: session.location, pocketMode: pocketMode)
                action("Start walk", "figure.walk", blue, session.start)
                    .disabled(session.needsLocationSettings)
                DisclosureGroup("Route options & opening cues") { routeOptions }
            }
            Button("Change destination", action: session.end)
        case .simulation:
            if let walk = session.simulation { simulationControls(walk) }
        case .walking, .paused: EmptyView()
        case .searching, .routing:
            action(session.replanning ? "Keep original route" : "Cancel", "xmark", orange, session.cancelRequest)
        case .arrived: action("Finish walk", "checkmark", blue, session.end)
        case .idle: EmptyView()
        }
    }

    private func liveWalk(_ route: WalkingRoute) -> some View {
        let compact = verticalSize == .compact
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        let paused = session.phase == .paused
        let direction = paused ? "Walk paused" : session.takingShortcut && session.location != nil ? "Guidance on hold"
            : session.guidance.isEmpty ? session.status : session.guidance
        let symbol = paused ? "pause.fill" : session.guidance.isEmpty ? "location.magnifyingglass" : session.guidanceSymbol
        let banner = WalkBanner(direction: direction, symbol: symbol,
                                destination: session.destination?.name ?? session.destination?.placemark.title ?? "Destination",
                                remaining: session.remaining.map { units.format($0.meters) },
                                warning: session.needsLocationSettings ? "Allow precise location in Settings"
                                    : !paused && audio.needsAudioCheck ? "Check headphone output" : nil)
        return layout {
            ViewThatFits(in: .vertical) {
                banner.fixedSize(horizontal: false, vertical: true)
                ScrollView { banner }
            }
            .frame(width: compact ? 255 : nil)
            routeMap(route)
                .frame(minWidth: 225, maxWidth: .infinity, minHeight: 256, maxHeight: .infinity)
                .layoutPriority(-1)
                .overlay(alignment: .bottomTrailing) {
                    GeometryReader { proxy in
                        walkActions(vertical: proxy.size.height < 430)
                            .padding(.trailing, 12).padding(.bottom, 36)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                }
        }
        .confirmationDialog("End this walk?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End walk", role: .destructive, action: session.end)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func walkActions(vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
        return layout {
            if session.phase == .walking {
                Button(action: recenter) {
                    Image(systemName: follow.enabled ? "scope" : "viewfinder")
                        .foregroundStyle(follow.enabled ? Color.leftInk : .primary)
                        .frame(width: 46, height: 46)
                }
                .accessibilityLabel("Recenter and follow")
                .accessibilityAddTraits(follow.enabled ? .isSelected : [])
                Button(action: session.pause) {
                    Image(systemName: "pause.fill").frame(width: 46, height: 46)
                }.accessibilityLabel("Pause walk")
            } else if session.needsLocationSettings {
                Button { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } } label: {
                    Image(systemName: "gearshape").frame(width: 46, height: 46)
                }.accessibilityLabel("Open location settings")
            } else {
                Button(action: session.start) {
                    Image(systemName: "play.fill").frame(width: 46, height: 46)
                }.accessibilityLabel("Resume walk")
            }
            Button { confirmEnd = true } label: {
                Image(systemName: "stop.fill").foregroundStyle(Color.rightInk).frame(width: 46, height: 46)
            }.accessibilityLabel("End walk")
            Menu {
                Button(action: overview) { Label("Show whole route", systemImage: "arrow.up.left.and.arrow.down.right") }
                Button(action: session.replan) {
                    Label("Preview a new route", systemImage: "arrow.triangle.turn.up.right.diamond")
                }
                if session.phase == .walking {
                    Button(action: session.toggleShortcut) {
                        Label(session.takingShortcut ? "Resume navigation" : "Hold cues for a shortcut",
                              systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 46, height: 46)
            }.accessibilityLabel("More walk controls")
        }
        .font(.system(size: 19, weight: .semibold))
        .buttonStyle(.plain).tint(.primary)
        .padding(4).background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.14), radius: 6)
    }

    private func simulationControls(_ walk: WalkSimulation) -> some View {
        VStack(spacing: 12) {
            if walk.state == .arrived {
                Label("Rehearsal complete", systemImage: "checkmark.circle.fill").font(.headline)
            } else {
                ProgressView(value: walk.distance, total: walk.length) {
                    Text("\(units.format(walk.distance)) of \(units.format(walk.length)) · \(walk.isBacktracking ? "Walking back" : "Simulated")")
                        .font(.subheadline.monospacedDigit())
                }.tint(orange)
                if let cue = walk.recentCues.last {
                    Label("Last cue: \(cue.name)", systemImage: cue.symbol)
                        .font(.subheadline.weight(.medium))
                }
            }
            if walk.state == .playing || walk.state == .paused {
                Picker("Speed", selection: Binding(get: { walk.speed }, set: { session.setSpeed($0) })) {
                    ForEach([1, 2, 5, 10], id: \.self) { speed in Text("\(speed)×").tag(speed) }
                }.pickerStyle(.segmented)
            }
            HStack {
                if walk.state == .playing {
                    action("Pause", "pause.fill", blue, session.pause)
                } else if walk.state == .paused {
                    action("Play", "play.fill", blue, session.resumeSimulation)
                }
                action("Restart", "arrow.counterclockwise", orange) {
                    audio.stop("Restarting simulation.")
                    session.restartSimulation()
                }
            }
            if walk.state == .playing {
                Button(walk.isBacktracking ? "Returning to the route automatically"
                       : walk.canBacktrack ? "Simulate walking back" : "Walking back available after \(units.format(26))",
                       action: session.backtrack)
                    .disabled(!walk.canBacktrack)
            }
            Button(session.practicing ? "End practice" : "End simulation", action: session.endSimulation)
                .frame(minHeight: 44)
        }.buttonStyle(.plain)
    }

    private func cueReview(_ walk: WalkSimulation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Review recent cues").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Tap to hear any of the last five signals from this rehearsal.")
                .font(.subheadline).foregroundStyle(.secondary)
            ForEach(Array(walk.recentCues.enumerated()), id: \.offset) { index, cue in
                Button { audio.play(cue) } label: {
                    HStack {
                        Label(cue.name, systemImage: cue.symbol)
                        Spacer()
                        Image(systemName: "play.circle").accessibilityHidden(true)
                    }.frame(minHeight: 44)
                }.accessibilityLabel("Play \(cue.name)")
                if index + 1 < walk.recentCues.count { Divider() }
            }
        }
        .padding(16).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
    }

    private func practicePath(_ walk: WalkSimulation) -> some View {
        let fraction = min(1, max(0, walk.distance / walk.length))
        return VStack(alignment: .leading, spacing: 12) {
            Canvas { context, size in
                let x = size.width / 2
                let y = size.height - 20
                let points = [CGPoint(x: 22, y: y), CGPoint(x: x, y: y),
                              CGPoint(x: x, y: 20), CGPoint(x: size.width - 22, y: 20)]
                let stroke = StrokeStyle(lineWidth: 5, lineCap: .round)
                var walker = points[0]
                for i in 0..<3 {
                    let a = points[i], b = points[i + 1]
                    let part = CGFloat(min(1, max(0, fraction * 3 - Double(i))))
                    var path = Path()
                    path.move(to: a)
                    path.addLine(to: b)
                    context.stroke(path, with: .color(.secondary.opacity(0.3)), style: stroke)
                    if part > 0 {
                        walker = CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part)
                        context.stroke(path.trimmedPath(from: 0, to: part), with: .color(.leftInk), style: stroke)
                    }
                }
                context.draw(Image(systemName: "flag.checkered"), at: points[3])
                context.fill(Path(ellipseIn: CGRect(x: walker.x - 9, y: walker.y - 9, width: 18, height: 18)),
                             with: .color(.rightInk))
            }
            .frame(height: 134).background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 18))
            .accessibilityHidden(true)
            Text("Left, then right, then arrival. One pulse means ahead. Two means turn now.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func action(
        _ title: String, _ icon: String, _ tint: Color, _ perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon).font(.headline)
                .padding(8).frame(maxWidth: .infinity, minHeight: 52)
                .background(tint, in: RoundedRectangle(cornerRadius: 16))
                .foregroundStyle(.black)
        }
    }

    @ViewBuilder private var routeOptions: some View {
        quietStart
        if let route = session.route {
            OpeningSounds(route: route).id(route.id)
        }
    }

    private var quietStart: some View {
        let fastest = session.choices.first
        let quiet = WalkingRoute.quieterAlternative(in: session.choices)
        return VStack(alignment: .leading, spacing: 10) {
            Label("Quiet Start", systemImage: "waveform").font(.headline)
            ForEach(session.choices) { option in
                let selected = session.route?.id == option.id
                let extra = option.expectedTravelTime - (fastest?.expectedTravelTime ?? 0)
                let single = session.choices.count == 1
                Button {
                    session.chooseRoute(option.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(single ? "Walking route" : option.id == fastest?.id ? "Fastest"
                                 : option.id == quiet ? "Longest quiet start" : "Alternative")
                                .font(.headline).foregroundStyle(selected ? Color.leftInk : .primary)
                            if let first = option.firstCue {
                                Text(first.seconds < 1 ? "\(first.cue.name) at the start"
                                     : "\(first.cue.name) in ~\(time(first.seconds))")
                            } else {
                                Text("First cue uncertain · check the route")
                            }
                            Text("\(time(option.expectedTravelTime)) total" +
                                 (extra > 0 ? " · +\(time(extra)) vs fastest"
                                  : !single && option.id != fastest?.id ? " · same time" : ""))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !single {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Color.leftInk : .secondary)
                        }
                    }
                    .padding(12).background(.primary.opacity(selected ? 0.10 : 0.04),
                                            in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain).multilineTextAlignment(.leading)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(single)
            }
            Text("Estimates use Apple Maps walking time. Alerts stay on and may come sooner.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func time(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(1, seconds.rounded()))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

    private func preview(_ route: WalkingRoute) -> some View {
        let location = session.location
        let routeStart = session.phase == .preview ? route.polyline.points()[0].coordinate : nil
        let distance = units.format(route.distance)
        let duration = Duration.seconds(route.expectedTravelTime)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return VStack(alignment: .leading, spacing: 8) {
            if session.phase == .preview {
                Text("Overview · \(distance) · \(duration)").font(.headline)
            }
            routeMap(route)
                .frame(height: 240)
                .overlay(alignment: .topTrailing) {
                    VStack(spacing: 4) {
                        if session.simulation != nil || routeStart != nil || location != nil {
                            Button {
                                if session.simulation != nil { recenter() }
                                else if let frame = WalkBearing.frame(route.polyline, at: 0) {
                                    camera = .camera(WalkFollow.perspective(frame.coordinate, along: frame.bearing))
                                }
                            } label: {
                                Image(systemName: follow.enabled ? "scope" : "viewfinder").frame(width: 44, height: 44)
                            }.accessibilityLabel(session.phase == .preview ? "Look ahead from start" : "Follow simulated walker")
                        }
                        Button(action: overview) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                        }.accessibilityLabel("Show whole route")
                    }.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)).padding(10)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    private func routeMap(_ route: WalkingRoute) -> some View {
        let bearing = session.canFollowFix ? follow.travel : nil
        return Map(position: mapPosition, interactionModes: [.pan, .zoom]) {
            MapPolyline(route.polyline).stroke(blue, lineWidth: 5)
            if let destination = session.destination {
                Marker(item: destination).tint(orange)
            }
            if let walk = session.simulation {
                Annotation("Simulated", coordinate: walk.coordinate) {
                    walker(walk.bearing, tint: orange).accessibilityLabel("Simulated walker")
                }
                .annotationTitles(.hidden)
            } else if session.phase == .preview {
                Marker("Starting point", systemImage: "mappin", coordinate: route.polyline.points()[0].coordinate)
                    .tint(blue)
            } else if let location = session.location, location.isFresh() {
                MapCircle(center: location.coordinate, radius: location.horizontalAccuracy)
                    .foregroundStyle(blue.opacity(0.18))
                Annotation("Your location", coordinate: location.coordinate) {
                    walker(bearing, tint: blue)
                        .accessibilityLabel(bearing.map { "Walking \($0.cardinal), \(Int($0.degrees.rounded()) % 360) degrees true" } ?? "Your location")
                }
                .annotationTitles(.hidden)
            }
        }
        .mapControls { }
        .onAppear {
            guard session.phase == .walking || session.simulation != nil else { return }
            if follow.mode == .inactive || follow.enabled { recenter() }
        }
        .onMapCameraChange(frequency: .continuous) { context in
            if renderedHeading != context.camera.heading { renderedHeading = context.camera.heading }
        }
        .overlay(alignment: .topLeading) {
            Label {
                Text("N")
            } icon: {
                Image(systemName: "arrow.up").rotationEffect(.degrees(-renderedHeading))
            }
            .font(.system(size: 13, weight: .bold)).padding(8).background(.regularMaterial, in: Capsule()).padding(10)
            .accessibilityLabel("Map heading \(Int(renderedHeading.rounded()) % 360) degrees true")
            .allowsHitTesting(false)
            .transaction { $0.animation = nil }
        }
    }

    private func walker(_ bearing: WalkBearing?, tint: Color) -> some View {
        ZStack {
            Circle().fill(tint).stroke(.white, lineWidth: 2)
            if let bearing {
                Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.black)
                    .rotationEffect(.degrees(bearing.relative(to: renderedHeading)))
            }
        }
        .frame(width: bearing == nil ? 16 : 28, height: bearing == nil ? 16 : 28)
        .transaction { $0.animation = nil }
        .shadow(radius: 2)
    }
}

private struct WalkBanner: View {
    let direction: String
    let symbol: String
    let destination: String
    let remaining: String?
    let warning: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(direction, systemImage: symbol)
                .font(.system(.title, design: .rounded, weight: .bold))
                .foregroundStyle(symbol == Cue.rightAhead.symbol ? Color.rightInk : Color.leftInk)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(destination).fixedSize()
                    Spacer(minLength: 12)
                    distance
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(destination)
                    distance
                }
            }
            .font(.headline)
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline).foregroundStyle(Color.rightInk)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    @ViewBuilder private var distance: some View {
        if let remaining {
            Text(remaining).monospacedDigit().foregroundStyle(.secondary)
                .accessibilityLabel("\(remaining) remaining")
        }
    }
}

private struct WalkReadiness: View {
    let start: CLLocation?
    let pocketMode: Bool
    @EnvironmentObject private var audio: CuePlayer
    @AppStorage("distanceUnits") private var units = DistanceUnits.metric

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if audio.needsAudioCheck {
                Label("Check audio before starting", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(Color.rightInk)
            }
            Label(audio.status, systemImage: "headphones")
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            if let start {
                let accuracy = units.format(start.horizontalAccuracy, accuracy: true)
                let limit = units.format(10, accuracy: true)
                Label("Starting fix ±\(accuracy)", systemImage: "location.circle")
                    .font(.subheadline.weight(.medium))
                Text("Cues wait for ±\(limit) or better and a clear route match.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Label("GPS will check your position when you start.", systemImage: "location.circle")
                    .font(.subheadline)
            }
            Text(pocketMode ? "Pocket mode: GPS and cues stay active when locked. Pause or end to stop."
                 : "Locking your phone or switching apps pauses guidance.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct OpeningSounds: View {
    let route: WalkingRoute
    @EnvironmentObject private var audio: CuePlayer
    @State private var excerpt: [WalkEvent] = []

    private var playing: Bool { audio.playingSoundprint == route.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !excerpt.isEmpty {
                Button {
                    if playing { audio.stop("Preview stopped.") }
                    else { audio.playExcerpt(excerpt, id: route.id) }
                } label: {
                    HStack(spacing: 10) {
                        Label(playing ? "Stop preview" : "Listen ahead",
                              systemImage: playing ? "stop.circle.fill" : "waveform.circle.fill")
                            .font(.headline)
                        Spacer()
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                ForEach(excerpt.indices, id: \.self) { i in
                                    Image(systemName: excerpt[i].cue.symbol).font(.footnote)
                                }
                            }
                            Image(systemName: "waveform")
                        }.accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityHint(excerpt.map { $0.cue.name }.joined(separator: ", "))
                Text("Opening cues with the quiet stretches shortened.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task {
            let sounds = await route.openingSounds()
            if !Task.isCancelled { excerpt = sounds }
        }
        .onDisappear {
            if playing { audio.stop("Preview stopped.") }
        }
    }
}
