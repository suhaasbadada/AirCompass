# AirCompass · Hear your next turn

**AirPods-first walking navigation for iPhone, in development.** AirCompass explores a simple question: can a short sound tell you which way to turn without interrupting a conversation or making you check a map?

**[Listen to the 8-second stereo demo](https://raw.githubusercontent.com/suhaasbadada/AirCompass/main/aircompass-demo.mp3)** · [Try the interactive sound check](#try-it-in-a-browser) · [Build for iPhone](#build-for-iphone) · [Share feedback](https://github.com/suhaasbadada/AirCompass/issues/new)

[![AirCompass stereo sound check with blue left and orange right turn controls](preview.png)](https://raw.githubusercontent.com/suhaasbadada/AirCompass/main/aircompass-demo.mp3)

## What am I listening for?

Put on stereo headphones at a comfortable volume. The clip plays four instructions:

| Time | Cue | Meaning |
| --- | --- | --- |
| 0:00.5 | One lower note on the left | Left turn ahead |
| 0:02.5 | One higher note on the right | Right turn ahead |
| 0:04.5 | Two notes on the left | Turn left now |
| 0:06.5 | Two notes on the right | Turn right now |

The sound check uses **stereo panning**, not head tracking. The pitch reinforces direction, and the pulse count tells you when to turn. The interface pairs each color with an arrow and words.

## Try it in a browser

[Download the project ZIP](https://github.com/suhaasbadada/AirCompass/archive/refs/heads/main.zip), unzip it and open `index.html`. No server, account, microphone or location permission required. The page synthesizes each cue locally with the Web Audio API.

Ask someone to tap the four buttons in a random order while you look away. Can you identify both the side and the timing? Try it again with a podcast playing. [Tell us what you heard](https://github.com/suhaasbadada/AirCompass/issues/new) with your headphones, OS, audio source and any missed cues. Please leave out addresses, device identifiers and recordings of conversations.

## Build for iPhone

The SwiftUI app is a **foreground audio lab**, not a route planner. It uses AVFoundation to request mixing with other audio and checks the output before playing. Select your headphones first: Bluetooth audio profiles can also represent speakers. Test while stationary.

With Xcode, Homebrew and an iPhone running iOS 17 or later:

```sh
git clone https://github.com/suhaasbadada/AirCompass.git
cd AirCompass
brew install xcodegen
xcodegen generate
open AirCompass.xcodeproj
```

Select your signing team and a unique bundle identifier in Xcode, then run on the phone. Start with AirPods 5, a stereo output and no background audio. Try all four cues, then repeat with music or a podcast. The lab pauses when it leaves the foreground. It does not request microphone, motion or location access.

## Where this is going

1. **Audio coexistence.** Test media, calls, interruptions and output changes on real devices. Session activation alone doesn't prove a cue was audible or private.
2. **Spatial audio.** Compare ordinary stereo with calibrated AirPods head tracking. A turn signal in your left ear is different from a sound that stays anchored to a street as you look around.
3. **Walking routes.** Import a destination shared from Apple Maps or Google Maps, confirm a new MapKit walking route and recover from missed turns. No access to another app's active route is assumed.
4. **Pocket mode.** Validate locked-screen reliability, battery use and more headphones before expanding support.

These are experiments, not shipped navigation features. There is no App Store release yet.

## Reproduce the sound check

On macOS with a current Apple SDK, render the same Swift cue buffers used by the iPhone app and verify their timing, levels and stereo separation:

```sh
sh render.sh
python3 tests/sound.py
open AirCompass.wav
```

For the browser checks, install Playwright in a Python virtual environment, run `python3 -m playwright install chromium`, then `python3 tests/demo.py`. [CI](https://github.com/suhaasbadada/AirCompass/actions/workflows/check.yml) also builds the unsigned iOS simulator target.

An independent project by [Suhaas Badada](https://github.com/suhaasbadada). Not affiliated with Apple or Google.
