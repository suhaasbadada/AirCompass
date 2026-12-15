"""Verify the 8-second Rust/Swift render without a physical audio output."""
from array import array
import wave

with wave.open("AirCompass.wav") as audio:
    assert (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) == (2, 2, 48000)
    assert audio.getnframes() == 384000
    samples = array("h", audio.readframes(audio.getnframes()))

assert max(map(abs, samples)) < 5000
events = []
active = False
for start in range(0, len(samples), 960):
    peaks = [max(map(abs, samples[start + c:start + 960:2])) for c in (0, 1)]
    if max(peaks) > 1000 and not active:
        assert max(peaks) > 7 * min(peaks)
        events.append((start // 960, peaks.index(max(peaks))))
    active = max(peaks) > 1000
assert events == [(50, 0), (250, 1), (450, 0), (482, 0), (650, 1), (682, 1)], events
print("Rust/Swift stereo timing, direction and level passed")
