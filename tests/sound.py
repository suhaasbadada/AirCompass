"""Verify the 8-second Rust/Swift render without a physical audio output."""
from array import array
import wave

with wave.open("AirCompass.wav") as audio:
    assert (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) == (2, 2, 48000)
    assert audio.getnframes() == 384000
    samples = array("h", audio.readframes(audio.getnframes()))

assert max(map(abs, samples)) < 5000

def peaks(ms, duration):
    return [max(map(abs, samples[ms*96+c:(ms+duration)*96:2])) for c in (0, 1)]

assert max(peaks(0, 500)) < 4
for index, length in enumerate([180, 180, 305, 305, 330, 315, 410]):
    start = 500 + 1000 * index
    first = peaks(start, 40)
    assert min(first) > 250
    if index < 4:
        side = index % 2
        assert first[side] > 7 * first[1 - side]
        if index >= 2:
            assert max(peaks(start + 115, 35)) < 4
            assert peaks(start + 150, 40)[side] > 3000
    else:
        assert abs(first[0] - first[1]) < 4
    assert max(peaks(start + length - 45, 20)) > 30
    assert max(peaks(start + length, 1000 - length)) < 4
print("Rust/Swift stereo timing, direction and level passed")
