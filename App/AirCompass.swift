import AVFoundation
import Combine
import SwiftUI
import UIKit

@main
struct AirCompass: App {
    @AppStorage("appearance") private var appearance = Appearance.system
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
                // Arrival stops location updates before publishing the last cue.
                if phase == .active || walk.pocketMode || walk.phase == .arrived {
                    audio.play(cue, enqueue: walk.simulation != nil)
                }
            }
            .onChange(of: phase) { _, state in
                if state == .active {
                    history.flushPending()
                } else {
                    if !walk.pocketMode { audio.stop("Audio paused.") }
                    walk.leaveForeground(background: state == .background)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                history.flushPending()
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
                .receive(on: RunLoop.main)) { event in
                let type = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if type == AVAudioSession.InterruptionType.ended.rawValue {
                    audio.checkOutput()
                } else {
                    audio.stop("iOS interrupted audio. The next cue will try again.")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: RunLoop.main)) { event in
                let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if reason != AVAudioSession.RouteChangeReason.categoryChange.rawValue {
                    audio.stop("Output changed. Check your headphones.")
                    audio.checkOutput()
                }
            }
        }
    }
}

@MainActor
final class CuePlayer: ObservableObject {
    @Published var status = "Connect headphones and try Sound check."
    private let pitchGuide = "Call audio · Low = left, high = right. No stereo positioning."
    @Published private(set) var playingSoundprint: UUID?
    private let session = AVAudioSession.sharedInstance()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var generation = 0

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Cue.format)
    }

    func stop(_ message: String) {
        generation += 1
        playingSoundprint = nil
        player.stop()
        engine.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        status = message
    }

    func checkOutput() {
        let outputs = session.currentRoute.outputs
        guard outputs.count == 1, let output = outputs.first, Self.supports(output) else {
            status = "Select your headphones as the audio output."
            return
        }
        if output.portType == .bluetoothHFP {
            status = pitchGuide
            return
        }
        if UIAccessibility.isMonoAudioEnabled {
            status = "Mono Audio is on. Stereo positioning is unavailable."
            return
        }
        status = "Output: \(output.portName). Verify stereo in Sound check."
    }

    private static func supports(_ output: AVAudioSessionPortDescription) -> Bool {
        [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .headphones].contains(output.portType)
    }

    func play(_ cue: Cue, enqueue: Bool = false) {
        play(enqueue: enqueue && playingSoundprint == nil, cue: cue) { try cue.buffer() }
    }

    func playSoundprint(_ record: WalkRecord) {
        play(enqueue: false, soundprint: record.id) { try SoundprintAudio.buffer(record.events) }
    }

    private func play(enqueue: Bool, cue: Cue? = nil, soundprint: UUID? = nil,
                      render: () throws -> AVAudioPCMBuffer) {
        generation += 1
        let request = generation
        // Simulation can cross two cue boundaries within a single sound.
        // Schedule in order on the same node, and let only the final buffer
        // deactivate the session. Manual previews still replace one another.
        if !enqueue { player.stop() }
        playingSoundprint = nil
        do {
            let buffer = try render()
            try session.setCategory(.playback, mode: cue == nil ? .default : .voicePrompt, options: .mixWithOthers)
            try session.setActive(true)
            let outputs = session.currentRoute.outputs
            guard outputs.count == 1, let output = outputs.first else {
                blocked("Select one headphone output.", cue: cue)
                return
            }
            let style = session.promptStyle
            let mode = CueOutput.select(headphones: Self.supports(output), handsFree: output.portType == .bluetoothHFP,
                                        channels: session.outputNumberOfChannels, monoAudio: UIAccessibility.isMonoAudioEnabled,
                                        shortPrompts: style == .short, promptsAllowed: style != .none, replay: cue == nil)
            switch mode {
            case .unavailable:
                let message = style == .none ? "iOS is suppressing prompts during microphone use."
                    : cue == nil ? "Replay needs stereo headphones outside a call."
                    : "Choose headphones for call audio or a stereo headphone output."
                blocked(message, cue: cue)
                return
            case .pitch: cue?.centerForCall(buffer)
            case .stereo: break
            }
            if !engine.isRunning { try engine.start() }
            let volume = UserDefaults.standard.object(forKey: "cueVolume") as? Double ?? 1
            player.volume = Float(min(1, max(0.1, volume)))
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == request else { return }
                    self.stop(mode == .pitch ? self.pitchGuide : "Ready for another cue.")
                }
            }
            if !player.isPlaying { player.play() }
            playingSoundprint = soundprint
            status = mode == .pitch ? pitchGuide : "Playing · \(output.portName)"
        } catch {
            blocked("iOS audio unavailable (\((error as NSError).code)).", cue: cue)
        }
    }

    private func blocked(_ message: String, cue: Cue?) {
        stop(cue.map { "\($0.name) · \(message)" } ?? message)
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
