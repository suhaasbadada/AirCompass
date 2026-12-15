import CoreLocation
import MapKit
import SwiftUI
import UIKit

@MainActor
struct WalkView: View {
    @AppStorage("distanceUnits") private var units = DistanceUnits.metric
    @AppStorage("keepAwake") private var keepAwake = true
    @ObservedObject var session: WalkSession
    @AppStorage("pocketMode") private var pocketMode = false
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var camera: MapCameraPosition = .automatic
    @State private var following = false
    @State private var lastCenter: CLLocation?
    @State private var confirmEnd = false
    @FocusState private var editing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize

    private var pinControls: Bool { verticalSize != .compact && !typeSize.isAccessibilitySize }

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

    private var walkContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if home {
                    if showIntro {
                        Label("AirCompass", systemImage: "waveform")
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .frame(maxWidth: .infinity)
                        compass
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
                    if session.choosingStart { Button("Change destination", action: session.end) }
                    if session.submittedQuery == searchTerm { results }
                } else { controls }
                if showIntro {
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
                if showIntro || (!planning && session.phase != .preview) {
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
                if session.phase == .walking || session.phase == .paused {
                    Button(action: session.replan) {
                        Label("Find a new route from here", systemImage: "arrow.triangle.turn.up.right.diamond")
                            .frame(minHeight: 44)
                    }
                    Text("Keeps your destination. A new route ends this leg and opens a preview.")
                        .font(.footnote).foregroundStyle(.secondary)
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if pinControls && (session.phase == .walking || session.phase == .paused) {
                walkActions
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(.regularMaterial)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.walkBackground.ignoresSafeArea())
        .onAppear { audio.checkOutput() }
        .onChange(of: session.route?.id) { _, _ in
            if following, let fix = session.location { center(fix) }
            else { camera = .automatic }
        }
        .onChange(of: camera.positionedByUser) { _, manual in
            if manual { following = false }
        }
        .onChange(of: session.location) { _, fix in
            guard following, scenePhase == .active, let fix, fix.horizontalAccuracy <= 30 else { return }
            if let lastCenter, lastCenter.distance(from: fix) < 20 { return }
            center(fix)
        }
        .onChange(of: session.takingShortcut) { _, active in
            if active { audio.stop("Shortcut started.") }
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
            if current == .walking && previous != .paused { following = true; lastCenter = nil }
            if current == .preview || current == .idle { following = false; camera = .automatic }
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
            if session.isGuiding || session.phase == .preview || session.phase == .arrived || session.simulation != nil {
                audio.stop("Walking cues stopped.")
            }
            session.leaveScreen()
        }
    }

    private func center(_ fix: CLLocation) {
        lastCenter = fix
        camera = .region(MKCoordinateRegion(center: fix.coordinate, latitudinalMeters: 220, longitudinalMeters: 220))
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
            if let left = session.remaining {
                ProgressView(value: left.fractionComplete)
                    .tint(ink).accessibilityLabel("Route progress")
                Text("\(units.format(left.meters)) remaining · ~\(max(1, Int(ceil(left.seconds / 60)))) min")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
    }

    private func search() {
        guard !searchTerm.isEmpty, session.phase == .idle else { return }
        editing = false
        session.search(searchTerm)
    }

    private var compass: some View {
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
                Image(systemName: "location.north.fill").font(.system(size: 56))
                    .foregroundStyle(LinearGradient(colors: [.leftInk, .rightInk],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                    .rotationEffect(.degrees(24))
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
            TextField(session.choosingStart ? "Starting place" : "Place or address", text: $query)
                .accessibilityLabel(session.choosingStart ? "Starting place" : "Destination")
                .focused($editing)
                .submitLabel(.search)
                .onSubmit(search)
                .frame(minHeight: 50)
            if !query.isEmpty {
                Button {
                    query = ""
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
        .disabled(session.phase == .searching)
    }

    private var results: some View {
        ForEach(session.results, id: \.self) { item in
            Button {
                editing = false
                session.select(item)
            } label: {
                HStack {
                    Image(systemName: "mappin.circle.fill").foregroundStyle(orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name ?? "Destination").font(.headline)
                        if let address = item.placemark.title, address != item.name {
                            Text(address).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .frame(minHeight: 44).padding(12)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var controls: some View {
        switch session.phase {
        case .origin:
            action("Use my location", "location.fill", blue, session.useLocation)
            action("Search for a start", "magnifyingglass", orange, session.searchForStart)
            Button("Change destination", action: session.end)
        case .preview:
            quietStart
            if let route = session.route {
                OpeningSounds(route: route).id(route.id)
            }
            WalkReadiness(start: session.location, isLive: session.manualStart == nil, pocketMode: $pocketMode)
            if session.manualStart == nil {
                action("Start walk", "figure.walk", blue, session.start)
                    .disabled(session.needsLocationSettings)
            }
            action("Simulate Walk", "play.circle.fill", orange, session.simulate)
            Button("Change destination", action: session.end)
        case .simulation:
            if let walk = session.simulation { simulationControls(walk) }
        case .walking, .paused:
            if session.pocketMode {
                Label("Pocket mode · GPS stays on when locked", systemImage: "lock.fill")
                    .font(.subheadline).foregroundStyle(Color.leftInk)
            }
            if !pinControls { walkActions }
            if session.phase == .walking {
                action(session.takingShortcut ? "Resume navigation" : "Taking a shortcut",
                       session.takingShortcut ? "location.fill" : "point.topleft.down.to.point.bottomright.curvepath",
                       .mint, session.toggleShortcut)
            }
        case .searching, .routing:
            if session.waitingForStart && !session.replanning {
                Button("Search for a start instead", action: session.searchForStart)
            }
            action(session.replanning ? "Keep original route" : "Cancel", "xmark", orange, session.cancelRequest)
        case .arrived: action("Finish walk", "checkmark", blue, session.end)
        case .idle: EmptyView()
        }
    }

    private var walkActions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
        return layout {
            if session.phase == .walking {
                action("Pause", "pause.fill", blue, session.pause)
            } else {
                action("Resume", "play.fill", blue, session.start)
            }
            action("End walk", "stop.fill", orange) { confirmEnd = true }
                .confirmationDialog("End this walk?", isPresented: $confirmEnd, titleVisibility: .visible) {
                    Button("End walk", role: .destructive, action: session.end)
                    Button("Cancel", role: .cancel) {}
                }
        }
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
            Button(session.practicing ? "Back to Walk" : "End simulation", action: session.endSimulation)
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
                Text("\(distance) · \(duration)").font(.headline)
            }
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                MapPolyline(route.polyline).stroke(blue, lineWidth: 5)
                if let destination = session.destination {
                    Marker(item: destination).tint(orange)
                }
                if let walk = session.simulation {
                    Marker("Simulated", systemImage: "figure.walk", coordinate: walk.coordinate)
                        .tint(orange)
                } else if let routeStart {
                    Marker("Starting point", systemImage: "mappin", coordinate: routeStart)
                        .tint(blue)
                } else if let location {
                    Marker("Your location", systemImage: "location.fill", coordinate: location.coordinate)
                        .tint(blue)
                }
            }
            .id(route.id)
            .frame(height: session.takingShortcut ? 320 : 240)
            .overlay(alignment: .topTrailing) {
                VStack(spacing: 4) {
                    if let coordinate = session.simulation?.coordinate ?? routeStart ?? location?.coordinate {
                        Button {
                            following = session.phase == .walking
                            center(CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
                        } label: {
                            Image(systemName: following ? "location.fill" : "location").frame(width: 44, height: 44)
                        }.accessibilityLabel(session.phase == .walking ? "Follow walker"
                                             : session.phase == .preview ? "Center on start" : "Center on walker")
                            .accessibilityAddTraits(following ? .isSelected : [])
                    }
                    Button { following = false; camera = .automatic } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                    }.accessibilityLabel("Show whole route")
                }.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)).padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            if let location, session.phase == .walking {
                Text("Location accuracy: ±\(units.format(location.horizontalAccuracy, accuracy: true))")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

private struct WalkReadiness: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let start: CLLocation?
    let isLive: Bool
    @Binding var pocketMode: Bool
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
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                Button { audio.play(.leftAhead) } label: {
                    Label("Test left", systemImage: "speaker.wave.2.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.tint(Color.leftInk)
                Button { audio.play(.rightAhead) } label: {
                    Label("Test right", systemImage: "speaker.wave.2.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.tint(Color.rightInk)
            }.buttonStyle(.bordered)
            if isLive {
                Divider()
                if let start {
                    let accuracy = units.format(start.horizontalAccuracy, accuracy: true)
                    let limit = units.format(10, accuracy: true)
                    Label("Starting fix ±\(accuracy)", systemImage: "location.circle")
                        .font(.subheadline.weight(.medium))
                    Text("GPS checks again when you start. Cues wait for ±\(limit) or better and a clear route match.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Label("GPS will check your position when you start.", systemImage: "location.circle")
                        .font(.subheadline)
                }
                Toggle("Pocket mode", isOn: $pocketMode)
                Text(pocketMode ? "GPS and cues stay active when locked. Pause or end to stop."
                     : "Locking your phone or switching apps pauses guidance.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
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
