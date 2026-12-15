import AVFoundation

enum Side: Int, CaseIterable {
    case left, right
    var name: String { self == .left ? "Left" : "Right" }
}

enum Cue {
    static let rate = 48_000.0
    static let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!

    static func buffer(_ side: Side, now: Bool) -> AVAudioPCMBuffer {
        let pulseFrames = Int(rate * 0.26)
        let spacing = Int(rate * 0.32)
        let frames = AVAudioFrameCount(pulseFrames + (now ? spacing : 0))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let channels = buffer.floatChannelData!
        for channel in 0...1 {
            channels[channel].update(repeating: 0, count: Int(frames))
        }
        let frequency = side == .left ? 660.0 : 880.0
        for pulse in 0..<(now ? 2 : 1) {
            let offset = spacing * pulse
            for i in 0..<pulseFrames {
                let t = Double(i) / rate
                let phase = 2 * Double.pi * frequency * t
                let envelope = min(1, t / 0.012) * exp(-12 * t) * min(1, (0.26 - t) / 0.04)
                let sample = Float(0.14 * envelope * (sin(phase) + 0.18 * sin(2 * phase)))
                channels[side.rawValue][offset + i] = sample
                channels[1 - side.rawValue][offset + i] = 0.12 * sample
            }
        }
        return buffer
    }
}
