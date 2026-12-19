async page => {
  await page.setViewportSize({width: 1440, height: 900});
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Network.enable');
  await cdp.send('Network.setCacheDisabled', {cacheDisabled: true});
  const samples = [];
  await page.goto('http://localhost:4758/');
  for (let i = 0; i < 10; i++) {
    const pinned = i % 2 === 1;
    await page.evaluate(pinned => {
      if (pinned) sessionStorage.setItem('phx:fallback:LongPoll', 'true');
      else sessionStorage.removeItem('phx:fallback:LongPoll');
    }, pinned);
    await cdp.send('Network.clearBrowserCache');
    await page.reload({waitUntil: 'load', timeout: 120000});
    await page.waitForFunction(() => document.querySelector('[data-phx-main].phx-connected'), null, {timeout: 120000});
    await page.waitForTimeout(2500);
    samples.push(await page.evaluate(async pinned => {
      const timings = performance.getEntriesByType('resource');
      const nav = performance.getEntriesByType('navigation')[0];
      const app = timings.find(r => /\/assets\/js\/app(?:-[a-f0-9]+)?\.js/.test(r.name));
      const pings = [];
      for (let j = 0; j < 12; j++) {
        pings.push(await new Promise((resolve, reject) => {
          const start = performance.now();
          const timer = setTimeout(() => reject(new Error('ping timed out')), 10000);
          liveSocket.socket.ping(() => { clearTimeout(timer); resolve(performance.now() - start); });
        }));
      }
      return {
        pinned: Number(pinned), transport: liveSocket.socket.transport.name,
        cold_index_bytes: nav.transferSize + timings.filter(r => !r.name.includes('/live/')).reduce((n, r) => n + r.transferSize, 0),
        app_js_wire_bytes: app.transferSize,
        app_js_decoded_bytes: app.decodedBodySize,
        html_bytes: nav.decodedBodySize, pings_ms: pings,
        debug_attributes: document.querySelectorAll('[data-phx-loc]').length,
        debug_annotations: document.documentElement.outerHTML.split('<!-- @caller').length - 1
      };
    }, pinned));
  }
  const median = values => values.sort((a, b) => a - b)[Math.floor(values.length / 2)];
  await cdp.detach();
  return {
    samples,
    median_cold_index_bytes: median(samples.map(s => s.cold_index_bytes)),
    median_app_js_wire_bytes: median(samples.map(s => s.app_js_wire_bytes)),
    websocket_connects: samples.filter(s => s.transport === 'WebSocket').length,
    total_connects: samples.length,
    median_ping_ms: median(samples.flatMap(s => s.pings_ms)),
    fresh_median_ping_ms: median(samples.filter(s => !s.pinned).flatMap(s => s.pings_ms)),
    pinned_median_ping_ms: median(samples.filter(s => s.pinned).flatMap(s => s.pings_ms))
  };
}
