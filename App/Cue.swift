import AVFoundation

enum CueOutput: Equatable {
    case stereo, pitch, unavailable(String)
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
    let id = UUID()
    let route: CueRoute
    let simulation: Bool

    func canContinue(on current: CueRoute, engineRunning: Bool, disconnected: Bool = false) -> Bool {
        // A rapid disconnect/reconnect can report the original UID again.
        !disconnected && engineRunning && route == current
    }

    // Only consecutive simulation cues may share a queue. Never restart a
    // stopped node: its scheduled buffers can belong to a previous route.
    func canAppend(_ next: CuePlayback, engineRunning: Bool, playerRunning: Bool) -> Bool {
        simulation && next.simulation && playerRunning && canContinue(on: next.route, engineRunning: engineRunning)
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
