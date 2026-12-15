// Run with `sh render.sh` to render a stereo listening test.
import AVFoundation

let rate = Cue.rate
let format = Cue.format
let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(8 * rate))!
buffer.frameLength = buffer.frameCapacity
let channels = buffer.floatChannelData!
for channel in 0...1 {
    channels[channel].update(repeating: 0, count: Int(buffer.frameLength))
}

for (index, side) in [Side.left, .right, .left, .right].enumerated() {
    let offset = Int((0.5 + Double(index) * 2) * rate)
    let cue = try Cue.buffer(side, now: index >= 2)
    for channel in 0...1 {
        channels[channel].advanced(by: offset).update(
            from: cue.floatChannelData![channel], count: Int(cue.frameLength)
        )
    }
}

let output = URL(fileURLWithPath: "AirCompass.wav")
let settings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
]
let file = try AVAudioFile(forWriting: output, settings: settings)
try file.write(from: buffer)
file.close()
