# AirCompass · Hear your next turn

**An AirPods-first walking prototype for iPhone.** Search for a place, preview a walking route and hear short left or right cues as you approach a turn. Try all seven sounds in the browser. Experimental Pocket mode lets a live walk request guidance with the screen locked.

**[Listen to the 8-second stereo demo](aircompass-demo.mp3)** · [Try the interactive sound check](#try-it-in-a-browser) · [Build for iPhone](#build-for-iphone) · [Share feedback](https://github.com/suhaasbadada/AirCompass/issues/new)

[![AirCompass stereo sound check with blue left and orange right turn controls](preview.png)](aircompass-demo.mp3)

## What am I listening for?

**First time on iPhone?** Open **Walk → Try a practice walk**. In about 25 seconds you’ll hear a left approach, left turn, right approach, right turn and arrival. The schematic uses a synthetic path and the same tracking and audio as a real walk. It never requests location, map tiles or directions. Practice starts at 5×, pauses when you leave Walk and counts only as a rehearsal if saving is enabled.

Put on stereo headphones at a comfortable volume. The clip plays each cue once, one second apart:

| Time | Cue | Meaning |
| --- | --- | --- |
| 0:00.5 | One lower note on the left | Left turn ahead |
| 0:01.5 | One higher note on the right | Right turn ahead |
| 0:02.5 | Quick double tap on the left | Turn left now |
| 0:03.5 | Quick double tap on the right | Turn right now |
| 0:04.5 | High–low–high | U-turn on the planned path |
| 0:05.5 | Falling pair | Walking back: check the map before changing direction |
| 0:06.5 | Soft rising chime | Arrived near the route endpoint |

The sound check uses **stereo panning**, not head tracking. The pitch reinforces direction, and the pulse count tells you when to turn. The interface pairs each color with an arrow and words.

The double taps start 150 ms apart. The last three sounds play equally in both ears. The arrival chime layers three notes over 410 ms. Straight walking stays quiet.

### During a call

Select your headphones as the call output. In **Sound check**, compare **Left ahead** and **Right ahead**. When iOS switches to Bluetooth hands-free audio, both ears get the same note: **low = left, high = right**. One pulse still means ahead and two mean turn now. The app requests short, mixable navigation prompts without microphone access, ducking or switching your call output. Stereo Soundprint replay is unavailable on the hands-free route.

iOS and the calling app control whether prompts can play. If blocked, AirCompass displays the cue and reason and requests a brief tap on the phone in the foreground. The tap only signals that you should check the screen. Future cues try again; missed cues are not replayed. Actual call mixing needs device verification.

## Try it in a browser

[Download the project ZIP](https://github.com/suhaasbadada/AirCompass/archive/refs/heads/main.zip), unzip it and open `index.html`. No server, account, microphone or location permission required. The page synthesizes each cue locally with the Web Audio API.

Ask someone to tap the buttons in a random order while you look away. Can you identify both the side and the timing? Try it again with a podcast playing. [Tell us what you heard](https://github.com/suhaasbadada/AirCompass/issues/new) with your headphones, OS, audio source and any missed cues. Please leave out addresses, device identifiers and recordings of conversations.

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

### Choose a Quiet Start

Want to hear the end of a podcast before the first turn? The preview estimates **when the first cue will sound** and how long the whole walk will take. If Apple Maps offers distinct walking routes, the fastest is selected first. Tap a different option to compare its route line, first sound and extra time. **Longest quiet start** marks an alternative only when it offers a longer forecast than the fastest route.

Rust locates the first planned cue window on the route. AirCompass scales that distance by Apple Maps’ estimated walking pace. On a straight route the first signal may be arrival. Overlapping paths can prevent an estimate. Quiet Start never mutes guidance: walking speed, GPS quality and unplanned warnings can change the timing.

**Listen ahead** plays up to six predicted opening cues on stereo headphones with quiet gaps shortened. It uses a separate simulated walker, not live GPS, and never creates a History entry or consumes real guidance. It looks up to ten walking minutes ahead, less on dense routes. The control appears only when the preview finds cues. Pick another route to hear its opening instead. Use **Simulate Walk** for the full rehearsal.

### Simulate a walk indoors

1. In **Walk**, search for a destination and select it. Choose **Search for a start** and pick a starting place. Apple Maps supplies a real walking route between the two places without a GPS fix. If you're already waiting for GPS, tap **Search for a start instead**.
2. Check the map and tap **Simulate Walk**. The orange walker follows the route at 1.4 m/s at **1×**. Try **2×**, **5×** or **10×**, pause and play, or restart from the beginning. The same Rust tracker and headphone cues run on a separate virtual clock.
3. After 26 m, tap **Simulate walking back** on a straight stretch. The marker retraces 26 m and then resumes toward the destination automatically. Ambiguous geometry may suppress the warning. A confirmed arrival ends playback.
4. **End simulation** returns to the preview. A manually selected start is simulation-only. To walk for real, choose your destination and **Use my location**. Simulation also works on a GPS-based preview and never advances its live tracker.

### Test a live walk

1. Start stationary with **AirPods 5**. Confirm the selected stereo output and try all seven buttons in **Sound check**, first in quiet and then over a podcast. Bluetooth output profiles can also represent speakers.
2. In **Walk**, search for a nearby place, choose a result, tap **Use my location** and allow **While Using the App** with **Precise Location**. Check the route, total distance and estimated time. A failed search, unavailable GPS or missing walking route should show a message rather than a substitute route.
3. Tap **Start walk** on a familiar path. Look for distance to the next turn, location accuracy and headphone status. Live cues require estimated accuracy of ±10 m or better and a clear match to the route. Try open sky if the estimate is poor. Don’t rely on the prototype to cross streets.
4. Try **Pause → Resume**, switching tabs and disconnecting headphones. Switching tabs pauses tracking; resume explicitly. Without headphones, check that the app reports the problem rather than playing through the phone. **End walk** clears the route.

The live turn card estimates remaining distance and time from matched progress and Apple Maps’ route estimate. It hides these estimates during GPS loss, uncertain matches, backtracking and shortcuts. The map follows your walk by default; pan or zoom to explore, tap the arrow to follow again or the diagonal arrows for the whole route. **End walk** asks for confirmation.

Before starting, use **Test left** and **Test right** directly in route preview. The start pin marks the beginning of the selected path, even after a simulation. During a walk, **Pause** or **Resume** and **End walk** stay above the tabs while you scroll the map. In landscape or at accessibility text sizes the controls stay inline to leave room for the map.

### Pocket mode · experimental

If GPS goes stale, AirCompass clears the previous direction and location marker and waits for a fresh match. If location permission is revoked, the walk pauses. Open location settings, select **While Using the App** and **Precise Location**, then return and resume.

Turn on **Pocket mode** in the live route preview or Settings before starting. Start the walk in the foreground. iOS can then keep sending location updates while locked or in another app, with a visible system location indicator. Pause, end, arrival or leaving the Walk tab stops tracking. Simulations and sound previews remain foreground-only.

To test on a familiar route, confirm a good GPS fix, play music, then lock the phone well before a turn. Check for the advance cue and double tap, unlock to check progress, and pause to verify the location indicator clears. Repeat with Pocket mode off to confirm locking pauses guidance. Real-device locked audio, interruptions and calls still need field verification. iOS may suspend the app; force-quitting ends guidance.

### Settings

- Choose System, Light or Dark and km/m or mi/ft. Distances change across guidance, previews, simulations and history. GPS thresholds and route matching still use meters.
- Adjust cue and replay volume from 10–100% and preview a left turn through stereo headphones. This leaves system and music volume alone.
- Set the starting speed for new and restarted simulations (1×, 2×, 5× or 10×). The in-walk picker changes only the current run.
- The screen stays awake by default during active foreground guidance or simulation. Turn off **Keep screen awake** to allow automatic sleep. With Pocket mode off (the default), locking the phone or switching apps pauses guidance.
- Save walks and rehearsals independently. Saving must be enabled at both start and finish. Turning saving off preserves earlier entries; delete them in History.

Location is requested only for **Use my location**. Search, map display and walking directions use Apple Maps services, including the route endpoints. Pocket mode uses the existing **While Using** permission, not Always access. No microphone access is requested. If the history file is locked at arrival, the record stays in memory until unlock; terminating the app before unlock can lose that entry.

## Your walk has a Soundprint

Open **History → Walks** or **Rehearsals** and select a session. Left cues rise above the line in blue, right cues fall below it in orange, and centered sounds cross both sides. Tap **Replay** to hear the first 20 cues through stereo headphones, with long gaps compressed. The timeline records guidance triggers, not whether you heard them.

**Share card** opens the system share sheet with a newly rendered image of the rhythm, duration, cue count and longest cue-free stretch. It marks rehearsals and omits the date, places, map and route. Nothing is shared automatically.

- Completed sessions are saved. Ending or restarting also saves a session after at least 10 m of estimated progress, one cue or 30 active seconds. Paused time is excluded. Rehearsals use simulated time and never count toward walk totals.
- Progress is the farthest estimated position along the planned path, **not distance walked**. Backtracking doesn’t add distance. The first 200 cue events are kept; the longest quiet stretch covers the full session.
- The newest 50 walks and 20 rehearsals stay in protected, backup-excluded local storage. The archive stores a random ID, start time, session kind, completion, duration, estimated progress, cue types and offsets, quiet time and a truncation flag. No coordinates, GPS tracks, destination names, addresses or map images. No account or analytics.
- Use the trash button in a detail view or delete all entries in one category. A damaged or newer archive is preserved rather than overwritten.

## How it works

- [`App/`](App) contains SwiftUI, MapKit search and directions, Core Location and AVFoundation playback. Swift filters stale and out-of-order fixes. It requests audio mixing and checks the route before each cue.
- [`Core/`](Core) is a dependency-free Rust library. It projects fixes onto the walking polyline, estimates turns from changes in heading and synthesizes 48 kHz stereo into Swift-owned buffers through a [bounded C interface](Core/include/AirCompassCore.h).
- Left and right turns can trigger one **ahead** cue within 30 m and one **now** cue within 8 m. An unambiguous planned reversal (at least 150°) has its own single signal 10–25 m before the bend.
- **Walking back** requires at least four distinct decreases in route progress spanning 18 m or more over 8–35 seconds. Only precise fixes (accuracy within 5 m) close to the route count. Pauses, unreliable fixes and gaps over five seconds break the sequence. Phone or head orientation is never used.
- Off-route or ambiguous positions suppress cues. On crossings and out-and-back routes, GPS may not distinguish the legs. The app reports uncertainty rather than guessing a direction. Arrival plays once after two consecutive reliable fixes within 8 m of the end.

### Rerouting

**Know a shortcut Apple Maps missed?** Tap **Taking a shortcut** as you leave the line on a live walk. Pan or pinch the map to inspect nearby paths. Use the location arrow to zoom to the walker, or the diagonal arrows to fit the route. The app keeps tracking but suspends turn sounds and automatic rerouting. It does not draw or recommend an unverified path.

Two consecutive accurate fixes on a clear section at least 12 m farther along the original route (or near its end) restore guidance and skip bypassed turns. The skipped section does not inflate history progress. Rejoining works offline and in Pocket mode. Tap **Resume navigation** to end the shortcut early and allow normal rerouting. Pausing also ends shortcut mode.

**Automatic during a live walk**, including Pocket mode. After repeated accurate fixes put you more than 15 m plus the GPS uncertainty away from the route, AirCompass waits for three more seconds of off-route readings. It asks Apple Maps for walking directions from your current position to the same destination. The fastest route that matches your latest fix takes over without a tap. The walk stays in one history entry. Distance combines matched progress on each leg and excludes the off-route gap.

Rejoining the original route or pausing cancels a pending change. If directions fail or no route matches, cues stay silent while off route and AirCompass retries after 20 seconds of continued deviation. This requires a network connection. Simulations never request automatic reroutes. Closely spaced turns, overlapping paths, curves and GPS drift can still produce missed or incorrect cues.

**Manual alternative:** Tap **Find a new route from here** during a live or paused walk. Cancel or a failed lookup leaves the original walk paused and resumable. A successful lookup ends that leg, applies your history preferences and opens a fresh preview. Tap **Start walk** to continue.

## Run the checks

Run `cargo test --locked --manifest-path Core/Cargo.toml` on a Rust host for audio, boundary checks and synthetic walks covering drift, missed turns, re-entry and arrival. On macOS with the Command Line Tools and Rust, exercise the Swift bridge, replay synthetic locations without GPS and render the same cue buffers used by the phone:

```sh
sh Tools/build-mac.sh App/RouteTracker.swift tests/WalkReplay.swift -o .build/replay
.build/replay
sh Tools/build-mac.sh App/RouteTracker.swift tests/SimulationReplay.swift -o .build/simReplay
.build/simReplay
sh Tools/build-mac.sh App/WalkHistory.swift tests/HistoryReplay.swift -o .build/history
.build/history
sh Tools/build-mac.sh App/WalkHistory.swift App/Soundprint.swift tests/SoundprintReplay.swift -o .build/soundprint
.build/soundprint
sh Tools/build-mac.sh App/RouteTracker.swift App/WalkingRoute.swift App/WalkHistory.swift App/WalkSession.swift tests/QuietStart.swift -o .build/quiet
.build/quiet
sh render.sh
python3 tests/sound.py
open AirCompass.wav
```

For the browser checks, install Playwright in a Python virtual environment, run `python3 -m playwright install chromium`, then `python3 tests/demo.py`. [CI](https://github.com/suhaasbadada/AirCompass/actions/workflows/check.yml) also checks Rust formatting and Clippy and builds unsigned iPhone and simulator apps.

An independent project by [Suhaas Badada](https://github.com/suhaasbadada). Not affiliated with Apple or Google.
