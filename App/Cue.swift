import AVFoundation

enum CueOutput: Equatable {
    case stereo, pitch, unavailable

    static func select(headphones: Bool, handsFree: Bool, channels: Int, monoAudio: Bool,
                       shortPrompts: Bool, promptsAllowed: Bool, replay: Bool) -> Self {
        guard headphones, channels > 0, promptsAllowed else { return .unavailable }
        if handsFree || shortPrompts {
            guard !replay else { return .unavailable }
            if handsFree || channels == 1 || monoAudio { return .pitch }
        }
        return channels >= 2 && !monoAudio ? .stereo : .unavailable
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
