"""Check actual Web Audio buffers and layout using Playwright Chromium."""
import os
from pathlib import Path

from playwright.sync_api import sync_playwright

root = Path(__file__).resolve().parents[1]
with sync_playwright() as playwright:
    browser = playwright.chromium.launch(executable_path=os.getenv("CHROMIUM"))
    page = browser.new_page(viewport={"width": 1200, "height": 630})
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.add_init_script("""
        const start = AudioBufferSourceNode.prototype.start;
        window.cues = [];
        AudioBufferSourceNode.prototype.start = function(...args) {
            const rate = this.buffer.sampleRate;
            window.cues.push([0,1].map(channel => [0,.32].map(t =>
                Math.max(...this.buffer.getChannelData(channel).slice(t*rate,(t+.25)*rate))
            )));
            return start.apply(this,args);
        };
    """)
    page.goto((root / "index.html").as_uri())
    if os.getenv("UPDATE_PREVIEW") == "1":
        page.screenshot(path=root / "preview.png")
    for width in (1200, 375, 320):
        page.set_viewport_size({"width": width, "height": 680})
        assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
        for label in ("Left ahead", "Right ahead", "Left now", "Right now"):
            page.get_by_role("button", name=label).click()
            page.wait_for_function("cues.length > 0", timeout=3000)
            peaks = page.evaluate("cues.pop()")
            side = int(label.startswith("Right"))
            assert peaks[side][0] > 7 * peaks[1 - side][0]
            assert (peaks[side][1] > .05) == label.endswith("now")
            assert page.locator("h2").inner_text() == label
    assert not errors, errors
    browser.close()
    print("12 browser cue checks passed")
