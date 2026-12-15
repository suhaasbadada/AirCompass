import CoreLocation
import MapKit
import SwiftUI
import UIKit

@MainActor
struct WalkView: View {
    @StateObject private var session = WalkSession()
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @FocusState private var editing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private let blue = Color(red: 0.46, green: 0.79, blue: 1)
    private let orange = Color(red: 1, green: 0.67, blue: 0.46)

    private var planning: Bool { session.phase == .idle || session.phase == .searching }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var heading: String {
        switch session.phase {
        case .idle, .searching: "Plan a walk"
        case .routing: "Finding a route"
        case .preview: "Route preview"
        case .walking: "Walking"
        case .paused: "Walk paused"
        case .arrived: "Walk complete"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(heading, systemImage: "figure.walk")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if planning {
                    searchField
                } else if let destination = session.destination {
                    Text(destination.name ?? destination.placemark.title ?? "Destination")
                        .font(.headline).foregroundStyle(blue)
                }
                if !session.guidance.isEmpty {
                    Label(session.guidance, systemImage: session.guidanceSymbol).font(.title.bold())
                }
                HStack(alignment: .firstTextBaseline) {
                    if session.phase == .searching || session.phase == .routing {
                        ProgressView().accessibilityHidden(true)
                    }
                    Text(session.status)
                }
                if session.phase == .idle { results } else { controls }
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
        .background(Color(red: 0.063, green: 0.094, blue: 0.176).ignoresSafeArea())
        .onAppear { audio.checkOutput() }
        .onReceive(session.cues) { cue in
            if scenePhase == .active { audio.play(cue) }
        }
        .onChange(of: session.phase) { previous, current in
            UIApplication.shared.isIdleTimerDisabled = current == .walking
            if previous == .arrived || (previous == .walking && current != .arrived) {
                audio.stop("Walking cues stopped.")
            }
            if current == .walking || current == .preview { audio.checkOutput() }
            if current == .preview { query = "" }
        }
        .onChange(of: scenePhase) { _, state in
            if state == .inactive { session.pause() }
            if state == .background { session.leaveScreen() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if session.phase == .walking || session.phase == .arrived { audio.stop("Walking cues stopped.") }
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
            TextField("Place or address", text: $query)
                .accessibilityLabel("Destination")
                .focused($editing)
                .submitLabel(.search)
                .onSubmit(search)
                .padding(.horizontal, 14).frame(minHeight: 50)
                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
            Button(action: search) {
                Image(systemName: "magnifyingglass").font(.headline)
                    .frame(width: 50, height: 50)
                    .background(blue, in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(.black)
            }
            .accessibilityLabel("Search for destination")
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
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var controls: some View {
        switch session.phase {
        case .preview:
            action("Start walk", "figure.walk", blue, session.start)
                .disabled(session.route == nil)
            action("Change destination", "magnifyingglass", orange, session.end)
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
        case .searching, .routing: action("Cancel", "xmark", orange, session.end)
        case .arrived: action("Finish walk", "checkmark", blue, session.end)
        case .idle: EmptyView()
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

    private func preview(_ route: MKRoute) -> some View {
        let location = session.location
        let distance = Measurement(value: route.distance, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
        let duration = Duration.seconds(route.expectedTravelTime)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(distance) · \(duration)").font(.headline)
            Map(interactionModes: []) {
                MapPolyline(route.polyline).stroke(blue, lineWidth: 5)
                if let destination = session.destination {
                    Marker(item: destination).tint(orange)
                }
                if let location {
                    Marker("Your location", systemImage: "location.fill", coordinate: location.coordinate)
                        .tint(blue)
                }
            }
            .frame(height: 200).clipShape(RoundedRectangle(cornerRadius: 16))
            if let location {
                Text("Location accuracy: ±\(location.horizontalAccuracy.rounded(.up), format: .number) m")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
