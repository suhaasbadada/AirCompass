import CoreLocation
import MapKit
import SwiftUI
import UIKit

@MainActor
struct WalkView: View {
    @AppStorage("distanceUnits") private var units = DistanceUnits.metric
    @AppStorage("keepAwake") private var keepAwake = true
    @StateObject private var session: WalkSession
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @FocusState private var editing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private let blue = Color(red: 0.46, green: 0.79, blue: 1)
    private let orange = Color(red: 1, green: 0.67, blue: 0.46)

    init(history: WalkHistory) {
        _session = StateObject(wrappedValue: WalkSession(history: history))
    }

    private var planning: Bool { session.phase == .idle || session.phase == .searching }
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
        case .simulation: "Simulation · No GPS"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(heading, systemImage: session.simulation == nil ? "figure.walk" : "play.circle.fill")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    .foregroundStyle(session.simulation == nil ? Color.primary : Color.rightInk)
                if let destination = session.destination {
                    Text(destination.name ?? destination.placemark.title ?? "Destination")
                        .font(.headline).foregroundStyle(Color.leftInk)
                }
                if planning { searchField }
                if !session.guidance.isEmpty {
                    Label(session.guidance, systemImage: session.guidanceSymbol).font(.title.bold())
                }
                HStack(alignment: .firstTextBaseline) {
                    if session.phase == .searching || session.phase == .routing {
                        ProgressView().accessibilityHidden(true)
                    }
                    Text(session.status)
                }
                if session.phase == .idle {
                    if session.choosingStart { Button("Change destination", action: session.end) }
                    results
                } else { controls }
                Label(audio.status, systemImage: "headphones")
                if let route = session.route {
                    preview(route)
                }
                Text("One pulse means ahead. A quick double means turn now. Preview all seven signals in Sound check.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.walkBackground.ignoresSafeArea())
        .onAppear { audio.checkOutput() }
        .onReceive(session.cues) { cue in
            if scenePhase == .active { audio.play(cue, enqueue: session.simulation != nil) }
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
            if previous == .simulation || previous == .arrived || (previous == .walking && current != .arrived) {
                audio.stop("Walking cues stopped.")
            }
            if current == .walking || current == .preview || current == .simulation { audio.checkOutput() }
            if current == .preview || current == .origin { query = "" }
        }
        .onChange(of: scenePhase) { _, state in
            if state == .inactive { session.pause() }
            if state == .background { session.leaveScreen() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if session.isGuiding || session.phase == .arrived || session.simulation != nil {
                audio.stop("Walking cues stopped.")
            }
            session.leaveScreen()
        }
    }

    private func search() {
        guard !searchTerm.isEmpty, session.phase == .idle else { return }
        editing = false
        session.search(searchTerm)
    }

    private var searchField: some View {
        HStack {
            TextField(session.choosingStart ? "Starting place" : "Place or address", text: $query)
                .accessibilityLabel(session.choosingStart ? "Starting place" : "Destination")
                .focused($editing)
                .submitLabel(.search)
                .onSubmit(search)
                .padding(.horizontal, 14).frame(minHeight: 50)
                .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
            Button(action: search) {
                Image(systemName: "magnifyingglass").font(.headline)
                    .frame(width: 50, height: 50)
                    .background(blue, in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(.black)
            }
            .accessibilityLabel(session.choosingStart ? "Search for start" : "Search for destination")
            .disabled(searchTerm.isEmpty)
        }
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
            if session.manualStart == nil {
                action("Start walk", "figure.walk", blue, session.start)
            }
            action("Simulate Walk", "play.circle.fill", orange, session.simulate)
            Button("Change destination", action: session.end)
        case .simulation:
            if let walk = session.simulation { simulationControls(walk) }
        case .walking, .paused:
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                if session.phase == .walking {
                    action("Pause", "pause.fill", blue, session.pause)
                } else {
                    action("Resume", "play.fill", blue, session.start)
                }
                action("End walk", "stop.fill", orange, session.end)
            }
        case .searching, .routing:
            if session.waitingForStart { Button("Search for a start instead", action: session.searchForStart) }
            action("Cancel", "xmark", orange, session.end)
        case .arrived: action("Finish walk", "checkmark", blue, session.end)
        case .idle: EmptyView()
        }
    }

    private func simulationControls(_ walk: WalkSimulation) -> some View {
        VStack(spacing: 12) {
            ProgressView(value: walk.distance, total: walk.length) {
                Text("\(units.format(walk.distance)) of \(units.format(walk.length)) · \(walk.isBacktracking ? "Walking back" : "Simulated")")
                    .font(.subheadline.monospacedDigit())
            }.tint(orange)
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
            Button("End simulation", action: session.endSimulation)
        }.buttonStyle(.plain)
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
        let distance = units.format(route.distance)
        let duration = Duration.seconds(route.expectedTravelTime)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(distance) · \(duration)").font(.headline)
            Map(interactionModes: []) {
                MapPolyline(route.polyline).stroke(blue, lineWidth: 5)
                if let destination = session.destination {
                    Marker(item: destination).tint(orange)
                }
                if let walk = session.simulation {
                    Marker("Simulated", systemImage: "figure.walk", coordinate: walk.coordinate)
                        .tint(orange)
                } else if let location {
                    Marker("Your location", systemImage: "location.fill", coordinate: location.coordinate)
                        .tint(blue)
                }
            }
            .id(route.id)
            .frame(height: 200).clipShape(RoundedRectangle(cornerRadius: 16))
            if let location {
                Text("Location accuracy: ±\(units.format(location.horizontalAccuracy, accuracy: true))")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
