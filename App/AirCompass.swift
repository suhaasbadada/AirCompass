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
    @State private var selected = Cue.leftAhead

    private func tint(_ cue: Cue) -> Color {
        switch cue {
        case .leftAhead, .leftNow: Color(red: 0.46, green: 0.79, blue: 1)
        case .rightAhead, .rightNow: Color(red: 1, green: 0.67, blue: 0.46)
        case .uTurn: .cyan
        case .wrongWay: .yellow
        case .arrival: .mint
        }
    }

    private func preview(_ cue: Cue, _ description: String? = nil) -> some View {
        Button {
            selected = cue
            audio.play(cue)
        } label: {
            VStack(spacing: 4) {
                Label(cue.name, systemImage: cue.symbol).font(.headline)
                if let description { Text(description).font(.subheadline) }
            }
            .padding(8).frame(maxWidth: .infinity, minHeight: 52)
            .background(tint(cue), in: RoundedRectangle(cornerRadius: 16))
            .foregroundStyle(.black)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Label("AirCompass", systemImage: "location.north.circle.fill")
                    .font(.title2.bold())
                Text("Headphone sound check · No GPS").foregroundStyle(.secondary)
                ZStack {
                    ForEach(1...3, id: \.self) { ring in
                        Circle().stroke(tint(selected).opacity(0.24)).padding(CGFloat(ring * 10))
                    }
                    Image(systemName: selected.symbol)
                        .font(.system(size: 44, weight: .bold)).foregroundStyle(tint(selected))
                }.frame(height: 140).accessibilityHidden(true)
                Text(selected.name).font(.title.bold())
                Text(audio.status).foregroundStyle(.secondary)
                Text("One pulse means ahead. Two mean turn now.")
                Text("On a mono call, listen for pitch: low left, high right.")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack { preview(.leftAhead); preview(.rightAhead) }
                HStack { preview(.leftNow); preview(.rightNow) }
                preview(.uTurn, "High–low–high · planned reversal")
                preview(.wrongWay, "Falling pair · check your route")
                preview(.arrival, "Soft rising chime · near the end")
            }.multilineTextAlignment(.center).padding(24)
        }
        .background(Color.walkBackground.ignoresSafeArea())
        .onAppear { audio.checkOutput() }
        .onDisappear { audio.stop("Sound check stopped.") }
    }
}
