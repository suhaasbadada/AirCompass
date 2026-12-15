import AVFoundation

// One buffer keeps the rhythm sample-accurate and lets the normal headphone,
// interruption and stop policies govern the whole excerpt.
enum SoundprintAudio {
    static let limit = 20

    static func buffer(_ events: [WalkEvent]) throws -> AVAudioPCMBuffer {
        var clips: [(start: Int, audio: AVAudioPCMBuffer)] = []
        var frames = 0
        var previousEnd = 0.0
        for event in events.prefix(limit) {
            if !clips.isEmpty {
                // Preserve the contrast between nearby and far-apart turns
                // without stretching the cue itself or overlapping two cues.
                let silence = max(0, event.offset - previousEnd)
                let gap = min(0.32, 0.04 + 0.075 * log1p(silence))
                frames += Int((gap * Cue.rate).rounded())
            }
            let audio = try event.cue.buffer()
            clips.append((frames, audio))
            frames += Int(audio.frameLength)
            previousEnd = event.offset + event.cue.duration
        }

        guard frames > 0,
              let output = AVAudioPCMBuffer(pcmFormat: Cue.format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = output.floatChannelData else { throw Cue.RenderError.unavailable }
        output.frameLength = output.frameCapacity
        for channel in 0..<2 {
            channels[channel].update(repeating: 0, count: frames)
            for clip in clips {
                guard let source = clip.audio.floatChannelData else { throw Cue.RenderError.unavailable }
                channels[channel].advanced(by: clip.start).update(
                    from: source[channel], count: Int(clip.audio.frameLength)
                )
            }
        }
        return output
    }
}
