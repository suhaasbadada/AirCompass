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
                .map { $0 == 0 ? DispatchTime.now() : nil }
                .receive(on: DispatchQueue.main)) { invalidatedAt in
                audio.checkOutput(invalidatedAt: invalidatedAt)
            }
        }
    }
}

@MainActor
final class CuePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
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
    private var graph: CueGraph?
    private var nativePlayer: AVAudioPlayer?
    @Published private(set) var referenceResult = "Not tested"
    @Published private(set) var cueResult = "Not tested"
    @Published private(set) var outputSummary = ""
    private var attempt = ""
    private var started = DispatchTime.now()
    private var timeout: Task<Void, Never>?
    var referencePlaying: Bool { playback.current?.kind == .reference }
    var previewBusy: Bool { playback.current?.kind == .preview && !playback.holdingPreview }

    private var volume: Double {
        min(1, max(0.1, UserDefaults.standard.object(forKey: "cueVolume") as? Double ?? 1))
    }

    // Only route classes and numeric settings. Keep the last two outcomes
    // in memory across idle notifications and tab changes.
    private func describeOutput() -> String {
        let current = output
        let route = current.route
        let port = route.headphoneID == nil ? "No headphone output" :
            route.handsFree ? "Hands-free" : current.bluetooth ? "Bluetooth" : "Wired"
        let prompts = !route.promptsAllowed ? "off" : route.shortPrompts ? "short" : "normal"
        return "\(port) · \(route.channels) ch · \(Int(route.sampleRate)) Hz · prompts \(prompts)\n" +
            "Media \(Int((session.outputVolume * 100).rounded()))% · Cue \(Int((volume * 100).rounded()))%"
    }

    private func beginAttempt(_ label: String, level: String) {
        started = .now()
        let mode = session.mode == .voicePrompt ? "voice prompt" : "media"
        attempt = "\(label) · \(mode) · \(level)"
        outputSummary = describeOutput()
    }

    private func report(_ kind: CuePlayback.Kind, _ result: String) {
        let elapsed = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        let text = "\(attempt)\n\(result) · \(elapsed) ms"
        if kind == .reference { referenceResult = text } else { cueResult = text }
    }

    private func expectCompletion(_ request: CuePlayback, seconds: Double) {
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.playback.awaitingCompletion(of: request) else { return }
            self.stop("Playback timed out. Reconnect headphones and retry.")
        }
    }

    private func tearDownGraph() {
        timeout?.cancel()
        timeout = nil
        nativePlayer?.delegate = nil
        nativePlayer?.stop()
        nativePlayer = nil
        let old = graph
        graph = nil
        playingSoundprint = nil
        old?.stop()
        if sessionActive {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }

    func stop(_ message: String) {
        if let current = playback.current, !playback.holdingPreview { report(current.kind, message) }
        playback.stop()
        tearDownGraph()
        status = message
    }

    private var output: (route: CueRoute, name: String, bluetooth: Bool) {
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
        let bluetooth = port?.portType == .bluetoothA2DP || port?.portType == .bluetoothLE
        return (route, bluetooth ? "Bluetooth" : "Headphones", bluetooth)
    }

    func checkOutput(invalidatedAt: DispatchTime? = nil) {
        guard playback.servicesAvailable else {
            status = restarting
            outputSummary = restarting
            return
        }
        outputSummary = describeOutput()
        var current = output
        let interrupted = playback.holdingPreview ? nil : playback.current
        let engineUp = nativePlayer != nil || graph?.engine.isRunning == true
        let playerUp = nativePlayer?.isPlaying ?? (graph?.player.isPlaying == true)
        guard playback.refresh(on: current.route, engineRunning: engineUp,
                               playerRunning: playerUp, invalidatedAt: invalidatedAt) else { return }
        if graph != nil || nativePlayer != nil {
            let observed = current.route
            if let interrupted {
                report(interrupted.kind, !engineUp ? "Engine stopped" : !playerUp ? "Player stopped" :
                        observed != interrupted.route ? "Route changed" : "Output interrupted")
            }
            tearDownGraph()
            current = output
            if interrupted != nil && observed.sameOutput(as: current.route) && current.route.headphoneID != nil,
               current.route.output(replay: false) == .stereo {
                playback.stop(blockedOn: current.route)
                status = "Playback stopped. Check your headphones and tap a sound to retry."
                return
            }
        }
        switch current.route.output(replay: false) {
        case .unavailable(let message): status = message
        case .pitch: status = pitchGuide
        case .stereo: status = "Stereo output · \(current.name)"
        }
    }

    func configurationChanged(_ engine: AVAudioEngine?) {
        guard let graph, graph.engine === engine else { return }
        checkOutput()
    }

    func interrupted(at time: DispatchTime) {
        let active = playback.holdingPreview ? nil : playback.current
        guard playback.interrupt(at: time) else { return }
        if let active { report(active.kind, "Session interrupted") }
        // iOS has deactivated the session. An end event isn't guaranteed;
        // only a fresh cue may attempt activation, including during a call.
        sessionActive = false
        tearDownGraph()
        status = "Audio interrupted. Check your headphones. The next cue will try again."
        if playback.servicesAvailable && output.route.headphoneID == nil { checkOutput() }
    }

    func mediaServices(available: Bool) {
        if let active = playback.current, !playback.holdingPreview { report(active.kind, "Media services reset") }
        playback.mediaServices(available: available)
        sessionActive = false
        timeout?.cancel()
        nativePlayer = nil
        graph = nil
        playingSoundprint = nil
        checkOutput()
    }

    func play(_ cue: Cue, kind: CuePlayback.Kind = .preview) {
        if let nativePlayer, nativePlayer.isPlaying {
            if kind == .simulation, playback.enqueueSimulation(cue, on: output.route) { return }
            if kind == .preview && previewBusy && playback.current?.route == output.route { return }
        }
        play(kind: kind, cue: cue) { try cue.buffer() }
    }

    func playSoundprint(_ record: WalkRecord) {
        playExcerpt(record.events, id: record.id)
    }

    func playExcerpt(_ events: [WalkEvent], id: UUID) {
        play(kind: .standard, soundprint: id) { try SoundprintAudio.buffer(events) }
    }

    func playReference() {
        guard playback.servicesAvailable else { referenceResult = restarting; return }
        if referencePlaying { stop("Reference stopped."); return }
        if graph != nil || nativePlayer != nil { stop("Preview stopped.") }
        do {
            try activate(media: true)
            beginAttempt("Native 600 Hz", level: "−18 dBFS")
            let route = output.route
            if case .unavailable(let message) = route.output(replay: true) {
                return blocked(message, cue: nil, referenceTest: true)
            }
            try playNative(HeadphoneWave.reference(), request: CuePlayback(route: route, kind: .reference), cue: nil)
        } catch {
            let stage = sessionStep.isEmpty ? "WAV decode" : sessionStep
            attempt = "Native · \(stage)"
            started = .now()
            blocked("\(stage) failed (\((error as NSError).code)).", cue: nil, referenceTest: true)
        }
    }

    private func playNative(_ data: Data, request: CuePlayback, cue: Cue?) throws {
        let test = request.kind == .reference
        let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
        nativePlayer = player
        player.delegate = self
        player.volume = test ? 1 : Float(volume)
        guard player.prepareToPlay() else {
            return blocked("Native player could not prepare.", cue: cue, referenceTest: test)
        }
        let actual = output.route
        guard actual.useMediaMode, let ready = request.afterStartup(on: actual), playback.schedule(ready) else {
            return blocked(changed, cue: cue, referenceTest: test)
        }
        guard player.play() else {
            return blocked("Native player could not start.", cue: cue, referenceTest: test)
        }
        status = "Playing · \(cue?.name ?? "Reference tone")"
        report(ready.kind, "Native player started")
        expectCompletion(ready, seconds: player.duration + 2)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard nativePlayer === player, let current = playback.current else { return }
        report(current.kind, flag ? "Native playback finished" : "Native playback failed")
        if flag, UIApplication.shared.applicationState == .active,
           let next = playback.nextSimulation(after: current, on: output.route) {
            do {
                let buffer = try next.buffer()
                beginAttempt(next.name, level: CueGraph.level(buffer, volume: Float(volume)))
                try playNative(HeadphoneWave.cue(buffer), request: current, cue: next)
            } catch {
                blocked("Native cue failed (\((error as NSError).code)).", cue: next)
            }
            return
        }
        playback.stop()
        tearDownGraph()
        checkOutput()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard nativePlayer === player else { return }
        blocked("Native decode failed (\((error as NSError?)?.code ?? 0)).", cue: nil, referenceTest: referencePlaying)
    }

    private var sessionStep = ""
    private func activate(media: Bool) throws {
        sessionStep = media ? "Media category" : "Voice prompt category"
        try session.setCategory(.playback, mode: media ? .default : .voicePrompt, options: .mixWithOthers)
        sessionStep = "Disconnect protection"
        try session.setPrefersInterruptionOnRouteDisconnect(true)
        sessionStep = "Activation"
        try session.setActive(true)
        sessionActive = true
        sessionStep = ""
    }

    private func prepare(kind: CuePlayback.Kind, replay: Bool) throws -> CuePlayback? {
        if nativePlayer != nil { stop("Playback stopped.") }
        if let graph {
            let current = output
            let next = CuePlayback(route: current.route, kind: kind)
            if kind == .preview {
                switch playback.previewAction(on: current.route, engineRunning: graph.engine.isRunning,
                                              playerRunning: graph.player.isPlaying) {
                case .busy: return nil
                case .reuse: return next
                case .replace: break
                }
            }
            if let tail = playback.current,
               tail.canAppend(next, engineRunning: graph.engine.isRunning, playerRunning: graph.player.isPlaying) {
                return next
            }
            playback.stop()
            tearDownGraph()
        }
        let media = replay || output.route.useMediaMode
        try activate(media: media)
        if !replay && !media && output.route.useMediaMode {
            try activate(media: true)
        }
        return CuePlayback(route: output.route, kind: kind)
    }

    private func play(kind: CuePlayback.Kind, cue: Cue? = nil, soundprint: UUID? = nil,
                      render: () throws -> AVAudioPCMBuffer) {
        guard playback.servicesAvailable else {
            blocked(restarting, cue: cue)
            return
        }
        let label = cue?.name ?? "Replay"
        var stage = "PCM render"
        sessionStep = ""
        do {
            let buffer = try render()
            guard let prepared = try prepare(kind: kind, replay: cue == nil) else { return }
            beginAttempt(label, level: CueGraph.level(buffer, volume: Float(volume)))
            let mode = prepared.route.output(replay: cue == nil)
            switch mode {
            case .unavailable(let message):
                blocked(message, cue: cue)
                return
            case .pitch: cue?.centerForCall(buffer)
            case .stereo:
                if let cue, prepared.route.useMediaMode, graph == nil {
                    stage = "Native cue"
                    try playNative(HeadphoneWave.cue(buffer), request: prepared, cue: cue)
                    return
                }
            }
            let appending = graph != nil
            stage = "Engine setup"
            let active = try graph ?? CueGraph()
            if !appending {
                graph = active
                stage = "Engine start"
                try active.engine.start()
            }
            let current = output
            guard let request = appending ? prepared : prepared.afterStartup(on: current.route) else {
                return blocked(changed, cue: cue)
            }
            let player = active.player
            func stillValid() -> Bool {
                request.canContinue(on: output.route, engineRunning: active.engine.isRunning,
                                    playerRunning: !appending || player.isPlaying)
            }
            guard stillValid(), playback.schedule(request) else { return blocked(changed, cue: cue) }
            let coldBluetooth = !appending && current.bluetooth && mode == .stereo && !current.route.shortPrompts
            stage = "Scheduling"
            try active.schedule(buffer, coldBluetooth: coldBluetooth, volume: volume) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playback.current?.id == request.id else { return }
                    guard self.graph?.engine.isRunning == true, self.graph?.player.isPlaying == true else {
                        self.checkOutput()
                        return
                    }
                    self.timeout?.cancel()
                    self.report(request.kind, "Playback callback")
                    if self.playback.holdPreview(request) {
                        self.status = "\(cue?.name ?? "Preview") · \(current.name)"
                        // Keep only a completed manual preview warm. A new
                        // request owns a new ID, so this expiry can't stop it.
                        try? await Task.sleep(for: .milliseconds(1500))
                    }
                    guard self.playback.finish(request) else { return }
                    self.tearDownGraph()
                    self.checkOutput()
                }
            }
            guard stillValid() else { return blocked(changed, cue: cue) }
            stage = "Player start"
            if !appending { try active.startPlayer() }
            report(kind, "Engine started")
            if kind == .preview { expectCompletion(request, seconds: 3) }
            playingSoundprint = soundprint
            status = mode == .pitch ? pitchGuide : "Playing · \(cue?.name ?? current.name)"
        } catch {
            let failure = sessionStep.isEmpty ? stage : sessionStep
            started = .now()
            attempt = label
            blocked("\(failure) failed (\((error as NSError).code)). Reconnect headphones and retry.", cue: cue)
        }
    }

    private func blocked(_ message: String, cue: Cue?, referenceTest: Bool = false) {
        let route = playback.servicesAvailable ? output.route : nil
        let reason: String
        if case .unavailable(let advice) = route?.output(replay: cue == nil) {
            reason = advice
        } else {
            reason = message
        }
        report(referenceTest ? .reference : .standard, message)
        playback.stop()
        tearDownGraph()
        // Deactivation can restore an apparently healthy idle route. Associate
        // the failure with that snapshot so it survives delayed notifications.
        if playback.servicesAvailable { playback.stop(blockedOn: output.route) }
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
        .disabled(audio.previewBusy || audio.referencePlaying)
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
                    Button(action: audio.playReference) {
                        Label(audio.referencePlaying ? "Stop reference" : "Play reference tone",
                              systemImage: audio.referencePlaying ? "stop.fill" : "speaker.wave.2.fill")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(audio.outputSummary)
                        Text("Reference: \(audio.referenceResult)")
                        Text("Cue: \(audio.cueResult)")
                    }
                    .font(.footnote.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
                } footer: {
                    Text("One steady tone in both ears. Uses media volume, not Cue volume. Then try Left now below.")
                }
                Section {
                    preview(.leftAhead, "Low · Single pulse")
                    preview(.rightAhead, "High · Single pulse")
                    preview(.leftNow, "Low · Double pulse")
                    preview(.rightNow, "High · Double pulse")
                } header: {
                    Label(audio.status, systemImage: "headphones")
                        .font(.subheadline).textCase(nil)
                        .padding(.bottom, 8)
                    Text("Tap a sound to play it.").textCase(nil)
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
