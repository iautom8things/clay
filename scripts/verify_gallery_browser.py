"""Phone acceptance via the shared playwright-cli installation, never npm Playwright."""
import argparse
import json
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--evidence", required=True, type=Path)
parser.add_argument("--session", default="gallery-check")
parser.add_argument("--base", default="http://127.0.0.1:4863")
parser.add_argument("--phase", default="after")
parser.add_argument("--acceptance-only", action="store_true")
args = parser.parse_args()
args.evidence.mkdir(parents=True, exist_ok=True)


def cli(*command):
    result = subprocess.run(["playwright-cli", f"-s={args.session}", *command], check=True, capture_output=True, text=True)
    if "### Error" in result.stdout:
        raise RuntimeError(result.stdout)
    return result.stdout


cli("run-code", 'async page => { const cdp = await page.context().newCDPSession(page); await cdp.send("Network.setCacheDisabled", {cacheDisabled: true}); }')

pages = ["founders", "gallery", "fit-coupon", "gallery/cleat-holder", "gallery/odd-tool-insert", "gallery/gridfinity-drawer", "gallery/latch-test"]
for path in ([] if args.acceptance_only else pages):
    cli("goto", f"{args.base}/{path}")
    for theme in ("light", "dark"):
        for width, height in ((390, 844), (1280, 800)):
            cli("resize", str(width), str(height))
            cli("eval", f'() => document.documentElement.setAttribute("data-theme", "{theme}")')
            cli("run-code", "async page => { await page.locator('img').evaluateAll(imgs => Promise.all(imgs.map(i => i.decode().catch(() => {})))); if (await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)) throw Error('Horizontal overflow'); }")
            filename = f'{args.phase}-{path.replace("/", "-")}-{width}-{theme}.png'
            cli("screenshot", f"--filename={args.evidence / filename}", "--full-page")
if not args.acceptance_only:
    print(f"Captured {len(pages)*4} {args.phase} screenshots", flush=True)
if args.phase != "after":
    raise SystemExit(0)

cli("resize", "390", "844")
cli("video-start")
for slug in ("cleat-holder", "odd-tool-insert", "gridfinity-drawer", "latch-test"):
    code = r'''async page => {
      const requests = [], errors = [];
      page.on('request', request => requests.push({url: request.url(), method: request.method()}));
      page.on('pageerror', error => errors.push(error.message));
      await page.goto(BASE + '/gallery/' + SLUG);
      await page.locator('#replay-controls').waitFor({state: 'visible'});
      await page.locator('[data-frame]').evaluateAll(imgs => Promise.all(imgs.map(i => i.decode())));
      if (requests.some(r => r.method !== 'GET' || /\/live|\/mcp|\/files|\/plugin-files/.test(r.url))) throw Error('Backend request');
      const loaded = requests.length;
      await page.context().setOffline(true);
      try {
        await page.locator('#replay-play').click();
        if (await page.locator('#replay-play').getAttribute('aria-pressed') !== 'true') throw Error('Play failed');
        await page.locator('#replay-progress').filter({hasText: 'Step 3 of 3'}).waitFor({timeout: 10000});
        if (await page.locator('#replay-play').getAttribute('aria-pressed') !== 'false') throw Error('End did not pause');
        await page.locator('#replay-previous').click();
        if (await page.locator('#replay-progress').textContent() !== 'Step 2 of 3') throw Error('Previous failed');
        if (await page.locator('#replay-play').textContent() !== 'Play walkthrough') throw Error('Stale label');
        await page.locator('#replay-play').focus();
        await page.keyboard.press('Enter');
        await page.locator('#replay-play').click();
        if (await page.locator('#replay-play').getAttribute('aria-pressed') !== 'false') throw Error('Pause failed');
        await page.locator('#replay-next').click();
        if (!await page.locator('#replay-next').isDisabled()) throw Error('End boundary');
        const frame = page.locator('[data-frame="2"]');
        if (!await frame.isVisible() || !await frame.evaluate(i => i.naturalWidth > 0)) throw Error('Cached frame missing');
        if (requests.length !== loaded) throw Error('Replay requested network');
        if (errors.length) throw Error(errors.join('\n'));
        return {slug: SLUG, offlineReplay: true, requests, errors};
      } finally {
        await page.context().setOffline(false);
        page.removeAllListeners('request');
        page.removeAllListeners('pageerror');
      }
    }'''.replace("BASE", json.dumps(args.base)).replace("SLUG", json.dumps(slug))
    result = cli("run-code", code)
    if "### Error" in result:
        raise RuntimeError(result)
    (args.evidence / f"acceptance-{slug}.txt").write_text(result)
    cli("screenshot", f"--filename={args.evidence / ('offline-' + slug + '-390.png')}")
    print(f"Verified {slug} offline", flush=True)
cli("video-stop", f"--filename={args.evidence / 'four-replays-phone.webm'}")
(args.evidence / "console.txt").write_text(cli("console", "error"))
print("Offline acceptance passed for all four seeds", flush=True)
