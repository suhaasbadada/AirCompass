"""Check actual Web Audio buffers and layout using offline Playwright Chromium."""
import cmath
import os
from pathlib import Path

from playwright.sync_api import sync_playwright

root = Path(__file__).resolve().parents[1]

# Duration in ms, icon, and the expected spectral profile of each note:
# (onset ms, Hz, amplitude, phase in radians) over 10-60 ms after onset.
# Phase catches timing shifts even when the pitch and level still match.
profiles = {
    "Left ahead": (180, "left", [(0, 660, .07870, -.945)]),
    "Right ahead": (180, "right", [(0, 880, .07812, -.735)]),
    "Left now": (305, "left", [(0, 660, .05290, -.958), (150, 660, .07523, -.949)]),
    "Right now": (305, "right", [(0, 880, .05241, -.751), (150, 880, .07464, -.740)]),
    "U-turn ahead": (330, "uturn", [
        (0, 740, .03682, -.880), (88, 493.88, .03545, -1.103), (180, 740, .04718, -.873)
    ]),
    "Walking back": (315, "warning", [(0, 440, .05039, -1.154), (135, 293.66, .05576, -1.280)]),
    "Arrived": (410, "flag", [
        (0, 392, .03883, -1.190), (72, 587.33, .03361, -1.009), (145, 784, .03714, -.819)
    ]),
}


def check_audio(label, rate, channels):
    duration, _, notes = profiles[label]
    assert rate == 48000 and len(channels) == 2, label
    assert all(len(channel) == duration * 48 for channel in channels), label
    primary, other = channels[::-1] if label.startswith("Right") else channels
    ratio = .12 if label.startswith(("Left", "Right")) else 1
    assert all(abs(a * ratio - b) < 1e-8 for a, b in zip(primary, other)), label
    assert primary[0] == primary[-1] == 0 and max(map(abs, primary)) < .13, label
    if label.endswith("now"):
        assert not any(primary[115 * 48:150 * 48]), label
    for onset, hz, level, phase in notes:
        window = primary[(onset + 10) * 48:(onset + 60) * 48]
        tone = sum(x * cmath.exp(-1j * cmath.tau * hz * i / rate)
                   for i, x in enumerate(window, 10 * 48)) * 2 / len(window)
        assert abs(tone - cmath.rect(level, phase)) < .0002, (label, onset, tone)


with sync_playwright() as playwright:
    browser = playwright.chromium.launch(executable_path=os.getenv("CHROMIUM"))
    page = browser.new_page(viewport={"width": 1200, "height": 630}, offline=True)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.add_init_script("""
        const start = AudioBufferSourceNode.prototype.start;
        window.played = [];
        AudioBufferSourceNode.prototype.start = function(...args) {
            start.apply(this, args);
            window.played.push(this.buffer);
        };
    """)
    page.goto((root / "index.html").as_uri())
    assert page.get_by_role("button").all_text_contents() == list(profiles)
    assert page.evaluate("document.documentElement.scrollHeight <= innerHeight")
    preview = page.screenshot() if os.getenv("UPDATE_PREVIEW") == "1" else None
    for label, (_, icon, _) in profiles.items():
        page.get_by_role("button", name=label, exact=True).click()
        page.wait_for_function("played.length === 1", timeout=3000)
        check_audio(label, *page.evaluate("""() => {
            const buffer = played.pop();
            return [buffer.sampleRate, Array.from({length: buffer.numberOfChannels},
                (_, i) => Array.from(buffer.getChannelData(i)))];
        }"""))
        assert page.locator("h2").inner_text() == label
        assert page.locator("button[aria-pressed=true]").inner_text() == label
        assert page.locator(".dial use").get_attribute("href") == "#" + icon
        assert page.locator(".dial").evaluate("""dial => {
            const box = dial.getBoundingClientRect();
            const icon = dial.querySelector('use').getBoundingClientRect();
            return icon.width > 0 && icon.height > 0 &&
                icon.left > box.left && icon.right < box.right &&
                icon.top > box.top && icon.bottom < box.bottom;
        }"""), label
    for width in (1200, 768, 375, 320):
        page.set_viewport_size({"width": width, "height": 630})
        assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), width
        assert page.get_by_role("button").evaluate_all("""buttons => buttons.every(b =>
            b.clientHeight >= 44 && b.scrollWidth <= b.clientWidth &&
            b.scrollHeight <= b.clientHeight)"""), width
    assert not errors, errors
    browser.close()
    if preview:
        (root / "preview.png").write_bytes(preview)
    print("7 offline stereo cue profiles and 4 browser layouts passed")
