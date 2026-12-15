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
    let muted: Bool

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
        case standard, simulation, pocketArrival

        static func walk(_ cue: Cue, simulation: Bool, pocketEnabled: Bool) -> Self {
            if simulation { return .simulation }
            return pocketEnabled && cue == .arrival ? .pocketArrival : .standard
        }
    }

    let id = UUID()
    let route: CueRoute
    let kind: Kind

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
    private var blockedRoute: CueRoute?
    private var queueStart = DispatchTime.now()

    var playingPocketArrival: Bool { current?.kind == .pocketArrival }

    mutating func mediaServices(available: Bool) {
        servicesAvailable = available
        stop()
    }

    mutating func stop(blockedOn route: CueRoute? = nil) {
        current = nil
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
        guard servicesAvailable, blockedRoute != route else { return false }
        let invalidated = invalidatedAt.map { $0 >= queueStart } ?? false
        if !invalidated, let current,
           current.canContinue(on: route, engineRunning: engineRunning, playerRunning: playerRunning) { return false }
        stop()
        return true
    }

    mutating func schedule(_ request: CuePlayback, at time: DispatchTime = .now()) -> Bool {
        guard servicesAvailable else { return false }
        if current == nil { queueStart = time }
        current = request
        blockedRoute = nil
        return true
    }

    mutating func finish(_ request: CuePlayback) -> Bool {
        guard current?.id == request.id else { return false }
        stop()
        return true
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
