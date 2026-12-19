#!/usr/bin/env node
// CDP wire accounting, Phoenix pings and post-render probes. No measuring animation loop.
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const {spawnSync} = require('node:child_process');
const {gzipSync} = require('node:zlib');
const {pathToFileURL} = require('node:url');
const budgets = require('./budgets.json');
const navigationFixtures = ['index', 'p50', 'p90', 'large', 'phone_refusal'];
const feedLayouts = ['main_plus_three', 'four_contenders'];
const activityLayouts = {
  four_fps: feedLayouts, four_p95_ms: feedLayouts,
  rest_frames: ['single', ...feedLayouts],
  rest_scheduler_callbacks: ['single', ...feedLayouts],
  orbit_long_task_ms: ['single', ...feedLayouts]
};

function summarize(values) {
  if (!Array.isArray(values) || !values.length || values.some(v => typeof v !== 'number' || !Number.isFinite(v))) return null;
  const sorted = [...values].sort((a, b) => a - b);
  const rank = q => sorted[Math.ceil(sorted.length * q) - 1];
  const n = sorted.length;
  return {n, min: sorted[0], median: n % 2 ? sorted[(n - 1) / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2,
    p90: rank(.9), p95: rank(.95), max: sorted[n - 1], mean: sorted.reduce((a, b) => a + b, 0) / n};
}

function evaluate(samples, rules = budgets.rules, phase = 'baseline') {
  const results = [];
  for (const profile of ['desktop', 'phone']) for (const cache of ['cold', 'warm']) {
    for (const rule of rules) {
      const limit = rule[`${profile}_${cache}`] ?? rule[profile];
      if (limit === undefined || (rule.cache && rule.cache !== cache) || (rule.phase && rule.phase !== phase)) continue;
      const selected = samples.filter(s => s.profile === profile && s.cache === cache &&
        s.kind === (rule.kind || 'navigation'));
      const layouts = rule.kind === 'activity' ? activityLayouts[rule.metric] : null;
      const fixtures = rule.kind === 'activity' || rule.scope === 'aggregate' ? [null] :
        rule.fixture ? [rule.fixture] : [...new Set([...navigationFixtures, ...selected.map(s => s.fixture).filter(Boolean)])];
      for (const fixture of fixtures) for (const layout of layouts || [null]) {
        const cases = selected.filter(s => !fixture || s.fixture === fixture);
        const values = cases.flatMap(s => {
          const metric = layout ? s.layout_metrics?.find(l => l.layout === layout)?.[rule.metric] : s[rule.metric];
          return Array.isArray(metric) ? (metric.length ? metric : [null]) : [metric ?? null];
        });
        const stats = summarize(values);
        const value = stats?.[rule.stat];
        const pass = stats !== null && ({'<': () => value < limit, '<=': () => value <= limit, '>=': () => value >= limit}[rule.op])();
        results.push({id: rule.id, profile, cache, ...(fixture ? {fixture} : {}), ...(layout ? {layout} : {}),
          limit, op: rule.op, value: value ?? null, samples: values.length,
          status: stats === null ? 'missing' : pass ? 'pass' : 'fail', stats});
      }
    }
  }
  return results;
}

function bundleMetrics(sample, containsViewer = false) {
  const urls = list => Array.isArray(list) && list.length ? [...new Set(list.map(url => url.split('?')[0]))] : null;
  const shell = urls(sample.shell_js_urls);
  const studio = urls(sample.required_js_urls);
  const total = list => {
    if (!list?.length) return null;
    const sizes = list.map(url => {
      const resource = sample.resources.find(r => r.url === url);
      const response = sample.http.find(r => r.url === url);
      return response?.encoding === 'gzip' ? resource?.encoded ?? null : null;
    });
    return sizes.every(Number.isFinite) ? sizes.reduce((a, b) => a + b, 0) : null;
  };
  const appResource = sample.resources.find(r => /\/app(?:-[\w]+)?\.js$/.test(r.url));
  return {
    app_gzip_bytes: total(shell),
    // Shared imports already counted with the shell are not extra Studio bytes.
    studio_gzip_bytes: shell && studio ? total(studio.filter(url => !shell.includes(url))) : null,
    viewer_bytes: sample.viewer_bytes === null && containsViewer ? appResource?.encoded ?? null : sample.viewer_bytes,
  };
}

function command(bin, args, options = {}) {
  const result = spawnSync(bin, args, {encoding: 'utf8', timeout: 240000, maxBuffer: 32 * 1024 * 1024, ...options});
  if (result.error || result.status !== 0) throw new Error(`${bin}: ${result.error?.message || (result.stderr + result.stdout)}`);
  return result.stdout.trim();
}
function cli(...args) {
  const output = command('playwright-cli', ['-s=a1perf', ...args], {timeout: 900000});
  if (output.includes('### Error')) throw new Error(output);
  return output;
}
function optional(bin, args) {try {return command(bin, args);} catch {return null;}}
function save(file, value) {
  fs.writeFileSync(file + '.tmp', JSON.stringify(value, null, 2) + '\n');
  fs.renameSync(file + '.tmp', file);
}

// Executed by playwright-cli in its existing named browser, not by a second
// Playwright installation. Every measured navigation gets a fresh context.
async function browserProbe(sessionPage, cfg) {
  const context = await sessionPage.context().browser().newContext({viewport: cfg.profileConfig.viewport,
    deviceScaleFactor: cfg.profileConfig.dpr, colorScheme: cfg.theme,
    isMobile: cfg.profile === 'phone', hasTouch: cfg.profile === 'phone'});
  const page = await context.newPage();
  const cdp = await context.newCDPSession(page);
  const wire = {}, frames = [], errors = [], pending = new Set();
  let completedAt = Date.now();
  cdp.on('Network.requestWillBeSent', e => {if (!e.request.url.includes('/live/longpoll')) pending.add(e.requestId);});
  const stamp = () => Date.now();
  cdp.on('Network.responseReceived', e => {
    wire[e.requestId] = {...wire[e.requestId], url: e.response.url.split('?')[0], type: e.type,
      status: e.response.status, encoding: e.response.headers['content-encoding'] || '',
      cached: !!(e.response.fromDiskCache || e.response.fromServiceWorker)};
  });
  cdp.on('Network.loadingFinished', e => {pending.delete(e.requestId); completedAt = Date.now(); wire[e.requestId] = {...wire[e.requestId], bytes: e.encodedDataLength};});
  cdp.on('Network.loadingFailed', e => {pending.delete(e.requestId); if (!e.canceled) errors.push(e.errorText);});
  for (const [event, direction] of [['Network.webSocketFrameSent', 'sent'], ['Network.webSocketFrameReceived', 'received']]) {
    cdp.on(event, e => {
      let p;
      try {p = JSON.parse(e.response.payloadData);} catch {return;}
      // Retain envelope/lengths only. Never write signed join/session tokens.
      frames.push({direction, t: e.timestamp, bytes: Array.from(e.response.payloadData).reduce((n, c) => n + (c.codePointAt(0) > 65535 ? 4 : c.charCodeAt(0) > 2047 ? 3 : c.charCodeAt(0) > 127 ? 2 : 1), 0),
        ref: p[1], event: p[3], name: p[4]?.event ?? null});
    });
  }
  page.on('pageerror', e => errors.push(String(e)));
  let tracing = false, timelineActive = false;
  const saveArtifact = async (data, file) => {
    const [download, url] = await Promise.all([
      sessionPage.waitForEvent('download', {timeout: 120000}),
      sessionPage.evaluate(data => {
        const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([JSON.stringify(data)], {type: 'application/json'}));
        a.download = 'sample.json'; a.click(); return a.href;
      }, data)
    ]);
    try {await download.saveAs(file);} finally {await sessionPage.evaluate(url => URL.revokeObjectURL(url), url);}
  };
  const finishTimeline = async () => {
    const complete = new Promise(resolve => cdp.on('Tracing.tracingComplete', resolve));
    await cdp.send('Tracing.end');
    const {stream} = await complete; timelineActive = false;
    if (!stream) throw new Error('Chrome returned no timeline stream');
    await sessionPage.evaluate(() => {window.__studioTraceChunks = [];});
    try {
      let eof = false;
      while (!eof) {
        const chunk = await cdp.send('IO.read', {handle: stream, size: 262144});
        await sessionPage.evaluate(({data, base64Encoded}) => {
          window.__studioTraceChunks.push(base64Encoded ? Uint8Array.from(atob(data), c => c.charCodeAt(0)) : data);
        }, chunk);
        eof = chunk.eof;
      }
      const [download, url] = await Promise.all([
        sessionPage.waitForEvent('download', {timeout: 120000}),
        sessionPage.evaluate(() => {
          const a = document.createElement('a');
          a.href = URL.createObjectURL(new Blob(window.__studioTraceChunks, {type: 'application/json'}));
          delete window.__studioTraceChunks;
          a.download = 'timeline.json'; a.click(); return a.href;
        })
      ]);
      try {await download.saveAs(cfg.trace.replace(/\.zip$/, '.trace.json'));}
      finally {await sessionPage.evaluate(url => URL.revokeObjectURL(url), url);}
    } finally {await cdp.send('IO.close', {handle: stream});}
  };
  try {
    await cdp.send('Network.enable');
    await cdp.send('Performance.enable');
    await cdp.send('Emulation.setCPUThrottlingRate', {rate: cfg.profileConfig.cpu});
    if (cfg.profileConfig.latency) await cdp.send('Network.emulateNetworkConditions', {offline: false,
      latency: cfg.profileConfig.latency, downloadThroughput: cfg.profileConfig.download, uploadThroughput: 2500000});
    await cdp.send('Network.clearBrowserCache');
    await cdp.send('Network.setCacheDisabled', {cacheDisabled: cfg.cache === 'cold'});
    await page.addInitScript(() => {
      sessionStorage.removeItem('phx:fallback:LongPoll');
      const p = window.__studioPerf = {connected: null, scene: null, draws: [], raf: 0, last: null, tasks: []};
      window.__perfViewer = () => {
        const el = document.querySelector('[phx-hook="ModelViewer"]');
        let hook;
        if (el && window.liveSocket) window.liveSocket.owner(el, v => {hook = v?.getHook(el);});
        return hook?.viewer;
      };
      const connected = () => {
        if (p.connected === null && document.querySelector('[data-phx-main].phx-connected')) p.connected = performance.now();
      };
      new MutationObserver(connected).observe(document, {attributes: true, childList: true, subtree: true, attributeFilter: ['class']});
      try {new PerformanceObserver(list => p.tasks.push(...list.getEntries().map(e => ({start: e.startTime, duration: e.duration})))).observe({type: 'longtask', buffered: true});} catch {}
      const raf = window.requestAnimationFrame.bind(window);
      window.requestAnimationFrame = cb => raf(t => {
        p.raf++;
        try {cb(t);} finally {
          const v = window.__perfViewer(), n = v?.renderer?.info?.render?.frame;
          if (typeof n === 'number' && n !== p.last) {
            const at = performance.now();
            if (p.last !== null || n > 0) p.draws.push(at);
            p.last = n;
            if (p.scene === null && v.state.hasContent && v.state.loading === 0 && !v.state.error) p.scene = at;
          }
        }
      });
    });
    const ready = async () => {
      await page.waitForFunction(() => window.__studioPerf.connected !== null, null, {timeout: 120000});
      if (cfg.fixture !== 'index') await page.waitForFunction(() => window.__studioPerf.scene !== null || window.__clayPerf?.phone_refused === 1,
        null, {timeout: 120000});
      const deadline = Date.now() + 120000;
      while (pending.size || Date.now() - completedAt < 2500) {
        if (Date.now() > deadline) throw new Error('HTTP resources did not settle');
        await page.waitForTimeout(250);
      }
    };
    if (cfg.cache === 'warm' || cfg.poster === 'present') {
      await page.goto(cfg.url, {waitUntil: 'load', timeout: 120000}); await ready();
      if (cfg.cache === 'cold') await cdp.send('Network.clearBrowserCache');
    }
    // Trace screenshots are the filmstrip. Keep a trace for every raw sample.
    await context.tracing.start({screenshots: true, snapshots: false, sources: false});
    tracing = true;
    await cdp.send('Tracing.start', {categories: 'devtools.timeline,blink.user_timing', transferMode: 'ReturnAsStream'});
    timelineActive = true;
    for (const key of Object.keys(wire)) delete wire[key];
    frames.length = 0; errors.length = 0; pending.clear(); completedAt = Date.now();
    const started = stamp();
    if (cfg.cache === 'warm' || cfg.poster === 'present') await page.reload({waitUntil: 'load', timeout: 120000});
    else await page.goto(cfg.url, {waitUntil: 'load', timeout: 120000});
    await ready();
    const metrics = await page.evaluate(() => {
      const p = window.__studioPerf, v = window.__perfViewer();
      const gl = v?.renderer?.getContext(), debug = gl?.getExtension('WEBGL_debug_renderer_info');
      return {fcp_ms: performance.getEntriesByName('first-contentful-paint')[0]?.startTime ?? null,
        connected_ms: p.connected, controls_ms: window.__clayPerf?.controls_ms ?? null,
        scene_ms: window.__clayPerf?.first_content_ms ?? p.scene, poster: window.__clayPerf?.poster ?? 'absent',
        transport: window.liveSocket.socket.transport.name, longtasks: p.tasks,
        gpu: debug ? gl.getParameter(debug.UNMASKED_RENDERER_WEBGL) : null,
        dpr: devicePixelRatio, viewport: {width: innerWidth, height: innerHeight}, touch_points: navigator.maxTouchPoints, visibility: document.visibilityState,
        browser: navigator.userAgent, navigation_url: location.href, scene_objects: v?.objects?.list().length ?? null,
        phone_refused: window.__clayPerf?.phone_refused ?? null,
        viewer_bytes: window.__clayPerf?.index_viewer_bytes ?? null,
        shell_js_urls: window.__clayPerf?.shell_js_urls ?? null,
        required_js_urls: window.__clayPerf?.required_js_urls ?? null,
        renderer_info: v ? {memory: v.renderer.info.memory, render: v.renderer.info.render} : null,
        resources: performance.getEntriesByType('resource').map(r => ({url: r.name.split('?')[0],
          transfer: r.transferSize, encoded: r.encodedBodySize, decoded: r.decodedBodySize}))};
    });
    const out = {...cfg, profileConfig: undefined, output: undefined, ...metrics, started,
      browser_version: sessionPage.context().browser().version(),
      http: Object.values(wire), frames, errors, heap: await cdp.send('Runtime.getHeapUsage')};
    out.http_bytes = out.http.reduce((n, r) => n + (r.bytes || 0), 0);
    out.websocket = out.transport === 'WebSocket' ? 1 : 0;
    out.ping_ms = await page.evaluate(async () => {
      const results = [];
      for (let i = 0; i < 12; i++) results.push(await new Promise(resolve => {
        const t = performance.now(), timer = setTimeout(() => resolve(null), 10000);
        window.liveSocket.socket.ping(() => {clearTimeout(timer); resolve(performance.now() - t);});
      }));
      return results;
    });
    if (cfg.kind === 'activity') {
      const rest = async (layout = 'single') => {
        const read = () => page.evaluate(layout => ({n: __studioPerf.draws.length, raf: __studioPerf.raf,
          scheduler: window.__clayPerf?.scheduler_callbacks ?? null,
          renderer: layout === 'single' ? window.__perfViewer()?.renderer?.info?.render?.frame ?? null :
            window.__clayPerf?.renderer_frames ?? null, at: performance.now()}), layout);
        const start = await read();
        await page.waitForTimeout(cfg.restMs);
        const end = await read();
        const delta = key => Number.isFinite(start[key]) && Number.isFinite(end[key]) && end[key] >= start[key] ? end[key] - start[key] : null;
        return {rest_samples: {start, end}, rest_elapsed_ms: end.at - start.at,
          rest_frames: delta('renderer'), rest_scheduler_callbacks: delta('scheduler'),
          rest_app_raf_callbacks: delta('raf')};
      };
      Object.assign(out, await rest());
      out.orbits = [];
      const canvas = page.locator('#viewer canvas').first();
      const box = await canvas.boundingBox();
      const orbit = async (requiredViews = null) => {
        const x = box.x + box.width * .55, y = box.y + box.height * .35;
        if (cfg.profile === 'phone') await cdp.send('Input.dispatchTouchEvent', {type: 'touchStart', touchPoints: [{x, y, id: 1}]});
        else {await page.mouse.move(x, y); await page.mouse.down();}
        const begin = await page.evaluate(() => ({at: performance.now(), n: __studioPerf.draws.length,
          batch: Array.isArray(window.__clayPerf?.frame_batches) ? window.__clayPerf.frame_batches.length : null,
          camera: __perfViewer().camera.position.toArray()}));
        const until = Date.now() + cfg.orbitMs;
        while (Date.now() < until) {
          const t = 1 - (until - Date.now()) / cfg.orbitMs;
          const point = {x: x + Math.min(180, box.width * .25) * Math.sin(t * Math.PI * 2), y: y + 55 * Math.sin(t * Math.PI)};
          if (cfg.profile === 'phone') await cdp.send('Input.dispatchTouchEvent', {type: 'touchMove', touchPoints: [{...point, id: 1}]});
          else await page.mouse.move(point.x, point.y);
        }
        const finish = await page.evaluate(begin => ({at: performance.now(), draws: __studioPerf.draws.slice(begin.n),
          frame_batches: begin.batch !== null && Array.isArray(window.__clayPerf?.frame_batches) &&
            window.__clayPerf.frame_batches.length >= begin.batch ? window.__clayPerf.frame_batches.slice(begin.batch) : null,
          tasks: __studioPerf.tasks.filter(t => t.start >= begin.at), camera: __perfViewer().camera.position.toArray()}), begin);
        if (cfg.profile === 'phone') await cdp.send('Input.dispatchTouchEvent', {type: 'touchEnd', touchPoints: []});
        else await page.mouse.up();
        return {begin, ...finish, required_views: requiredViews, moved: begin.camera.some((v, j) => Math.abs(v - finish.camera[j]) > .001)};
      };
      for (let i = 0; i < cfg.orbits; i++) out.orbits.push(await orbit());
      out.taps = [];
      for (let i = 0; i < cfg.taps; i++) {
        const selector = i % 2 ? '#tab-chat' : '#tab-objects';
        await page.evaluate(selector => {
          const el = document.querySelector(selector);
          const p = window.__tapPerf = {start: null, painted: null};
          el.addEventListener('pointerdown', e => {
            if (!e.isTrusted) return;
            p.start = e.timeStamp;
          }, {capture: true, once: true});
          const observer = new MutationObserver(() => {
            if (p.start === null || p.painted !== null || el.getAttribute('aria-selected') !== 'true') return;
            // Next task after rAF bounds the first presentation opportunity.
            // The filmstrip must confirm the state was actually visible.
            observer.disconnect();
            requestAnimationFrame(() => setTimeout(() => {p.painted = performance.now() - p.start;}, 0));
          });
          observer.observe(el, {attributes: true, attributeFilter: ['aria-selected']});
        }, selector);
        const frameStart = frames.length;
        if (cfg.profile === 'phone') await page.locator(selector).tap();
        else await page.locator(selector).click();
        await page.waitForFunction(() => __tapPerf.painted !== null);
        const tap = await page.evaluate(() => ({...__tapPerf}));
        const sent = frames.slice(frameStart).find(f => f.direction === 'sent' && f.event === 'event' && f.name === 'tab');
        const reply = sent && frames.slice(frameStart).find(f => f.direction === 'received' && f.event === 'phx_reply' && f.ref === sent.ref);
        out.taps.push({...tap, confirmation_ms: reply ? (reply.t - sent.t) * 1000 : null});
      }
      out.instrumentation = Object.fromEntries(['four_fps', 'four_p95_ms', 'gpu_peak_bytes', 'cpu_peak_bytes',
        'webkit_tab_bytes', 'retained_growth_bytes', 'presence_fps', 'rim_after_10s_frames', 'band_after_30s_frames'].map(k => [k, null]));
      const adapter = await page.evaluate(() => ['enterFeeds', 'leaveFeeds', 'snapshot'].every(k => typeof window.__clayPerf?.[k] === 'function'));
      const snapshot = () => page.evaluate(() => window.__clayPerf.snapshot());
      const enter = plan => page.evaluate(plan => window.__clayPerf.enterFeeds(plan), plan);
      const leave = () => page.evaluate(() => window.__clayPerf.leaveFeeds());
      if (adapter) {
        out.feed_layouts = [];
        for (const [layout, plan] of Object.entries(cfg.feeds)) {
          await enter(plan); // Resolves only after real uploads and all four views draw.
          const idle = await rest(layout);
          const traces = [];
          for (let i = 0; i < cfg.orbits; i++) traces.push(await orbit(plan.visible.map(v => v.id)));
          out.feed_layouts.push({layout, plan, ...idle, orbits: traces, ledger: await snapshot()});
          await leave();
        }
        out.instrumentation.gpu_peak_bytes = out.feed_layouts.map(l => l.ledger.gpu_peak_bytes ?? null);
        out.instrumentation.cpu_peak_bytes = out.feed_layouts.map(l => l.ledger.cpu_peak_bytes ?? null);
        await cdp.send('HeapProfiler.collectGarbage');
        const before = await snapshot();
        out.eviction_rounds = [];
        for (let i = 0; i < 20; i++) {
          await enter(cfg.feeds.four_contenders);
          await leave();
          out.eviction_rounds.push(await snapshot());
        }
        await cdp.send('HeapProfiler.collectGarbage');
        const after = await snapshot();
        out.eviction = {before, after};
        out.instrumentation.retained_growth_bytes = Number.isFinite(before.retained_bytes) && Number.isFinite(after.retained_bytes) ? after.retained_bytes - before.retained_bytes : null;
      }
      if (await page.evaluate(() => typeof window.__clayPerf?.beginPresence === 'function' && typeof window.__clayPerf?.snapshot === 'function')) {
        await page.evaluate(() => window.__clayPerf.beginPresence());
        const zero = await snapshot();
        await page.waitForTimeout(10000); const ten = await snapshot();
        await page.waitForTimeout(20000); const thirty = await snapshot();
        await page.waitForTimeout(30000); const sixty = await snapshot();
        out.presence = {zero, ten, thirty, sixty};
        const delta = (a, b, key) => Number.isFinite(a[key]) && Number.isFinite(b[key]) ? b[key] - a[key] : null;
        out.instrumentation.presence_fps = [[zero, ten, 10], [ten, thirty, 20], [thirty, sixty, 30]].map(([a, b, seconds]) => {
          const frames = delta(a, b, 'presence_frames'); return frames === null ? null : frames / seconds;
        });
        out.instrumentation.rim_after_10s_frames = delta(ten, sixty, 'rim_frames');
        out.instrumentation.band_after_30s_frames = delta(thirty, sixty, 'band_frames');
      }
    }
    await context.tracing.stop({path: cfg.trace}); tracing = false;
    await finishTimeline();
    await saveArtifact(out, cfg.output);
    return 'Saved raw sample and trace';
  } finally {
    if (timelineActive) await finishTimeline().catch(() => {});
    if (tracing) await context.tracing.stop({path: cfg.trace}).catch(() => {});
    await cdp.detach().catch(() => {}); await context.close();
  }
}

function fourViewMetrics(orbit, plan) {
  const batches = orbit.frame_batches, required = plan?.visible?.map(v => v.id);
  // A global draw counter cannot prove that every tile rendered this batch.
  const valid = orbit.moved && required?.length === 4 && new Set(required).size === 4 &&
    Array.isArray(batches) && batches.length > 1 && batches.every((b, i) =>
      Number.isFinite(b.id) && Number.isFinite(b.at) && b.at >= orbit.begin.at && b.at <= orbit.at &&
      (!i || (b.id > batches[i - 1].id && b.at > batches[i - 1].at)) &&
      Array.isArray(b.views) && required.every(id => b.views.includes(id)));
  const intervals = valid ? batches.slice(1).map((b, i) => b.at - batches[i].at) : [];
  return {four_fps: valid ? batches.length * 1000 / (orbit.at - orbit.begin.at) : null,
    four_p95_ms: summarize(intervals)?.p95 ?? null};
}

function activityMetrics(sample) {
  const orbits = sample.orbits || [];
  const intervals = orbits.map(o => o.draws.slice(1).map((at, i) => at - o.draws[i]));
  const longTasks = traces => traces.map(o => Array.isArray(o.tasks) &&
    o.tasks.every(t => Number.isFinite(t.duration)) ? Math.max(0, ...o.tasks.map(t => t.duration)) : null);
  const idle = layout => ({rest_frames: layout?.rest_elapsed_ms >= budgets.samples.rest_ms ? layout.rest_frames ?? null : null,
    rest_scheduler_callbacks: layout?.rest_elapsed_ms >= budgets.samples.rest_ms ? layout.rest_scheduler_callbacks ?? null : null});
  const layoutMetrics = [{layout: 'single', ...idle(sample), orbit_long_task_ms: longTasks(orbits)},
    ...feedLayouts.map(layout => {
      const feed = sample.feed_layouts?.find(l => l.layout === layout);
      const frames = feed?.orbits?.map(o => fourViewMetrics(o, feed.plan)) || [];
      return {layout, ...idle(feed), orbit_long_task_ms: longTasks(feed?.orbits || []),
        four_fps: frames.map(f => f.four_fps), four_p95_ms: frames.map(f => f.four_p95_ms)};
    })];
  return {...sample, ...sample.instrumentation, layout_metrics: layoutMetrics,
    four_fps: layoutMetrics.slice(1).flatMap(l => l.four_fps.length ? l.four_fps : [null]),
    four_p95_ms: layoutMetrics.slice(1).flatMap(l => l.four_p95_ms.length ? l.four_p95_ms : [null]),
    orbit_fps: orbits.map(o => o.moved ? o.draws.length * 1000 / (o.at - o.begin.at) : null),
    orbit_p95_ms: intervals.map(v => summarize(v)?.p95 ?? null),
    slow_frame_fraction: intervals.map(v => v.length ? v.filter(n => n > 33.3).length / v.length : null),
    orbit_long_task_ms: layoutMetrics.flatMap(l => l.orbit_long_task_ms),
    tap_ms: (sample.taps || []).map(t => t.painted),
    confirmation_ms: (sample.taps || []).map(t => t.confirmation_ms)};
}

function counts(samples, config) {
  const failures = [];
  for (const profile of Object.keys(budgets.profiles)) for (const cache of ['cold', 'warm']) {
    for (const fixture of navigationFixtures) {
      const selected = samples.filter(s => s.kind === 'navigation' && s.profile === profile && s.cache === cache && s.fixture === fixture);
      if (selected.length < budgets.samples[cache]) failures.push(`${profile}/${cache}/${fixture}: ${selected.length}/${budgets.samples[cache]}`);
    }
    const activity = samples.find(s => s.kind === 'activity' && s.profile === profile && s.cache === cache);
    if (!activity || activity.taps?.length !== budgets.samples.taps || activity.orbits?.length !== budgets.samples.orbits || activity.rest_elapsed_ms < budgets.samples.rest_ms) {
      failures.push(`${profile}/${cache}: activity sample incomplete`);
    }
    for (const feed of activity?.feed_layouts || []) {
      if (!(feed.rest_elapsed_ms >= budgets.samples.rest_ms) || feed.orbits?.length !== budgets.samples.orbits) {
        failures.push(`${profile}/${cache}/${feed.layout}: activity sample incomplete`);
      }
    }
  }
  if (!config['service-sha'] || !config.build) failures.push('Running service SHA and build metadata are missing');
  if (!['absent', 'present'].includes(config.poster)) failures.push('Declare the measured poster case');
  if (samples.some(s => s.poster !== config.poster)) failures.push('Observed poster case differs from declared case');
  return failures;
}

function workspaceMatches(markup, workspace) {
  const marker = markup.replace(/<wbr\s*\/?>/g, '').match(/id="settings-workspace"[\s\S]*?class="[^"]*font-mono[^"]*"[^>]*>([^<]*)<\/span>/);
  const escaped = workspace.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&#39;');
  return marker?.[1] === escaped;
}

function parseArgs(argv) {
  const args = {runs: 20, profiles: 'desktop,phone', fixtures: 'index,p50,p90,large,phone_refusal', theme: 'light', poster: 'absent', phase: 'baseline'};
  const allowed = ['service-sha', 'build', 'poster', 'base-url', 'out', 'workspace', 'source-root', 'runs', 'profiles', 'fixtures', 'theme', 'phase', 'evaluate'];
  for (let i = 0; i < argv.length; i += 2) {
    const key = argv[i].replace(/^--/, '');
    if (!argv[i].startsWith('--') || !allowed.includes(key) || !argv[i + 1]) throw new Error(`Unknown or incomplete option: ${argv[i]}`);
    args[key] = argv[i + 1];
  }
  if (args['service-sha'] && !/^[0-9a-f]{40}$/.test(args['service-sha'])) throw new Error("--service-sha must be the running service's full 40-character commit SHA");
  args.runs = Number(args.runs);
  if (!Number.isInteger(args.runs) || args.runs < 1) throw new Error('--runs must be a positive integer');
  if (!['absent', 'present'].includes(args.poster)) throw new Error('--poster must be absent or present');
  if (!['light', 'dark'].includes(args.theme)) throw new Error('--theme must be light or dark');
  for (const name of args.profiles.split(',')) if (!budgets.profiles[name]) throw new Error(`Unknown profile ${name}`);
  for (const name of args.fixtures.split(',')) if (!['index', 'p50', 'p90', 'large', 'phone_refusal'].includes(name)) throw new Error(`Unknown fixture ${name}`);
  return args;
}

async function main(argv) {
  if (argv.includes('--help')) {
    console.log('run.sh --base-url http://127.0.0.1:PORT --out NEW_DIR --workspace CHECKOUT/tmp/WORKSPACE --source-root READ_ONLY_PROJECTS --service-sha FULL_SHA --build LABEL [--runs 20] [--profiles desktop,phone] [--fixtures index,p50,p90,large,phone_refusal] [--theme light|dark] [--poster absent|present] [--phase baseline|foundation]\nrun.sh --evaluate report.json');
    return 0;
  }
  const args = parseArgs(argv);
  if (args.evaluate) {
    const report = JSON.parse(fs.readFileSync(args.evaluate));
    const result = evaluate(report.samples, budgets.rules, report.config.phase);
    save(args.evaluate + '.evaluation.json', result);
    console.log(`budgets pass=${result.filter(r => r.status === 'pass').length} fail=${result.filter(r => r.status === 'fail').length} missing=${result.filter(r => r.status === 'missing').length}`);
    return result.every(r => r.status === 'pass') && !counts(report.samples, report.config).length ? 0 : 1;
  }
  for (const key of ['base-url', 'out', 'workspace', 'source-root', 'service-sha', 'build']) if (!args[key]) throw new Error(`--${key} is required`);
  const url = new URL(args['base-url']);
  if (url.protocol !== 'http:' || !['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname) || !url.port || url.port === '4747' || url.pathname !== '/') {
    throw new Error('Use an isolated loopback HTTP server, never Clay Local on 4747');
  }
  const repo = command('git', ['rev-parse', '--show-toplevel']);
  if (command('git', ['rev-parse', '--is-inside-work-tree']) !== 'true' || !fs.existsSync(path.join(repo, '.git')) || fs.statSync(path.join(repo, '.git')).isDirectory()) {
    throw new Error('Run only inside a linked worktree');
  }
  const workspace = path.resolve(args.workspace), tmp = path.join(repo, 'tmp');
  fs.mkdirSync(tmp, {recursive: true});
  fs.mkdirSync(workspace, {recursive: true});
  if (!fs.realpathSync(workspace).startsWith(fs.realpathSync(tmp) + path.sep)) throw new Error('Disposable workspace must be inside this worktree/tmp');
  const out = path.resolve(args.out);
  fs.mkdirSync(path.dirname(out), {recursive: true});
  fs.mkdirSync(out); // An output directory is never overwritten.
  const lock = path.join(tmp, 'studio-perf.lock');
  fs.mkdirSync(lock);
  const {prepareFixtures, feedFixtures, sha256, fixtureSources} = await import(pathToFileURL(path.join(__dirname, 'fixtures.mjs')));
  const report = {schema_version: 1, config: {...args}, started_at: new Date().toISOString(),
    commit: command('git', ['rev-parse', 'HEAD']), git_status: command('git', ['status', '--porcelain']),
    harness: Object.fromEntries(['run.sh', 'harness.js', 'fixtures.mjs', 'budgets.json'].map(f => [f, sha256(fs.readFileSync(path.join(__dirname, f)))])),
    machine: {hostname: os.hostname(), platform: os.platform(), os_release: os.release(), os_version: os.version(),
      node_version: process.version, zlib_version: process.versions.zlib, playwright_cli: optional('playwright-cli', ['--version']), cpu: os.cpus()[0].model, cores: os.cpus().length,
      ram_bytes: os.totalmem(), hardware: optional('system_profiler', ['SPHardwareDataType', 'SPDisplaysDataType']),
      power: optional('pmset', ['-g', 'custom']), power_active: optional('pmset', ['-g']),
      power_source: optional('pmset', ['-g', 'batt']), load_start: os.loadavg()},
    build: {service_sha: args['service-sha'], environment: args.build, transport: 'natural'},
    samples: [], fixtures: [], status: 'collecting'};
  const assetInfo = async () => {
    const result = {};
    for (const [name, route] of [['app', '/assets/js/app.js'], ['css', '/assets/css/app.css']]) {
      for (let attempt = 1; attempt <= 3; attempt++) {
        try {
          const response = await fetch(new URL(route, url), {signal: AbortSignal.timeout(120000)});
          if (!response.ok) throw new Error(`Asset ${route}: ${response.status}`);
          const bytes = Buffer.from(await response.arrayBuffer());
          result[name] = {sha256: sha256(bytes), decoded_bytes: bytes.length, candidate_gzip_bytes: gzipSync(bytes).length,
            encoding: response.headers.get('content-encoding'), contains_viewer: name === 'app' && bytes.includes(Buffer.from('WebGLRenderer'))};
          break;
        } catch (error) {
          if (attempt === 3) throw new Error(`Asset fingerprint ${route}: ${error.message} ${error.cause?.code || ''}`);
        }
      }
    }
    return result;
  };
  let browserOpen = false;
  const created = [];
  const persist = () => save(path.join(out, 'report.json'), report);
  // Preserve partial raw data and close this session on an interrupted run.
  let interrupted = false;
  const interrupt = () => {interrupted = true;};
  process.on('SIGINT', interrupt); process.on('SIGTERM', interrupt);
  try {
    fs.mkdirSync(path.join(out, 'tooling'));
    for (const name of Object.keys(report.harness)) fs.copyFileSync(path.join(__dirname, name), path.join(out, 'tooling', name));
    // Dead render cannot start the thumbnail queue. Verify isolation before
    // opening a LiveView connection that could queue work on the wrong server.
    const preflight = await fetch(url);
    const markup = await preflight.text();
    if (!preflight.ok || !workspaceMatches(markup, workspace)) throw new Error('Server workspace does not match disposable workspace');
    const sessions = command('playwright-cli', ['list']);
    if (/- a1perf:\s*\n\s*- status: open/.test(sessions)) throw new Error('a1perf session is already open');
    // Refuse all existing fixture names before copying any file.
    for (const name of Object.keys(fixtureSources)) {
      const dir = path.join(workspace, `perf_${name}`);
      if (fs.existsSync(dir)) throw new Error(`Refusing existing fixture: ${dir}`);
    }
    created.push(...Object.keys(fixtureSources).map(name => path.join(workspace, `perf_${name}`)));
    report.fixtures = prepareFixtures(args['source-root'], workspace);
    for (const fixture of report.fixtures) fs.cpSync(path.join(workspace, fixture.slug), path.join(out, 'fixtures', fixture.slug), {recursive: true});
    save(path.join(out, 'fixtures.json'), {fixtures: report.fixtures, feeds: feedFixtures(report.fixtures)});
    report.assets_start = await assetInfo();
    cli('open', 'about:blank'); browserOpen = true;
    // Check the server's own settings before measuring so a mistaken port
    // cannot silently measure or import a personal workspace.
    cli('run-code', `async page => {await page.goto(${JSON.stringify(url.href)}); if (!(await page.locator('#settings-workspace').textContent()).includes(${JSON.stringify(workspace)})) throw new Error('Server workspace does not match disposable workspace');}`);
    let index = 0;
    for (const profile of args.profiles.split(',')) {
      for (const fixture of args.fixtures.split(',')) for (const cache of ['cold', 'warm']) {
        for (let repeat = 1; repeat <= args.runs; repeat++) {
          await collect({profile, fixture, cache, repeat, kind: 'navigation'});
        }
      }
      if (args.fixtures.split(',').includes('p90')) for (const cache of ['cold', 'warm']) {
        await collect({profile, fixture: 'p90', cache, repeat: 1, kind: 'activity'});
      }
    }
    async function collect(job) {
      if (interrupted) throw new Error('Performance collection interrupted');
      const name = `${String(++index).padStart(3, '0')}-${job.profile}-${job.fixture}-${job.cache}-${job.kind}`;
      const output = path.join(out, name + '.json');
      const cfg = {...job, url: new URL(job.fixture === 'index' ? '/' : `/p/perf_${job.fixture}`, url).href,
        output, trace: path.join(out, name + '.zip'), theme: args.theme, poster: args.poster,
        feeds: feedFixtures(report.fixtures),
        profileConfig: budgets.profiles[job.profile], restMs: budgets.samples.rest_ms,
        orbitMs: budgets.samples.orbit_ms, orbits: budgets.samples.orbits, taps: budgets.samples.taps};
      console.log(`${name} load=${os.loadavg().map(v => v.toFixed(2)).join(',')}`);
      const before = os.loadavg();
      const log = cli('run-code', `async page => (${browserProbe.toString()})(page, ${JSON.stringify(cfg)})`);
      fs.writeFileSync(path.join(out, name + '.log'), log);
      let sample = JSON.parse(fs.readFileSync(output));
      sample.load_before = before; sample.load_after = os.loadavg();
      Object.assign(sample, bundleMetrics(sample, report.assets_start.app.contains_viewer));
      if (job.kind === 'activity') sample = activityMetrics(sample);
      save(output, sample);
      report.samples.push(sample); persist();
      if (job.fixture !== 'index' && sample.phone_refused !== 1 && sample.scene_objects !== report.fixtures.find(f => f.name === job.fixture).parts) throw new Error(`Fixture object count mismatch in ${name}`);
      if (sample.poster !== args.poster) throw new Error(`Poster case mismatch in ${name}: expected ${args.poster}, observed ${sample.poster}`);
      if (sample.errors.length) throw new Error(`Page errors in ${name}: ${sample.errors.join(', ')}`);
    }
    report.fixture_outputs_unchanged = report.fixtures.every(f =>
      sha256(fs.readFileSync(path.join(workspace, f.slug, '.clay/out/scene.json'))) === f.output_scene_sha256 &&
      f.dependencies.every(d => sha256(fs.readFileSync(path.join(workspace, f.slug, d.file))) === d.sha256));
    if (!report.fixture_outputs_unchanged) throw new Error('Fixture outputs changed during collection');
    report.assets_end = await assetInfo();
    if (JSON.stringify(report.assets_start) !== JSON.stringify(report.assets_end)) throw new Error('Served build changed during collection');
    report.status = 'collected';
  } catch (error) {
    report.status = 'error'; report.error = error.stack; console.error(error.message);
  } finally {
    if (browserOpen) {try {cli('close'); report.browser_closed = true;} catch (error) {report.close_error = error.message;}}
    for (const dir of created) fs.rmSync(dir, {recursive: true, force: true});
    report.fixture_copies_removed = created.every(dir => !fs.existsSync(dir));
    report.finished_at = new Date().toISOString(); report.machine.load_end = os.loadavg();
    report.budgets = evaluate(report.samples, budgets.rules, args.phase);
    report.incomplete = counts(report.samples, report.config);
    persist(); fs.rmdirSync(lock);
    process.removeListener('SIGINT', interrupt); process.removeListener('SIGTERM', interrupt);
  }
  console.log(`budgets pass=${report.budgets.filter(r => r.status === 'pass').length} fail=${report.budgets.filter(r => r.status === 'fail').length} missing=${report.budgets.filter(r => r.status === 'missing').length}`);
  return report.status === 'collected' && report.budgets.every(r => r.status === 'pass') && !report.incomplete.length ? 0 : 1;
}

module.exports = {bundleMetrics, summarize, evaluate, activityMetrics, counts, parseArgs, workspaceMatches, browserProbe};
if (require.main === module) main(process.argv.slice(2)).then(rc => {process.exitCode = rc;}).catch(e => {console.error(e); process.exitCode = 1;});
