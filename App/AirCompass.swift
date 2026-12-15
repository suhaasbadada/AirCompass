import AVFoundation
import Combine
import SwiftUI
import UIKit

@main
struct AirCompass: App {
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage("pocketMode") private var pocketEnabled = false
    @StateObject private var audio = CuePlayer()
    @StateObject private var history: WalkHistory
    @StateObject private var walk: WalkSession
    @Environment(\.scenePhase) private var phase

    init() {
        let history = WalkHistory()
        _history = StateObject(wrappedValue: history)
        _walk = StateObject(wrappedValue: WalkSession(history: history))
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                WalkView(session: walk).tabItem { Label("Walk", systemImage: "figure.walk") }
                SoundLab().tabItem { Label("Sound check", systemImage: "headphones") }
                HistoryView().tabItem { Label("History", systemImage: "waveform") }
                SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .environmentObject(audio)
            .environmentObject(history)
            .preferredColorScheme(appearance.scheme)
            .onReceive(walk.cues) { cue in
                // Arrival ends walk.pocketMode before publishing the last cue.
                let kind = CuePlayback.Kind.walk(cue, simulation: walk.simulation != nil, pocketEnabled: pocketEnabled)
                if phase == .active || walk.pocketMode || kind == .pocketArrival {
                    audio.play(cue, kind: kind)
                }
            }
            .onChange(of: phase) { _, state in
                if state == .active {
                    history.flushPending()
                    audio.checkOutput()
                } else {
                    if !walk.pocketMode && !audio.playingPocketArrival { audio.stop("Audio paused.") }
                    walk.leaveForeground(background: state == .background)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                history.flushPending()
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
                .map { event -> DispatchTime? in
                    let type = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    return type == AVAudioSession.InterruptionType.ended.rawValue ? nil : .now()
                }.receive(on: DispatchQueue.main)) { beganAt in
                if let beganAt {
                    audio.interrupted(at: beganAt)
                } else {
                    audio.checkOutput()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .map { event -> DispatchTime? in
                    let raw = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init)
                    return reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory ? .now() : nil
                }.receive(on: DispatchQueue.main)) { invalidatedAt in
                audio.checkOutput(invalidatedAt: invalidatedAt)
            }
            .onReceive(NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange)
                .receive(on: DispatchQueue.main)) { event in
                audio.configurationChanged(event.object as? AVAudioEngine)
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereLostNotification)
                .receive(on: DispatchQueue.main)) { _ in
                audio.mediaServices(available: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
                .receive(on: DispatchQueue.main)) { _ in
                audio.mediaServices(available: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.monoAudioStatusDidChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in
                audio.checkOutput()
            }
            .onReceive(AVAudioSession.sharedInstance().publisher(for: \.promptStyle, options: .new)
                .map { $0 == .none ? DispatchTime.now() : nil }
                .receive(on: DispatchQueue.main)) { invalidatedAt in
                audio.checkOutput(invalidatedAt: invalidatedAt)
            }
            .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume, options: .new)
                .map { $0 == 0 }.removeDuplicates().map { $0 ? DispatchTime.now() : nil }
                .receive(on: DispatchQueue.main)) { invalidatedAt in
                audio.checkOutput(invalidatedAt: invalidatedAt)
            }
        }
    }
}

@MainActor
final class CuePlayer: ObservableObject {
    @Published private(set) var status = "Connect headphones and try Sound check."
    private let pitchGuide = "Call audio · Low = left, high = right. No stereo positioning."
    private let restarting = "iOS audio is restarting. Try Sound check in a moment."
    private let changed = "Output changed. Select your headphones and try Sound check."
    @Published private(set) var playingSoundprint: UUID?
    private let session = AVAudioSession.sharedInstance()
    private var playback = CuePlaybackState()
    var playingPocketArrival: Bool { playback.playingPocketArrival }
    var needsAudioCheck: Bool {
        guard playback.servicesAvailable else { return true }
        if case .unavailable = output.route.output(replay: false) { return true }
        return false
    }
    private var sessionActive = false
    private var graph: Graph?

    // Construct only after activation, with the current hardware format.
    // Discard the entire graph on disconnect, interruption or media reset.
    private final class Graph {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()

        init() {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: Cue.format)
        }
    }

    private func tearDownGraph() {
        let old = graph
        graph = nil
        playingSoundprint = nil
        old?.player.stop()
        old?.engine.stop()
        if sessionActive {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }

    func stop(_ message: String) {
        playback.stop()
        tearDownGraph()
        status = message
    }

    private var output: (route: CueRoute, name: String) {
        let outputs = session.currentRoute.outputs
        let port = outputs.count == 1 ? outputs.first : nil
        let id = port.flatMap { output -> String? in
            guard [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .headphones].contains(output.portType) else { return nil }
            return "\(output.portType.rawValue):\(output.uid)"
        }
        let style = session.promptStyle
        let route = CueRoute(headphoneID: id, handsFree: port?.portType == .bluetoothHFP,
                             channels: session.outputNumberOfChannels, sampleRate: session.sampleRate,
                             monoAudio: UIAccessibility.isMonoAudioEnabled, shortPrompts: style == .short,
                             promptsAllowed: style != .none, muted: session.outputVolume == 0)
        return (route, port?.portName ?? "Headphones")
    }

    func checkOutput(invalidatedAt: DispatchTime? = nil) {
        guard playback.servicesAvailable else {
            status = restarting
            return
        }
        var current = output
        guard playback.refresh(on: current.route, engineRunning: graph?.engine.isRunning == true,
                               playerRunning: graph?.player.isPlaying == true, invalidatedAt: invalidatedAt) else { return }
        if graph != nil {
            tearDownGraph()
            current = output
        }
        switch current.route.output(replay: false) {
        case .unavailable(let message): status = message
        case .pitch: status = pitchGuide
        case .stereo: status = "Output: \(current.name). Verify stereo in Sound check."
        }
    }

    func configurationChanged(_ engine: AVAudioEngine?) {
        guard let graph, graph.engine === engine else { return }
        checkOutput()
    }

    func interrupted(at time: DispatchTime) {
        guard playback.interrupt(at: time) else { return }
        // iOS has deactivated the session. An end event isn't guaranteed;
        // only a fresh cue may attempt activation, including during a call.
        sessionActive = false
        tearDownGraph()
        status = "Audio interrupted. Check your headphones. The next cue will try again."
        if playback.servicesAvailable && output.route.headphoneID == nil { checkOutput() }
    }

    func mediaServices(available: Bool) {
        playback.mediaServices(available: available)
        sessionActive = false
        graph = nil
        playingSoundprint = nil
        checkOutput()
    }

    func play(_ cue: Cue, kind: CuePlayback.Kind = .standard) {
        play(kind: kind, cue: cue) { try cue.buffer() }
    }

    func playSoundprint(_ record: WalkRecord) {
        playExcerpt(record.events, id: record.id)
    }

    func playExcerpt(_ events: [WalkEvent], id: UUID) {
        play(kind: .standard, soundprint: id) { try SoundprintAudio.buffer(events) }
    }

    private func prepare(kind: CuePlayback.Kind, replay: Bool) throws -> (request: CuePlayback, name: String) {
        if let graph {
            let current = output
            let next = CuePlayback(route: current.route, kind: kind)
            if let tail = playback.current,
               tail.canAppend(next, engineRunning: graph.engine.isRunning, playerRunning: graph.player.isPlaying) {
                return (next, current.name)
            }
            playback.stop()
            tearDownGraph()
        }
        try session.setCategory(.playback, mode: replay ? .default : .voicePrompt, options: .mixWithOthers)
        // Mixable prompts aren't Now Playing audio. Request a system
        // interruption on unplug before audio can fall back to speaker.
        try session.setPrefersInterruptionOnRouteDisconnect(true)
        try session.setActive(true)
        sessionActive = true
        let current = output
        return (CuePlayback(route: current.route, kind: kind), current.name)
    }

    private func play(kind: CuePlayback.Kind, cue: Cue? = nil, soundprint: UUID? = nil,
                      render: () throws -> AVAudioPCMBuffer) {
        guard playback.servicesAvailable else {
            blocked(restarting, cue: cue)
            return
        }
        do {
            let buffer = try render()
            let (request, name) = try prepare(kind: kind, replay: cue == nil)
            let mode = request.route.output(replay: cue == nil)
            switch mode {
            case .unavailable(let message):
                blocked(message, cue: cue)
                return
            case .pitch: cue?.centerForCall(buffer)
            case .stereo: break
            }
            let appending = graph != nil
            let active = graph ?? Graph()
            if !appending {
                graph = active
                try active.engine.start()
            }
            let player = active.player
            func stillValid() -> Bool {
                request.canContinue(on: output.route, engineRunning: active.engine.isRunning,
                                    playerRunning: !appending || player.isPlaying)
            }
            let volume = UserDefaults.standard.object(forKey: "cueVolume") as? Double ?? 1
            player.volume = Float(min(1, max(0.1, volume)))
            guard stillValid(), playback.schedule(request) else { return blocked(changed, cue: cue) }
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playback.finish(request) else { return }
                    self.tearDownGraph()
                    self.checkOutput()
                }
            }
            guard stillValid() else { return blocked(changed, cue: cue) }
            if !appending { player.play() }
            playingSoundprint = soundprint
            status = mode == .pitch ? pitchGuide : "Playing · \(name)"
        } catch {
            blocked("iOS audio unavailable (\((error as NSError).code)). Reconnect headphones and try Sound check.", cue: cue)
        }
    }

    private func blocked(_ message: String, cue: Cue?) {
        let route = playback.servicesAvailable ? output.route : nil
        let reason: String
        if case .unavailable(let advice) = route?.output(replay: cue == nil) {
            reason = advice
        } else {
            reason = message
        }
        playback.stop(blockedOn: route)
        tearDownGraph()
        status = cue.map { "\($0.name) · \(reason)" } ?? reason
        if cue != nil && UIApplication.shared.applicationState == .active {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }
}

struct SoundLab: View {
    @EnvironmentObject private var audio: CuePlayer
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selected: Cue?

    private func tint(_ cue: Cue) -> Color {
        switch cue {
        case .leftAhead, .leftNow: .leftInk
        case .rightAhead, .rightNow: .rightInk
        case .uTurn: .pink
        case .wrongWay: .secondary
        case .arrival: .mint
        }
    }

    private func preview(_ cue: Cue, _ description: String) -> some View {
        let active = selected == cue
        return Button {
            selected = cue
            audio.play(cue)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: cue.symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint(cue))
                    .frame(minWidth: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cue.name).font(.body.weight(.medium))
                    Text(description).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if typeSize <= .large {
                    CueWaveform(cue: cue)
                        .foregroundStyle(active ? tint(cue) : Color.secondary.opacity(0.45))
                }
                Image(systemName: "play.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(active ? tint(cue) : Color.secondary)
            }
            .multilineTextAlignment(.leading)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play \(cue.name)")
        .accessibilityHint(description)
        .accessibilityAddTraits(active ? .isSelected : [])
        .listRowBackground(active ? tint(cue).opacity(0.10) : Color(uiColor: .secondarySystemGroupedBackground))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 40 }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    preview(.leftAhead, "Low · Single pulse")
                    preview(.rightAhead, "High · Single pulse")
                    preview(.leftNow, "Low · Double pulse")
                    preview(.rightNow, "High · Double pulse")
                } header: {
                    Label(audio.status, systemImage: "headphones")
                        .font(.subheadline).textCase(nil)
                        .padding(.bottom, 8)
                } footer: {
                    Text("On a mono call, pitch tells you the direction: low for left, high for right.")
                }
                Section("Route alerts") {
                    preview(.uTurn, "High–low–high")
                    preview(.wrongWay, "Falling pair")
                    preview(.arrival, "Rising chime")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.walkBackground)
            .navigationTitle("Sound check")
        }
        .onAppear { audio.checkOutput() }
        .onDisappear { audio.stop("Sound check stopped.") }
    }
}

private struct CueWaveform: View {
    let cue: Cue

    // Cache only peak levels, sampled from the same audio the button plays.
    private static let peaks: [Cue: [CGFloat]] = {
        var result: [Cue: [CGFloat]] = [:]
        for cue in Cue.allCases {
            guard let buffer = try? cue.buffer(), let channels = buffer.floatChannelData else { continue }
            let frames = Int(buffer.frameLength)
            result[cue] = (0..<24).map { bar in
                var peak: Float = 0
                for frame in (bar * frames / 24)..<((bar + 1) * frames / 24) {
                    peak = max(peak, abs(channels[0][frame]), abs(channels[1][frame]))
                }
                return CGFloat(peak)
            }
        }
        return result
    }()

    var body: some View {
        Canvas { context, size in
            for (index, peak) in (Self.peaks[cue] ?? []).enumerated() {
                let height = max(2, min(size.height, peak * 180))
                let rect = CGRect(x: CGFloat(index) * 3, y: (size.height - height) / 2, width: 2, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .foreground)
            }
        }
        .frame(width: 71, height: 24)
        .accessibilityHidden(true)
    }
}
