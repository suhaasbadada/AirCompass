import AVFoundation
import Combine
import SwiftUI
import UIKit

@main
struct AirCompass: App {
    @StateObject private var audio = CuePlayer()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            TabView {
                WalkView().tabItem { Label("Walk", systemImage: "figure.walk") }
                SoundLab().tabItem { Label("Sound check", systemImage: "headphones") }
            }
            .environmentObject(audio)
            .preferredColorScheme(.dark)
            .onChange(of: phase) { _, state in
                if state != .active { audio.stop("Audio paused.") }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                audio.stop("Audio interrupted. Check your headphones.")
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
                let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if reason != AVAudioSession.RouteChangeReason.categoryChange.rawValue {
                    audio.stop("Output changed. Check your headphones.")
                }
            }
        }
    }
}

@MainActor
final class CuePlayer: ObservableObject {
    @Published var status = "Connect stereo headphones and try Sound check."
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
        player.stop()
        engine.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        status = message
    }

    func checkOutput() {
        let outputs = session.currentRoute.outputs
        guard outputs.count == 1, let output = outputs.first,
              Self.supports(output), !UIAccessibility.isMonoAudioEnabled else {
            status = "Select stereo headphones and turn off Mono Audio for cues."
            return
        }
        status = "Output: \(output.portName). Verify stereo in Sound check."
    }

    private static func supports(_ output: AVAudioSessionPortDescription) -> Bool {
        [.bluetoothA2DP, .bluetoothLE, .headphones].contains(output.portType)
    }

    func play(_ side: Side, now: Bool) {
        generation += 1
        let request = generation
        player.stop()
        do {
            try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
            try session.setActive(true)
            let outputs = session.currentRoute.outputs
            guard outputs.count == 1, let output = outputs.first, Self.supports(output),
                  session.outputNumberOfChannels >= 2, !UIAccessibility.isMonoAudioEnabled else {
                stop("Select stereo headphones and check your audio settings.")
                return
            }
            guard session.promptStyle != .none else {
                stop("Prompts unavailable. Try again later.")
                return
            }
            if !engine.isRunning { try engine.start() }
            let buffer = try Cue.buffer(side, now: now)
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == request else { return }
                    self.stop("Ready for another cue.")
                }
            }
            player.play()
            status = "Playing · \(output.portName)"
        } catch {
            stop("Audio unavailable. Check your output and try again.")
        }
    }
}

struct SoundLab: View {
    @EnvironmentObject private var audio: CuePlayer
    @State private var side = Side.left
    @State private var now = false

    private func tint(_ side: Side) -> Color {
        side == .left ? Color(red: 0.46, green: 0.79, blue: 1) : Color(red: 1, green: 0.67, blue: 0.46)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Label("AirCompass", systemImage: "location.north.circle.fill")
                    .font(.title2.bold())
                Text("Stereo sound check · No GPS").foregroundStyle(.secondary)
                ZStack {
                    ForEach(1...3, id: \.self) { ring in
                        Circle().stroke(tint(side).opacity(0.24)).padding(CGFloat(ring * 18))
                    }
                    Image(systemName: side == .left ? "arrow.turn.up.left" : "arrow.turn.up.right")
                        .font(.system(size: 68, weight: .bold)).foregroundStyle(tint(side))
                }.frame(height: 238).accessibilityHidden(true)
                Text("\(side.name) \(now ? "now" : "ahead")").font(.largeTitle.bold())
                Text("One pulse means ahead. Two mean turn now.")
                ForEach([false, true], id: \.self) { immediate in
                    HStack(spacing: 12) {
                        ForEach(Side.allCases, id: \.rawValue) { direction in
                            Button {
                                side = direction
                                now = immediate
                                audio.play(direction, now: immediate)
                            } label: {
                                Text("\(direction.name) \(immediate ? "now" : "ahead")")
                                    .font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                                    .background(tint(direction), in: RoundedRectangle(cornerRadius: 16))
                                    .foregroundStyle(.black)
                            }
                        }
                    }
                }
                Text(audio.status).foregroundStyle(.secondary)
            }.multilineTextAlignment(.center).padding(24)
        }
        .background(Color(red: 0.063, green: 0.094, blue: 0.176).ignoresSafeArea())
        .onAppear { audio.checkOutput() }
        .onDisappear { audio.stop("Sound check stopped.") }
    }
}
