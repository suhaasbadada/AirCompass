import SwiftUI
import UIKit

private let midnight = Color(red: 0.063, green: 0.094, blue: 0.176)
private let leftBlue = Color(red: 0.46, green: 0.79, blue: 1)
private let rightOrange = Color(red: 1, green: 0.67, blue: 0.46)

private func color(for cue: Cue) -> Color {
    switch cue {
    case .leftAhead, .leftNow: leftBlue
    case .rightAhead, .rightNow: rightOrange
    case .uTurn, .wrongWay, .arrival: .mint
    }
}

private func clock(_ seconds: TimeInterval) -> String {
    guard seconds < Double(Int64.max) else { return "—" }
    let time = Duration.seconds(seconds.rounded())
    return time.formatted(.time(pattern: time >= .seconds(3600) ? .hourMinuteSecond : .minuteSecond))
}

private func progress(_ meters: Double) -> String {
    if meters < 1000 { return "\(meters.rounded().formatted()) m" }
    return "\((meters / 1000).formatted(.number.precision(.fractionLength(0...2)))) km"
}

@MainActor
struct HistoryView: View {
    @EnvironmentObject private var history: WalkHistory
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var simulated = false
    @State private var confirmingClear = false
    @State private var confirmingDelete = false
    @State private var path: [UUID] = []
    @State private var card: ShareCard?
    @State private var renderFailed = false

    var body: some View {
        let records = history.records.filter { $0.isSimulation == simulated }
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Picker("History", selection: $simulated) {
                        Text("Walks").tag(false)
                        Text("Rehearsals").tag(true)
                    }.pickerStyle(.segmented)
                    if let error = history.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.yellow)
                    }
                    if records.isEmpty && history.error == nil {
                        ContentUnavailableView(
                            simulated ? "No rehearsals yet" : "No walks yet",
                            systemImage: simulated ? "play.circle" : "figure.walk",
                            description: Text(simulated
                                ? "Choose Simulate Walk in a route preview to practice without GPS."
                                : "Start a walk from your location. After it ends, explore its cues here.")
                        )
                    } else if !records.isEmpty {
                        summary(records)
                        ForEach(records) { record in
                            NavigationLink(value: record.id) { row(record) }.buttonStyle(.plain)
                        }
                    }
                    Label("Saved on this device without addresses or GPS tracks.", systemImage: "lock")
                        .font(.footnote).foregroundStyle(.secondary)
                    if !records.isEmpty {
                        Button(simulated ? "Delete all rehearsals" : "Delete all walks", role: .destructive) {
                            confirmingClear = true
                        }
                        .frame(minHeight: 44)
                        .alert(simulated ? "Delete all rehearsals?" : "Delete all walks?",
                               isPresented: $confirmingClear) {
                            Button("Delete all", role: .destructive) {
                                stop()
                                history.clear(simulated: simulated)
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(simulated ? "This can’t be undone. Walks will be kept."
                                 : "This can’t be undone. Rehearsals will be kept.")
                        }
                    }
                }.padding(20)
            }
            .background(midnight.ignoresSafeArea())
            .navigationTitle("History").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUID.self) { id in
                if let record = history.records.first(where: { $0.id == id }) {
                    detail(record)
                } else {
                    ContentUnavailableView("Record no longer saved", systemImage: "clock")
                }
            }
        }
    }

    private func summary(_ records: [WalkRecord]) -> some View {
        let active = clock(records.reduce(0) { $0 + $1.activeDuration })
        let completed = records.filter(\.completed).count
        return VStack(alignment: .leading, spacing: 6) {
            Text(simulated ? "\(active) virtual time" : "\(active) active time")
                .font(.title2.bold().monospacedDigit()).foregroundStyle(simulated ? rightOrange : leftBlue)
            Text("Completed · \(completed) of \(records.count) saved").font(.headline)
            if simulated {
                Text("Simulated walks don’t count toward walk totals.")
            } else {
                Text("Estimated route progress: \(progress(records.reduce(0) { $0 + $1.progressMeters }))")
                Text("Adds the farthest point reached on each route, not distance walked.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ record: WalkRecord) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(record.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                let state = record.completed ? "Completed" : "Ended"
                Text("\(state) · \(clock(record.activeDuration)) · \(progress(record.progressMeters)) est.")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                SoundprintTimeline(events: record.events, duration: record.activeDuration).frame(height: 46)
            }
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding(14).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private func detail(_ record: WalkRecord) -> some View {
        let playing = audio.playingSoundprint == record.id
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text(record.startedAt.formatted(date: .long, time: .shortened)).font(.headline)
                Label(record.completed ? "Completed" : "Ended", systemImage: record.completed ? "checkmark.circle" : "stop.circle")
                Text("Farthest route progress: \(progress(record.progressMeters)) estimated")
                VStack(alignment: .leading, spacing: 8) {
                    Text(record.isSimulation ? "Virtual time · \(clock(record.activeDuration))"
                         : "Active time · \(clock(record.activeDuration))").font(.headline)
                    SoundprintTimeline(events: record.events, duration: record.activeDuration).frame(height: 116)
                    if !record.events.isEmpty { legend.font(.caption.bold()) }
                    Text("Longest cue-free stretch · \(clock(record.longestQuiet))")
                }
                .monospacedDigit().padding(16)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
                if record.truncated {
                    Text("Partial Soundprint. Only the first \(record.events.count) cues were saved.").foregroundStyle(.yellow)
                }
                if record.events.isEmpty {
                    Text("No cues recorded.").foregroundStyle(.secondary)
                    Button { share(record) } label: {
                        Label("Share card", systemImage: "square.and.arrow.up")
                    }.buttonStyle(.bordered).tint(leftBlue)
                } else {
                    layout {
                        Button {
                            stop()
                            if !playing { audio.playSoundprint(record) }
                        } label: {
                            Label(playing ? "Stop" : "Replay", systemImage: playing ? "stop.fill" : "play.fill")
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }
                        Button { share(record) } label: {
                            Label("Share card", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }
                    }.buttonStyle(.bordered).tint(leftBlue)
                    Label(audio.status, systemImage: "headphones").font(.subheadline)
                    Text("Replay shortens long gaps and plays up to \(SoundprintAudio.limit) cues. The image card omits dates and places.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Triggered cues · \(record.events.count)").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(record.events.indices, id: \.self) { index in
                        let event = record.events[index]
                        layout {
                            Text(clock(event.offset)).monospacedDigit()
                            Label(event.cue.name, systemImage: event.cue.symbol).foregroundStyle(color(for: event.cue))
                        }.accessibilityElement(children: .combine)
                    }
                }
            }.padding(20)
        }
        .background(midnight.ignoresSafeArea())
        .navigationTitle(record.isSimulation ? "Rehearsal Soundprint" : "Walk Soundprint")
        .toolbar {
            Button(record.isSimulation ? "Delete rehearsal" : "Delete walk", systemImage: "trash", role: .destructive) {
                confirmingDelete = true
            }
        }
        .onDisappear { stop() }
        .alert(record.isSimulation ? "Delete this rehearsal?" : "Delete this walk?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                stop()
                path.removeAll()
                history.delete(record.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This can’t be undone.") }
        .alert("Couldn’t create the image card.", isPresented: $renderFailed) {}
        .sheet(item: $card) { $0 }
    }

    private func stop() {
        if audio.playingSoundprint != nil { audio.stop("Soundprint stopped.") }
    }

    private var legend: some View {
        HStack {
            Text("↑ Left").foregroundStyle(leftBlue)
            Spacer()
            Text("↕ Center").foregroundStyle(.mint)
            Spacer()
            Text("↓ Right").foregroundStyle(rightOrange)
        }
    }

    private func share(_ record: WalkRecord) {
        stop()
        let count = record.events.count
        let artwork = VStack(alignment: .leading, spacing: 12) {
            Label("AirCompass", systemImage: "location.north.circle.fill")
                .font(.system(size: 18, weight: .bold)).foregroundStyle(leftBlue)
            Text("Soundprint").font(.system(size: 46, weight: .bold, design: .rounded))
            Text(record.isSimulation ? "REHEARSAL  /  VIRTUAL TIME" : "WALK  /  ACTIVE TIME")
                .tracking(1.5).foregroundStyle(.white.opacity(0.75))
            SoundprintTimeline(events: record.events, duration: record.activeDuration).frame(height: 148)
            legend
            Divider().overlay(.white.opacity(0.28))
            HStack {
                Text(clock(record.activeDuration))
                Spacer()
                Text(record.truncated ? "First \(count) cues" : count == 1 ? "1 cue" : "\(count) cues")
            }.font(.system(size: 20, weight: .bold, design: .rounded))
            Text("Longest cue-free stretch · \(clock(record.longestQuiet))")
        }
        .font(.system(size: 13, weight: .medium, design: .monospaced))
        .padding(26).frame(width: 360, height: 450)
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [Color(red: 0.10, green: 0.24, blue: 0.36), midnight,
                                    Color(red: 0.22, green: 0.14, blue: 0.21)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            ForEach(1...6, id: \.self) { ring in
                Circle().stroke(.white.opacity(0.08), lineWidth: 0.75)
                    .frame(width: CGFloat(ring * 54), height: CGFloat(ring * 54))
                    .offset(x: 116, y: -164)
            }
        }
        .clipped()
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: artwork)
        renderer.scale = 3
        guard let pixels = renderer.cgImage else { renderFailed = true; return }
        card = ShareCard(image: UIImage(cgImage: pixels))
    }
}

private struct ShareCard: Identifiable, UIViewControllerRepresentable {
    let id = UUID()
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// Above the rail is the left channel, below is right. Centered cues span both.
private struct SoundprintTimeline: View {
    let events: [WalkEvent]
    let duration: TimeInterval

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            let span = max(0, size.width - 24)
            func bar(_ x: CGFloat, _ top: CGFloat, _ bottom: CGFloat, _ width: CGFloat, _ tint: Color) {
                let rect = CGRect(x: x - width / 2, y: top, width: width, height: bottom - top)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(tint))
            }
            for tick in 0...48 {
                let h: CGFloat = tick.isMultiple(of: 6) ? 5 : 1.5
                bar(12 + span * CGFloat(tick) / 48, mid - h, mid + h, 1, .white.opacity(0.45))
            }
            for event in events {
                let x = 12 + span * (duration > 0 ? min(1, max(0, event.offset / duration)) : 0)
                let (up, down): (CGFloat, CGFloat) = switch event.cue {
                case .leftAhead: (0.56, 0.08)
                case .leftNow: (0.94, 0.08)
                case .rightAhead: (0.08, 0.56)
                case .rightNow: (0.08, 0.94)
                case .uTurn, .wrongWay, .arrival: (0.66, 0.66)
                }
                for i in -3...3 {
                    let weight = 1 / CGFloat(1 + abs(i))
                    bar(x + CGFloat(i) * 3, mid - up * mid * weight, mid + down * mid * weight,
                        2.2, color(for: event.cue).opacity(Double(weight.squareRoot())))
                }
            }
        }.accessibilityHidden(true)
    }
}
