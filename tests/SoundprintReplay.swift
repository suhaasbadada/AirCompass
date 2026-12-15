import AVFoundation

@main
struct SoundprintReplay {
    static func checkRecovery() {
        func route(_ id: String? = "A", handsFree: Bool = false, channels: Int = 2,
                   rate: Double = 48000, mono: Bool = false, short: Bool = false, allowed: Bool = true) -> CueRoute {
            CueRoute(headphoneID: id, handsFree: handsFree, channels: channels, sampleRate: rate,
                     monoAudio: mono, shortPrompts: short, promptsAllowed: allowed)
        }
        func blocked(_ route: CueRoute, replay: Bool = false) {
            guard case .unavailable(let reason) = route.output(replay: replay), !reason.isEmpty else {
                preconditionFailure("Expected a blocked output with recovery advice")
            }
        }

        let stereo = route()
        let call = route(handsFree: true, channels: 1, rate: 16000)
        precondition(stereo.output(replay: true) == .stereo)
        precondition(call.output(replay: false) == .pitch)
        precondition(route(handsFree: true).output(replay: false) == .pitch)
        precondition(route(channels: 1, short: true).output(replay: false) == .pitch)
        precondition(route(mono: true, short: true).output(replay: false) == .pitch)
        precondition(route(short: true).output(replay: false) == .stereo)
        blocked(call, replay: true)
        blocked(route(short: true), replay: true)
        for invalid in [route(nil), route(nil, short: true), route(channels: 1), route(mono: true),
                        route(handsFree: true, channels: 0), route(rate: 0), route(handsFree: true, allowed: false)] {
            blocked(invalid)
            blocked(invalid, replay: true)
        }

        // A self-generated category change may leave the route intact. A new
        // device, call profile, format, suppression or interruption must not
        // inherit a simulation queue, even if the previous node looks live.
        let first = CuePlayback(route: stereo, simulation: true)
        let next = CuePlayback(route: stereo, simulation: true)
        let preview = CuePlayback(route: stereo, simulation: false)
        precondition(first.canAppend(next, engineRunning: true, playerRunning: true))
        precondition(!first.canAppend(preview, engineRunning: true, playerRunning: true))
        precondition(!preview.canAppend(next, engineRunning: true, playerRunning: true))
        precondition(!first.canAppend(next, engineRunning: false, playerRunning: true))
        precondition(!first.canAppend(next, engineRunning: true, playerRunning: false))
        for changed in [route(nil), route("B"), call, route(channels: 1), route(rate: 44100),
                        route(mono: true), route(short: true), route(allowed: false)] {
            precondition(!first.canContinue(on: changed, engineRunning: true))
            precondition(!first.canAppend(CuePlayback(route: changed, simulation: true),
                                          engineRunning: true, playerRunning: true))
        }
        let reconnected = CuePlayback(route: route(), simulation: true)
        precondition(!first.canContinue(on: reconnected.route, engineRunning: true, disconnected: true))
        precondition(reconnected.id != first.id && reconnected.route.output(replay: false) == .stereo)
    }

    @MainActor static func main() throws {
        checkRecovery()
        for cue in Cue.allCases {
            let buffer = try cue.buffer()
            let samples = buffer.floatChannelData!
            let count = Int(buffer.frameLength)
            let dominant = cue == .rightAhead || cue == .rightNow ? 1 : 0
            let expected = Array(UnsafeBufferPointer(start: samples[dominant], count: count))
            precondition(expected.contains { $0 != 0 })
            cue.centerForCall(buffer)
            let stereo = try cue.buffer()
            for channel in 0...1 {
                precondition(UnsafeBufferPointer(start: samples[channel], count: count).elementsEqual(expected))
            }
            let other = UnsafeBufferPointer(start: stereo.floatChannelData![1 - dominant], count: count)
            let directional = [.leftAhead, .leftNow, .rightAhead, .rightNow].contains(cue)
            precondition(other.elementsEqual(expected) == !directional)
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
        print("Route recovery, call output, centered cue audio and stereo Soundprint replay passed")
    }
}
