import AVFoundation

@main
struct SoundprintReplay {
    @MainActor static func main() throws {
        func mode(headphones: Bool = true, handsFree: Bool = false, channels: Int = 1,
                  short: Bool = false, allowed: Bool = true, replay: Bool = false) -> CueOutput {
            CueOutput.select(headphones: headphones, handsFree: handsFree, channels: channels,
                             monoAudio: false, shortPrompts: short, promptsAllowed: allowed, replay: replay)
        }
        precondition(mode(handsFree: true) == .pitch && mode(short: true) == .pitch)
        precondition(mode(channels: 2, short: true) == .stereo)
        precondition(mode(headphones: false, short: true) == .unavailable)
        precondition(mode(handsFree: true, allowed: false) == .unavailable)
        precondition(mode(handsFree: true, replay: true) == .unavailable)
        precondition(mode() == .unavailable && mode(handsFree: true, channels: 0) == .unavailable)
        for cue in [Cue.leftAhead, .leftNow, .rightAhead, .rightNow] {
            let buffer = try cue.buffer()
            let samples = buffer.floatChannelData!
            let count = Int(buffer.frameLength)
            let dominant = cue == .leftAhead || cue == .leftNow ? 0 : 1
            let expected = Array(UnsafeBufferPointer(start: samples[dominant], count: count))
            cue.centerForCall(buffer)
            for channel in 0...1 {
                precondition(UnsafeBufferPointer(start: samples[channel], count: count).elementsEqual(expected))
            }
        }
        let recorder = WalkRecorder(simulated: false, startedAt: Date(), now: 0)
        recorder.observe(progressMeters: 0, cue: .leftNow, at: 4)
        recorder.observe(progressMeters: 0, cue: .rightAhead, at: 4.1)
        recorder.observe(progressMeters: 0, cue: .arrival, at: 604)
        let walk = recorder.finish(completed: true, at: 604)!
        let output = try SoundprintAudio.buffer(walk.events)
        let left = try Cue.leftNow.buffer()
        let right = try Cue.rightAhead.buffer()
        let arrival = try Cue.arrival.buffer()
        // The second event was inside the first sound; the third followed
        // ten minutes later. Both must remain distinct, in their original ears.
        let second = Int(left.frameLength) + 40 * 48
        let third = second + Int(right.frameLength) + 320 * 48
        precondition(Int(output.frameLength) == third + Int(arrival.frameLength))
        for channel in 0..<2 {
            let samples = UnsafeBufferPointer(start: output.floatChannelData![channel],
                                              count: Int(output.frameLength))
            for (start, sound) in [(0, left), (second, right), (third, arrival)] {
                let source = UnsafeBufferPointer(start: sound.floatChannelData![channel],
                                                 count: Int(sound.frameLength))
                precondition(samples[start..<(start + source.count)].elementsEqual(source))
            }
            precondition(samples[Int(left.frameLength)..<second].allSatisfy { $0 == 0 })
            precondition(samples[(second + Int(right.frameLength))..<third].allSatisfy { $0 == 0 })
        }
        let long = try SoundprintAudio.buffer(Array(repeating: walk.events[2], count: 100))
        precondition(long.frameLength == 20 * arrival.frameLength + 19 * 40 * 48)
        print("Call output selection, centered cue audio and stereo Soundprint replay passed")
    }
}
