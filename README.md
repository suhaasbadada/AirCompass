# AirCompass · Hear your next turn

**An AirPods-first walking prototype for iPhone.** Search for a place, preview a walking route and hear short left or right cues as you approach a turn. The app runs in the foreground. The browser demo plays just the four sounds.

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

The iPhone **Sound check** also previews three signals played in both ears. Straight walking stays quiet.

| Sound | On screen | Meaning |
| --- | --- | --- |
| High–low–high | U-turn arrow · U-turn ahead | The planned path bends back. Check the map for the turn. |
| Three low notes | Warning triangle · Walking back | You appear to be retracing the route. Check your position before changing direction. |
| Three rising notes | Checkered flag · Arrived | Two recent, accurate fixes place you near the route endpoint. |

## Try it in a browser

[Download the project ZIP](https://github.com/suhaasbadada/AirCompass/archive/refs/heads/main.zip), unzip it and open `index.html`. No server, account, microphone or location permission required. The page synthesizes each cue locally with the Web Audio API.

Ask someone to tap the four buttons in a random order while you look away. Can you identify both the side and the timing? Try it again with a podcast playing. [Tell us what you heard](https://github.com/suhaasbadada/AirCompass/issues/new) with your headphones, OS, audio source and any missed cues. Please leave out addresses, device identifiers and recordings of conversations.

## Build for iPhone

Use a Mac with Xcode 16 or newer that supports your iPhone’s iOS version (iOS 17+), Homebrew and [Rust via rustup](https://rustup.rs/) (current stable). Open Xcode once to finish setup. In a fresh clone, use the branch containing the prototype if reviewing a pull request.

```sh
git clone https://github.com/suhaasbadada/AirCompass.git
cd AirCompass
brew install xcodegen
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
xcodegen generate
open AirCompass.xcodeproj
```

Xcode builds the matching Rust library automatically. Regenerate the project after changing `project.yml` or adding Swift files. This also resets signing choices made in the generated project.

### Install with a free Personal Team

1. Add your Apple Account in **Xcode → Settings → Accounts**. Connect the unlocked iPhone, trust the Mac and enable **Settings → Privacy & Security → Developer Mode** on the phone if prompted.
2. In the **AirCompass** target’s **Signing & Capabilities**, leave automatic signing enabled, select your **Personal Team** and choose a unique bundle identifier such as `com.yourname.AirCompass`. No paid capabilities or API keys are required.
3. Select the phone as the run destination and press **⌘R**. If prompted, trust the developer under **General → VPN & Device Management**. Run again from Xcode when free provisioning expires (typically seven days).

### Test a walk

1. Start stationary with **AirPods 5**. Confirm the selected stereo output and try all seven buttons in **Sound check**, first in quiet and then over a podcast. Bluetooth output profiles can also represent speakers.
2. In **Walk**, search for a nearby place, choose a result and allow **While Using the App** with **Precise Location**. Check the route, total distance and estimated time. A failed search, unavailable GPS or missing walking route should show a message rather than a substitute route.
3. Tap **Start walk** on a familiar path. Keep the screen open. Look for distance to the next turn, location accuracy and headphone status. Compare the cues with the actual path. Don’t rely on the prototype to cross streets.
4. Try **Pause → Resume**, switching tabs, locking the screen and disconnecting headphones. Leaving the walk pauses tracking; resume explicitly. Without stereo output, check that the app reports the problem rather than playing through the phone. **End walk** clears the route.

Location is requested after selecting a destination. Search, map display and walking directions use Apple Maps services, including the route endpoints. The app keeps progress in memory, doesn’t record a location history and requests neither background location nor microphone access.

## How it works

- [`App/`](App) contains SwiftUI, MapKit search and directions, Core Location and AVFoundation playback. Swift filters stale and out-of-order fixes. It requests audio mixing and checks the route before each cue.
- [`Core/`](Core) is a dependency-free Rust library. It projects fixes onto the walking polyline, estimates turns from changes in heading and synthesizes 48 kHz stereo into Swift-owned buffers through a [bounded C interface](Core/include/AirCompassCore.h).
- Left and right turns can trigger one **ahead** cue within 30 m and one **now** cue within 8 m. An unambiguous planned reversal (at least 150°) has its own single signal 10–25 m before the bend.
- **Walking back** requires at least four distinct decreases in route progress spanning 18 m or more over 8–35 seconds. Only precise fixes (accuracy within 5 m) close to the route count. Pauses, unreliable fixes and gaps over five seconds break the sequence. Phone or head orientation is never used.
- Off-route or ambiguous positions suppress cues. On crossings and out-and-back routes, GPS may not distinguish the legs. The app reports uncertainty rather than guessing a direction. Arrival plays once after two consecutive reliable fixes within 8 m of the end.

This is experimental. Closely spaced turns, overlapping paths, curves and GPS drift can produce missed or incorrect cues. It doesn’t reroute automatically: end the walk and plan again. Actual timing and audio coexistence still need field testing.

## Run the checks

Run `cargo test --locked --manifest-path Core/Cargo.toml` on a Rust host for audio, boundary checks and synthetic walks covering drift, missed turns, re-entry and arrival. On macOS with the Command Line Tools and Rust, exercise the Swift bridge, replay synthetic locations without GPS and render the same cue buffers used by the phone:

```sh
sh Tools/build-mac.sh App/RouteTracker.swift tests/WalkReplay.swift -o .build/replay
.build/replay
sh render.sh
python3 tests/sound.py
open AirCompass.wav
```

For the browser checks, install Playwright in a Python virtual environment, run `python3 -m playwright install chromium`, then `python3 tests/demo.py`. [CI](https://github.com/suhaasbadada/AirCompass/actions/workflows/check.yml) also checks Rust formatting and Clippy and builds unsigned iPhone and simulator apps.

An independent project by [Suhaas Badada](https://github.com/suhaasbadada). Not affiliated with Apple or Google.
