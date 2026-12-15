import AVFoundation

enum Side: Int, CaseIterable {
    case left = 0, right = 1
    var name: String { self == .left ? "Left" : "Right" }
}

enum Cue {
    static let rate = Double(aircompass_sample_rate())
    static let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!

    enum RenderError: Error { case unavailable }

    static func buffer(_ side: Side, now: Bool) throws -> AVAudioPCMBuffer {
        let timing: UInt32 = now ? 1 : 0
        let frames = aircompass_frames(timing)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.floatChannelData,
              aircompass_render(UInt32(side.rawValue), timing, channels[0], channels[1],
                                buffer.frameCapacity) == frames else {
            throw RenderError.unavailable
        }
        buffer.frameLength = frames
        return buffer
    }
}
