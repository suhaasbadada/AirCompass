import AVFoundation

@main
struct SoundprintReplay {
    static func checkRecovery() {
        func route(_ id: String? = "A", handsFree: Bool = false, channels: Int = 2,
                   rate: Double = 48000, mono: Bool = false, short: Bool = false,
                   allowed: Bool = true, muted: Bool = false) -> CueRoute {
            CueRoute(headphoneID: id, handsFree: handsFree, channels: channels, sampleRate: rate,
                     monoAudio: mono, shortPrompts: short, promptsAllowed: allowed, muted: muted)
        }
        func blocked(_ route: CueRoute, replay: Bool = false) {
            guard case .unavailable(let reason) = route.output(replay: replay), !reason.isEmpty else {
                preconditionFailure("Expected a blocked output with recovery advice")
            }
        }

        let stereo = route()
        let call = route(handsFree: true, channels: 1, rate: 16000)
        precondition(stereo.useMediaMode && !call.useMediaMode && !route(short: true).useMediaMode)
        precondition(stereo.output(replay: true) == .stereo)
        precondition(call.output(replay: false) == .pitch)
        precondition(route(handsFree: true).output(replay: false) == .pitch)
        precondition(route(channels: 1, short: true).output(replay: false) == .pitch)
        precondition(route(mono: true, short: true).output(replay: false) == .pitch)
        precondition(route(short: true).output(replay: false) == .stereo)
        blocked(call, replay: true)
        blocked(route(short: true), replay: true)
        for invalid in [route(nil), route(nil, short: true), route(channels: 1), route(mono: true),
                        route(handsFree: true, channels: 0), route(rate: 0), route(handsFree: true, allowed: false),
                        route(allowed: false), route(short: true, allowed: false), route(muted: true),
                        route(handsFree: true, channels: 1, muted: true)] {
            blocked(invalid)
            blocked(invalid, replay: true)
            precondition(!invalid.useMediaMode)
        }

        // A self-generated category change may leave the route intact. A new
        // device, call profile, format, suppression or interruption must not
        // inherit a simulation queue, even if the previous node looks live.
        let first = CuePlayback(route: stereo, kind: .simulation)
        let next = CuePlayback(route: stereo, kind: .simulation)
        let preview = CuePlayback(route: stereo, kind: .standard)
        let manual = CuePlayback(route: route(rate: 44100), kind: .preview)
        let started = manual.afterStartup(on: stereo)!
        precondition(started.route == stereo && started.kind == .preview)
        for unsafe in [route(nil), route("B"), call, route(channels: 1), route(rate: 0),
                       route(mono: true), route(short: true), route(allowed: false), route(muted: true)] {
            precondition(manual.afterStartup(on: unsafe) == nil)
        }
        precondition(first.canAppend(next, engineRunning: true, playerRunning: true))
        precondition(!first.canAppend(preview, engineRunning: true, playerRunning: true))
        precondition(!preview.canAppend(next, engineRunning: true, playerRunning: true))
        precondition(!first.canAppend(next, engineRunning: false, playerRunning: true))
        precondition(!first.canAppend(next, engineRunning: true, playerRunning: false))
        for changed in [route(nil), route("B"), call, route(channels: 1), route(rate: 44100),
                        route(mono: true), route(short: true), route(allowed: false), route(muted: true)] {
            precondition(!first.canContinue(on: changed, engineRunning: true, playerRunning: true))
            precondition(!first.canAppend(CuePlayback(route: changed, kind: .simulation),
                                          engineRunning: true, playerRunning: true))
        }

        var state = CuePlaybackState()
        func refresh(_ route: CueRoute, invalidatedAt: DispatchTime? = nil, player: Bool = true) -> Bool {
            state.refresh(on: route, engineRunning: true, playerRunning: player, invalidatedAt: invalidatedAt)
        }
        // A second tap during a sound cannot cut it off. A tap after the
        // callback can reuse the player; the previous expiry must do nothing.
        precondition(state.schedule(started))
        precondition(state.previewAction(on: stereo, engineRunning: true, playerRunning: true) == .busy)
        precondition(state.holdPreview(started))
        precondition(state.previewAction(on: stereo, engineRunning: true, playerRunning: true) == .reuse)
        precondition(state.previewAction(on: route(nil), engineRunning: true, playerRunning: true) == .replace)
        precondition(state.previewAction(on: stereo, engineRunning: false, playerRunning: true) == .replace)
        let spaced = CuePlayback(route: stereo, kind: .preview)
        precondition(state.schedule(spaced) && !state.holdingPreview && !state.finish(started))
        precondition(state.holdPreview(spaced) && refresh(route(nil)) && !state.finish(spaced))
        precondition(!state.holdingPreview && state.current == nil)
        state.stop(blockedOn: stereo)
        precondition(!refresh(route(rate: 44100)) && refresh(route("B")))
        // Native completion may advance a simulation only while that exact
        // request still owns the route. Neither timeout nor disconnect retries.
        precondition(state.schedule(first) && state.awaitingCompletion(of: first))
        precondition(state.enqueueSimulation(.rightAhead, on: stereo))
        precondition(state.enqueueSimulation(.arrival, on: stereo))
        precondition(state.nextSimulation(after: first, on: stereo) == .rightAhead)
        precondition(state.schedule(next) && !state.awaitingCompletion(of: first))
        precondition(state.nextSimulation(after: first, on: stereo) == nil)
        precondition(state.nextSimulation(after: next, on: route(nil)) == nil)
        precondition(refresh(route(nil)) && !state.awaitingCompletion(of: next))
        precondition(state.schedule(first) && state.nextSimulation(after: first, on: stereo) == nil)
        precondition(state.enqueueSimulation(.arrival, on: stereo))
        state.stop()
        let reference = CuePlayback(route: stereo, kind: .reference)
        precondition(state.schedule(reference) && !state.enqueueSimulation(.arrival, on: stereo))
        precondition(refresh(call) && !state.finish(reference))
        // Only the final scheduled buffer may release a live queue. A stopped
        // node is stale even when the engine and headphone route survive.
        precondition(state.schedule(first) && state.schedule(next))
        precondition(!state.finish(first) && !refresh(stereo))
        precondition(refresh(stereo, player: false) && state.current == nil)

        // Calls can enter and exit on the same headset. Neither the transition
        // nor a late call completion may play over or cancel fresh stereo.
        let pitch = CuePlayback(route: call, kind: .standard)
        precondition(state.schedule(preview) && refresh(call) && state.current == nil)
        precondition(state.schedule(pitch) && !refresh(call))
        precondition(refresh(stereo) && state.current == nil)
        let restored = CuePlayback(route: stereo, kind: .standard)
        precondition(state.schedule(restored) && !state.finish(pitch))
        precondition(state.finish(restored) && !state.finish(restored))

        // Delayed notifications preserve the blocked cue's explanation until
        // prompt policy changes. Lifting a block must never retry that cue.
        let suppressed = route(allowed: false)
        state.stop(blockedOn: suppressed)
        precondition(!refresh(suppressed) && refresh(stereo) && state.current == nil)
        for unavailable in [suppressed, route(muted: true), route(nil)] {
            let playing = CuePlayback(route: stereo, kind: .simulation)
            precondition(state.schedule(playing) && refresh(unavailable))
            precondition(refresh(stereo) && !state.finish(playing) && state.current == nil)
        }

        // An unplug/replug can finish before main sees the event. An append
        // shares the old queue's fate; a fresh graph after the event does not.
        let unplug = DispatchTime(uptimeNanoseconds: 200)
        let queued = CuePlayback(route: stereo, kind: .simulation)
        precondition(state.schedule(first, at: DispatchTime(uptimeNanoseconds: 100)))
        precondition(state.schedule(queued, at: DispatchTime(uptimeNanoseconds: 300)))
        precondition(refresh(stereo, invalidatedAt: unplug))
        precondition(state.current == nil && !state.finish(queued))
        let reconnected = CuePlayback(route: stereo, kind: .simulation)
        precondition(state.schedule(reconnected, at: DispatchTime(uptimeNanoseconds: 400)))
        precondition(!refresh(stereo, invalidatedAt: unplug))

        // Rapid inactive/background/active cycles must also drop every tail.
        state.stop()
        state.stop()
        precondition(refresh(stereo) && state.current == nil)
        let resumed = CuePlayback(route: stereo, kind: .simulation)
        precondition(state.schedule(resumed) && !state.finish(reconnected) && state.finish(resumed))

        // Unlock passes through inactive after the live walk has already ended.
        // Only the actual Pocket chime retains the exception until completion.
        let arrival = CuePlayback(route: stereo, kind: .walk(.arrival, simulation: false, pocketEnabled: true))
        precondition(CuePlayback.Kind.walk(.arrival, simulation: false, pocketEnabled: false) == .standard)
        precondition(CuePlayback.Kind.walk(.arrival, simulation: true, pocketEnabled: true) == .simulation)
        precondition(CuePlayback.Kind.walk(.leftNow, simulation: false, pocketEnabled: true) == .standard)
        precondition(state.schedule(arrival) && state.playingPocketArrival)
        precondition(!refresh(stereo) && state.playingPocketArrival)
        precondition(state.finish(arrival) && !state.playingPocketArrival)
        precondition(state.schedule(arrival))
        state.stop()
        precondition(state.schedule(preview) && !state.playingPocketArrival && !state.finish(arrival))
        state.stop()

        // An interruption posted before a fresh queue must not tear it down
        // when main catches up. An append still belongs to the old queue.
        let began = DispatchTime(uptimeNanoseconds: 200)
        precondition(state.schedule(first, at: DispatchTime(uptimeNanoseconds: 100)))
        precondition(state.schedule(next, at: DispatchTime(uptimeNanoseconds: 300)))
        precondition(state.interrupt(at: began) && !state.finish(next))
        precondition(state.schedule(arrival, at: DispatchTime(uptimeNanoseconds: 400)))
        precondition(!state.interrupt(at: began) && state.playingPocketArrival)
        precondition(state.interrupt(at: DispatchTime(uptimeNanoseconds: 500)))
        precondition(!state.playingPocketArrival && !state.finish(arrival))

        // Reset can arrive with or without a preceding services-lost event.
        for lost in [true, false] {
            let old = CuePlayback(route: call, kind: .simulation)
            precondition(state.schedule(old))
            if lost {
                state.mediaServices(available: false)
                state.stop()
                precondition(!state.schedule(preview) && !refresh(stereo) && state.current == nil)
            }
            state.mediaServices(available: true)
            precondition(refresh(stereo) && state.current == nil)
            let fresh = CuePlayback(route: stereo, kind: .standard)
            precondition(state.schedule(fresh) && !state.finish(old) && state.finish(fresh))
        }
    }

    // Drive the production AVAudioPlayerNode and mixer without opening an
    // output device. Check the rendered timeline, not just the source buffers.
    static func checkGraph() throws {
        func makeGraph() throws -> CueGraph {
            let engine = AVAudioEngine()
            try engine.enableManualRenderingMode(.offline, format: Cue.format, maximumFrameCount: 480)
            let graph = try CueGraph(engine: engine)
            try engine.start()
            return graph
        }
        func render(_ graph: CueGraph, frames: Int) throws -> [[Float]] {
            let block = AVAudioPCMBuffer(pcmFormat: Cue.format, frameCapacity: 480)!
            var result = [[Float](), [Float]()]
            while result[0].count < frames {
                let count = min(480, frames - result[0].count)
                let status = try graph.engine.renderOffline(AVAudioFrameCount(count), to: block)
                precondition(status == .success && Int(block.frameLength) == count)
                for ear in 0...1 {
                    result[ear].append(contentsOf: UnsafeBufferPointer(start: block.floatChannelData![ear], count: count))
                }
            }
            return result
        }
        for cue in Cue.allCases {
            let graph = try makeGraph()
            for cold in [true, false] {
                let source = try cue.buffer()
                let done = DispatchSemaphore(value: 0)
                try graph.schedule(source, coldBluetooth: cold, volume: 1) { _ in done.signal() }
                if cold { try graph.startPlayer() }
                // Manual rendering runs faster than the async scheduling
                // thread. Allow it to publish a warm buffer, then verify
                // every frame from its onset rather than timing that thread.
                let frames = Int(source.frameLength) + (cold ? 320 : 1000) * 48 + 480
                let samples = try render(graph, frames: frames)
                let lead = samples[0].firstIndex { $0 != 0 }! - 1
                precondition(cold ? lead == 220 * 48 : (0...1000 * 48).contains(lead))
                let end = lead + Int(source.frameLength)
                for ear in 0...1 {
                    precondition(samples[ear][..<lead].allSatisfy { $0 == 0 })
                    precondition(samples[ear][end...].allSatisfy { $0 == 0 })
                    let original = UnsafeBufferPointer(start: source.floatChannelData![ear], count: Int(source.frameLength))
                    precondition(samples[ear][lead..<end].elementsEqual(original))
                }
                if [.leftAhead, .leftNow, .rightAhead, .rightNow].contains(cue) {
                    let left = cue == .leftAhead || cue == .leftNow
                    let signal = samples[left ? 0 : 1]
                    let weak = samples[left ? 1 : 0]
                    precondition(signal.max()! > 6 * weak.max()!)
                    // Count upward crossings over 100 ms of each pulse.
                    let double = cue == .leftNow || cue == .rightNow
                    for onset in double ? [0, 150] : [0] {
                        let start = lead + onset * 48
                        let cycles = (start..<(start + 4800)).filter { signal[$0] <= 0 && signal[$0 + 1] > 0 }
                        precondition(abs(cycles.count - (left ? 66 : 88)) <= 1)
                    }
                    if double {
                        precondition(signal[(lead + 115 * 48)..<(lead + 150 * 48)].allSatisfy { $0 == 0 })
                    }
                }
                precondition(done.wait(timeout: .now() + 1) == .success)
                precondition(graph.player.isPlaying)
            }
            graph.stop()
        }
        let interrupted = try makeGraph()
        try interrupted.schedule(Cue.leftNow.buffer(), coldBluetooth: true, volume: 1) { _ in }
        try interrupted.startPlayer()
        let onset = try render(interrupted, frames: 260 * 48)
        precondition(onset[0].contains { $0 != 0 })
        interrupted.stop()
        let restored = try makeGraph()
        try restored.schedule(Cue.rightNow.buffer(), coldBluetooth: true, volume: 1) { _ in }
        try restored.startPlayer()
        let restart = try render(restored, frames: 525 * 48)
        precondition(restart[0].prefix(220 * 48).allSatisfy { $0 == 0 })
        precondition(restart[1].max()! > 6 * restart[0].max()!)
        restored.stop()
    }

    // Use Apple's WAV decoder for a sample-by-sample check of the exact bytes
    // handed to the native player. Never start hardware output in the replay.
    static func checkNative() throws {
        func decode(_ data: Data, frames: Int) throws -> AVAudioPCMBuffer {
            let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
            precondition(player.numberOfChannels == 2)
            precondition(abs(player.duration * 48000 - Double(frames)) < 1)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
            try data.write(to: url, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = try AVAudioFile(forReading: url)
            precondition(file.processingFormat.sampleRate == 48000 && file.length == frames)
            let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))!
            try file.read(into: pcm)
            precondition(pcm.frameLength == frames)
            return pcm
        }
        let reference = try decode(HeadphoneWave.reference(), frames: 64800)
        let left = reference.floatChannelData![0], right = reference.floatChannelData![1]
        var cycles = 0
        for frame in 0..<64800 {
            precondition(left[frame] == right[frame] && abs(left[frame]) <= 0.125)
            if frame < 12000 || frame >= 60000 { precondition(left[frame] == 0) }
            if frame > 0 && left[frame - 1] <= 0 && left[frame] > 0 { cycles += 1 }
        }
        precondition(cycles == 600)
        for cue in Cue.allCases {
            let pcm = try cue.buffer()
            let frames = Int(pcm.frameLength)
            let decoded = try decode(HeadphoneWave.cue(pcm), frames: frames)
            for channel in 0...1 {
                for frame in 0..<frames {
                    let delta = decoded.floatChannelData![channel][frame] - pcm.floatChannelData![channel][frame]
                    precondition(abs(delta) < 1.0 / 32768)
                }
            }
        }
    }

    @MainActor static func main() throws {
        checkRecovery()
        try checkNative()
        try checkGraph()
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
        print("Native cue and reference decoding, player/mixer output, route recovery, call cues and Soundprint passed")
    }
}
