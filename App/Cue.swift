import AVFoundation

enum CueOutput: Equatable {
    case stereo, pitch, unavailable(String)
}

// A standalone, in-memory WAV for the native player. No Rust, engine,
// microphone, stored audio or app volume setting is involved.
enum HeadphoneWave {
    static let rate = 48000
    static let peak = 0.125
    static let toneFrames = rate
    static let lead = rate / 4
    static let tail = rate / 10

    private static func header(frames: Int) -> Data {
        let size = frames * 4
        var data = Data(capacity: 44 + size)
        func write<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        write(UInt32(36 + size))
        data.append(contentsOf: "WAVEfmt ".utf8)
        write(UInt32(16))
        write(UInt16(1)) // linear PCM
        write(UInt16(2))
        write(UInt32(rate))
        write(UInt32(rate * 4))
        write(UInt16(4))
        write(UInt16(16))
        data.append(contentsOf: "data".utf8)
        write(UInt32(size))
        return data
    }

    static func reference() -> Data {
        var data = header(frames: lead + toneFrames + tail)
        data.append(Data(count: lead * 4))
        for frame in 0..<toneFrames {
            let ramp = min(1, Double(min(frame, toneFrames - 1 - frame)) / 960)
            let sine = sin(2 * Double.pi * 600 * Double(frame) / Double(rate))
            let sample = Int16(peak * Double(Int16.max) * ramp * sine).littleEndian
            withUnsafeBytes(of: sample) {
                data.append(contentsOf: $0)
                data.append(contentsOf: $0)
            }
        }
        data.append(Data(count: tail * 4))
        return data
    }

    // Interleave the original channels without normalizing or altering the
    // cue. AVAudioPlayer applies the same volume setting as the engine.
    static func cue(_ buffer: AVAudioPCMBuffer) throws -> Data {
        guard buffer.format == Cue.format, buffer.format.sampleRate == Double(rate),
              let channels = buffer.floatChannelData else { throw Cue.RenderError.unavailable }
        let frames = Int(buffer.frameLength)
        var data = header(frames: frames)
        var samples = [Int16](repeating: 0, count: 2 * frames)
        for channel in 0..<2 {
            for frame in 0..<frames {
                let sample = min(1, max(-1, channels[channel][frame]))
                samples[2 * frame + channel] = Int16((sample * Float(Int16.max)).rounded()).littleEndian
            }
        }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

// Compare the actual output, not just the route-change reason. Changing our
// own session category can post a notification without changing the output.
struct CueRoute: Equatable {
    let headphoneID: String?
    let handsFree: Bool
    let channels: Int
    let sampleRate: Double
    let monoAudio: Bool
    let shortPrompts: Bool
    let promptsAllowed: Bool
    let muted: Bool

    // Use normal media playback for normal stereo. Preserve short voice
    // prompts for calls and routes that haven't finished negotiating.
    var useMediaMode: Bool { output(replay: true) == .stereo }

    // Activation and engine startup can negotiate a different hardware rate.
    // The mixer converts our 48 kHz PCM. Only accept this before scheduling;
    // a running queue still requires an exact match, including the rate.
    func sameOutput(as other: Self) -> Bool {
        headphoneID == other.headphoneID && handsFree == other.handsFree &&
            channels == other.channels && (sampleRate > 0) == (other.sampleRate > 0) &&
            monoAudio == other.monoAudio && shortPrompts == other.shortPrompts &&
            promptsAllowed == other.promptsAllowed && muted == other.muted
    }

    func output(replay: Bool) -> CueOutput {
        guard headphoneID != nil else {
            return .unavailable("Connect headphones and select them in Control Center.")
        }
        guard channels > 0, sampleRate > 0 else {
            return .unavailable("Headphones aren’t ready. Reconnect and try Sound check.")
        }
        guard promptsAllowed else {
            return .unavailable("iOS has paused prompts. Try again after microphone use ends.")
        }
        guard !muted else {
            return .unavailable("Raise the headphone volume and try Sound check.")
        }
        if handsFree || shortPrompts {
            if replay { return .unavailable("Replay needs stereo headphones outside a call.") }
            if handsFree || channels == 1 || monoAudio { return .pitch }
        }
        if monoAudio { return .unavailable("For stereo cues, turn off Mono Audio in Accessibility → Audio & Visual.") }
        guard channels >= 2 else { return .unavailable("Select stereo headphones in Control Center.") }
        return .stereo
    }
}

struct CuePlayback {
    enum Kind {
        case standard, preview, reference, simulation, pocketArrival

        static func walk(_ cue: Cue, simulation: Bool, pocketEnabled: Bool) -> Self {
            if simulation { return .simulation }
            return pocketEnabled && cue == .arrival ? .pocketArrival : .standard
        }
    }

    let id = UUID()
    let route: CueRoute
    let kind: Kind

    func afterStartup(on actual: CueRoute) -> Self? {
        guard route.sameOutput(as: actual), actual.headphoneID != nil, actual.sampleRate > 0 else { return nil }
        return Self(route: actual, kind: kind)
    }

    func canContinue(on current: CueRoute, engineRunning: Bool, playerRunning: Bool) -> Bool {
        engineRunning && playerRunning && route == current
    }

    // Only consecutive simulation cues may share a queue. Never restart a
    // stopped node: its scheduled buffers can belong to a previous route.
    func canAppend(_ next: CuePlayback, engineRunning: Bool, playerRunning: Bool) -> Bool {
        kind == .simulation && next.kind == .simulation &&
            canContinue(on: next.route, engineRunning: engineRunning, playerRunning: playerRunning)
    }
}

// Only the tail buffer owns completion. Idle output observations may update
// feedback, but must never acquire ownership or restart a cancelled queue.
struct CuePlaybackState {
    private(set) var servicesAvailable = true
    private(set) var current: CuePlayback?
    private(set) var holdingPreview = false
    private var blockedRoute: CueRoute?
    private var queueStart = DispatchTime.now()
    private var pendingSimulation: [Cue] = []

    var playingPocketArrival: Bool { current?.kind == .pocketArrival }

    func awaitingCompletion(of request: CuePlayback) -> Bool {
        current?.id == request.id && !holdingPreview
    }

    // Only the accelerated simulator can emit another cue within a note.
    // A stop, interruption, or new route discards the entire pending queue.
    mutating func enqueueSimulation(_ cue: Cue, on route: CueRoute) -> Bool {
        guard current?.kind == .simulation, current?.route == route, route.useMediaMode else { return false }
        pendingSimulation.append(cue)
        return true
    }

    mutating func nextSimulation(after request: CuePlayback, on route: CueRoute) -> Cue? {
        guard current?.id == request.id, request.kind == .simulation, request.route == route,
              !pendingSimulation.isEmpty else { return nil }
        return pendingSimulation.removeFirst()
    }

    // A manual double tap must not cut a double pulse in half or queue a
    // surprise sound. Once fully played, reuse the still-running stereo graph.
    enum PreviewAction { case replace, busy, reuse }

    func previewAction(on route: CueRoute, engineRunning: Bool, playerRunning: Bool) -> PreviewAction {
        guard let current, current.kind == .preview,
              current.canContinue(on: route, engineRunning: engineRunning, playerRunning: playerRunning)
        else { return .replace }
        return holdingPreview ? .reuse : .busy
    }

    mutating func holdPreview(_ request: CuePlayback) -> Bool {
        guard current?.id == request.id, request.kind == .preview,
              request.route.output(replay: false) == .stereo, !request.route.shortPrompts else { return false }
        holdingPreview = true
        return true
    }

    mutating func mediaServices(available: Bool) {
        servicesAvailable = available
        stop()
    }

    mutating func stop(blockedOn route: CueRoute? = nil) {
        current = nil
        pendingSimulation.removeAll()
        holdingPreview = false
        blockedRoute = route
    }

    mutating func interrupt(at time: DispatchTime) -> Bool {
        guard current == nil || time >= queueStart else { return false }
        stop()
        return true
    }

    // A rapid disconnect/reconnect or brief suppression can leave an identical
    // snapshot. Only invalidate the queue that existed when the notification
    // was posted, not a fresh one started before main delivered it.
    mutating func refresh(on route: CueRoute, engineRunning: Bool, playerRunning: Bool,
                          invalidatedAt: DispatchTime? = nil) -> Bool {
        guard servicesAvailable, blockedRoute?.sameOutput(as: route) != true else { return false }
        let invalidated = invalidatedAt.map { $0 >= queueStart } ?? false
        if !invalidated, let current,
           current.canContinue(on: route, engineRunning: engineRunning, playerRunning: playerRunning) { return false }
        stop()
        return true
    }

    mutating func schedule(_ request: CuePlayback, at time: DispatchTime = .now()) -> Bool {
        guard servicesAvailable else { return false }
        if current == nil || holdingPreview { queueStart = time }
        current = request
        holdingPreview = false
        blockedRoute = nil
        return true
    }

    mutating func finish(_ request: CuePlayback) -> Bool {
        guard current?.id == request.id else { return false }
        stop()
        return true
    }
}

// The app and offline regression runner use the same player, mixer and timing.
final class CueGraph {
    let engine: AVAudioEngine
    let player = AVAudioPlayerNode()

    static func level(_ buffer: AVAudioPCMBuffer, volume: Float) -> String {
        guard let data = buffer.floatChannelData else { return "no PCM" }
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            for i in 0..<Int(buffer.frameLength) {
                peak = max(peak, abs(data[channel][i]))
            }
        }
        guard peak > 0, volume > 0 else { return "silent PCM" }
        return "\(Int((20 * log10(peak * volume)).rounded())) dBFS"
    }

    init(engine: AVAudioEngine = AVAudioEngine()) throws {
        self.engine = engine
        engine.attach(player)
        #if compiler(>=6.4)
        if #available(iOS 27, macOS 27, *) {
            try engine.connectNode(player, to: engine.mainMixerNode, format: Cue.format)
        } else {
            engine.connect(player, to: engine.mainMixerNode, format: Cue.format)
        }
        #else
        engine.connect(player, to: engine.mainMixerNode, format: Cue.format)
        #endif
    }

    func startPlayer() throws {
        #if compiler(>=6.4)
        if #available(iOS 27, macOS 27, *) {
            try player.playAudio()
        } else {
            player.play()
        }
        #else
        player.play()
        #endif
    }

    // A cold Bluetooth stream can miss the attack (almost all the energy
    // of an advance cue is in its first 100 ms). Feed silence through the
    // actual output, rather than sleeping before starting the stream.
    func schedule(_ buffer: AVAudioPCMBuffer, coldBluetooth: Bool, volume: Double,
                  completion: @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void) throws {
        player.volume = Float(min(1, max(0.1, volume)))
        // Offline rendering has no device clock for .dataPlayedBack.
        let callback: AVAudioPlayerNodeCompletionCallbackType = engine.isInManualRenderingMode ? .dataRendered : .dataPlayedBack
        let scheduled: AVAudioPCMBuffer
        if coldBluetooth {
            let lead = AVAudioFrameCount(Cue.rate * 0.22)
            let tail = AVAudioFrameCount(Cue.rate * 0.10)
            let frames = lead + buffer.frameLength + tail
            guard let guarded = AVAudioPCMBuffer(pcmFormat: Cue.format, frameCapacity: frames),
                  let dest = guarded.floatChannelData, let source = buffer.floatChannelData else {
                throw Cue.RenderError.unavailable
            }
            guarded.frameLength = frames
            for channel in 0..<2 {
                dest[channel].update(repeating: 0, count: Int(lead))
                dest[channel].advanced(by: Int(lead)).update(from: source[channel], count: Int(buffer.frameLength))
                dest[channel].advanced(by: Int(lead + buffer.frameLength)).update(repeating: 0, count: Int(tail))
            }
            scheduled = guarded
        } else {
            scheduled = buffer
        }
        player.scheduleBuffer(scheduled, completionCallbackType: callback, completionHandler: completion)
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}

enum Cue: UInt32, Codable, CaseIterable {
    // AIRCOMPASS_CUE_* in AirCompassRoute.h
    case leftAhead = 1, leftNow = 2, rightAhead = 3, rightNow = 4
    case uTurn = 5, wrongWay = 6, arrival = 7

    var name: String {
        switch self {
        case .leftAhead: "Left ahead"
        case .leftNow: "Left now"
        case .rightAhead: "Right ahead"
        case .rightNow: "Right now"
        case .uTurn: "U-turn ahead"
        case .wrongWay: "Walking back"
        case .arrival: "Arrived"
        }
    }

    var symbol: String {
        switch self {
        case .leftAhead, .leftNow: "arrow.turn.up.left"
        case .rightAhead, .rightNow: "arrow.turn.up.right"
        case .uTurn: "arrow.uturn.down"
        case .wrongWay: "exclamationmark.triangle.fill"
        case .arrival: "flag.checkered"
        }
    }

    static let rate = Double(aircompass_sample_rate())
    static let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    var duration: TimeInterval { Double(aircompass_frames(rawValue)) / Self.rate }

    enum RenderError: Error { case unavailable }

    // The Rust renderer attenuates the opposite ear. Copy the full-level
    // channel to both sides so a mono downmix keeps each note equally audible.
    func centerForCall(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength)
        switch self {
        case .leftAhead, .leftNow: channels[1].update(from: channels[0], count: count)
        case .rightAhead, .rightNow: channels[0].update(from: channels[1], count: count)
        default: break
        }
    }

    func buffer() throws -> AVAudioPCMBuffer {
        let frames = aircompass_frames(rawValue)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: frames),
              let channels = buffer.floatChannelData,
              aircompass_render(rawValue, channels[0], channels[1], buffer.frameCapacity) == frames else {
            throw RenderError.unavailable
        }
        buffer.frameLength = frames
        return buffer
    }
}
