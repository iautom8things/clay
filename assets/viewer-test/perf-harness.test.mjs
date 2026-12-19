import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {spawnSync} from 'node:child_process';
import harness from '../perf/studio/harness.js';
import {fixtureSources, prepareFixtures, feedFixtures, meshIdentity, sha256} from '../perf/studio/fixtures.mjs';

const {summarize, evaluate, activityMetrics, counts, workspaceMatches} = harness;
const budgets = JSON.parse(readFileSync(new URL('../perf/studio/budgets.json', import.meta.url)));
const rule = {id: 'idle', metric: 'frames', stat: 'max', op: '<=', desktop: 0};
const sample = frames => ({kind: 'navigation', fixture: 'index', profile: 'desktop', cache: 'cold', frames});

// @tag spec: "clay.perf_budgets.repeatability"
test('absent, empty, partial and invalid samples never become a passing zero', () => {
  for (const value of [undefined, null, [], [null], [0, null], [NaN], ['0'], [Infinity]]) {
    assert.equal(evaluate([sample(value)], [rule])[0].status, 'missing');
  }
  assert.equal(evaluate([], [rule])[0].status, 'missing');
  assert.equal(evaluate([sample(0)], [rule])[0].status, 'pass');
  assert.equal(evaluate([sample([0, 0])], [rule])[0].status, 'pass');
  assert.equal(evaluate([sample(1)], [rule])[0].status, 'fail');
});

// @tag spec: "clay.perf_budgets.repeatability"
test('statistics preserve raw input and use nearest-rank percentiles', () => {
  const values = [9, 1, 7, 3, 5, 6, 4, 8, 2, 10];
  assert.deepEqual(summarize(values), {n: 10, min: 1, median: 5.5, p90: 9, p95: 10, max: 10, mean: 5.5});
  assert.equal(values[0], 9);
  assert.equal(summarize([]), null);
});

// @tag spec: "clay.perf_budgets.ack"
test('one slow tap fails the absolute gate even when p90 passes', () => {
  const taps = Array(99).fill(10).concat(100);
  const rules = [{id: 'tap', metric: 'frames', stat: 'max', op: '<', desktop: 100}];
  assert.equal(evaluate([sample(taps)], rules)[0].status, 'fail');
  assert.equal(evaluate([sample(99.99)], rules)[0].status, 'pass');
});

// @tag spec: "clay.perf_budgets.repeatability"
test('warm phone thresholds and fixture filters apply independently', () => {
  const rules = [{id: 'paint', fixture: 'p90', metric: 'fcp_ms', stat: 'p90', op: '<=', phone: 2500, phone_warm: 1200}];
  const samples = ['cold', 'warm'].map(cache => ({kind: 'navigation', fixture: 'p90', profile: 'phone', cache, fcp_ms: 1300}));
  samples.push({kind: 'navigation', fixture: 'large', profile: 'phone', cache: 'cold', fcp_ms: 10000});
  const result = evaluate(samples, rules);
  assert.deepEqual(result.map(r => r.status), ['pass', 'fail']);
});

// @tag spec: "clay.perf_budgets.repeatability"
test('each navigation fixture fails independently when pooling would hide its p90', () => {
  const samples = ['index', 'p50', 'p90', 'large', 'phone_refusal'].flatMap(fixture =>
    Array.from({length: 20}, (_, i) => ({...sample(0), fixture,
      fcp_ms: fixture === 'p90' && i >= 17 ? 9000 : 100,
      controls_ms: fixture === 'p90' && i >= 17 ? 9000 : 100, websocket: 1, ping_ms: [1]})));
  assert.equal(summarize(samples.map(s => s.fcp_ms)).p90, 100);
  const verdicts = evaluate(samples, budgets.rules).filter(r => r.profile === 'desktop' && r.cache === 'cold');
  for (const id of ['paint', 'controls']) {
    const cases = verdicts.filter(r => r.id === id);
    assert.equal(cases.length, 5);
    assert.equal(cases.find(r => r.fixture === 'p90').status, 'fail');
    assert.deepEqual(cases.find(r => r.fixture === 'p90').stats,
      {n: 20, min: 100, median: 100, p90: 9000, p95: 9000, max: 9000, mean: 1435});
    assert.ok(cases.filter(r => r.fixture !== 'p90').every(r => r.status === 'pass'));
    const absent = evaluate(samples.filter(s => s.fixture !== 'p50')).find(r =>
      r.id === id && r.fixture === 'p50' && r.profile === 'desktop' && r.cache === 'cold');
    assert.equal(absent.status, 'missing');
  }
  for (const id of ['websocket', 'ping']) {
    const aggregate = verdicts.filter(r => r.id === id);
    assert.equal(aggregate.length, 1);
    assert.equal(aggregate[0].samples, 100);
    assert.equal(aggregate[0].fixture, undefined);
    assert.equal(aggregate[0].status, 'pass');
  }
});

const multiFeedSample = () => {
  const rest = {rest_elapsed_ms: 10000, rest_frames: 0, rest_scheduler_callbacks: 0};
  const orbit = views => ({begin: {at: 0}, at: 10000, moved: true, draws: [0, 5000, 10000], tasks: [],
    frame_batches: Array.from({length: 501}, (_, i) => ({id: i + 1, at: i * 20, views: [...views]}))});
  return {kind: 'activity', profile: 'desktop', cache: 'cold', ...rest,
    orbits: Array.from({length: 3}, () => orbit(['main'])),
    feed_layouts: [
      ['main_plus_three', ['main', 'contender_1', 'contender_2', 'contender_3']],
      ['four_contenders', ['contender_1', 'contender_2', 'contender_3', 'contender_4']]
    ].map(([layout, views]) => ({layout, ...rest, plan: {visible: views.map(id => ({id}))},
      orbits: Array.from({length: 3}, () => orbit(views))}))};
};
const activityVerdicts = raw => evaluate([activityMetrics(raw)]).filter(r => r.profile === 'desktop' && r.cache === 'cold');

// @tag spec: "clay.perf_budgets.frames"
test('four-view gates require every visible view in each completed frame batch', () => {
  const raw = multiFeedSample();
  const gates = sample => activityVerdicts(sample).filter(r => ['four_fps', 'four_interval'].includes(r.id));
  assert.ok(gates(raw).every(r => r.status === 'pass'));
  const measured = activityMetrics(raw);
  assert.deepEqual(measured.four_fps, Array(6).fill(50.1));
  assert.deepEqual(measured.four_p95_ms, Array(6).fill(20));
  raw.feed_layouts[1].orbits[1].frame_batches[250].views.pop();
  const verdicts = gates(raw);
  assert.ok(verdicts.filter(r => r.layout === 'main_plus_three').every(r => r.status === 'pass'));
  assert.ok(verdicts.filter(r => r.layout === 'four_contenders').every(r => r.status === 'missing'));
  // Global renderer timestamps and a precomputed FPS cannot replace producer evidence.
  for (const value of [undefined, [], null]) {
    const absent = multiFeedSample();
    absent.feed_layouts[1].orbits[0].frame_batches = value;
    absent.instrumentation = {four_fps: 100, four_p95_ms: 10};
    assert.ok(gates(absent).filter(r => r.layout === 'four_contenders').every(r => r.status === 'missing'));
  }
});

// @tag spec: "clay.perf_budgets.frames"
test('a loop confined to multi-feed rest fails that layout and missing counters stay missing', () => {
  const raw = multiFeedSample();
  const gates = sample => activityVerdicts(sample).filter(r => ['idle_draws', 'idle_scheduler'].includes(r.id));
  assert.ok(gates(raw).every(r => r.status === 'pass'));
  Object.assign(raw.feed_layouts[1], {rest_frames: 600, rest_scheduler_callbacks: 600});
  const verdicts = gates(raw);
  assert.ok(verdicts.filter(r => r.layout !== 'four_contenders').every(r => r.status === 'pass'));
  assert.ok(verdicts.filter(r => r.layout === 'four_contenders').every(r => r.status === 'fail' && r.value === 600));
  for (const missing of [undefined, null]) {
    Object.assign(raw.feed_layouts[1], {rest_frames: missing, rest_scheduler_callbacks: missing});
    assert.ok(gates(raw).filter(r => r.layout === 'four_contenders').every(r => r.status === 'missing'));
  }
  Object.assign(raw.feed_layouts[1], {rest_frames: 0, rest_scheduler_callbacks: 0, rest_elapsed_ms: 9999});
  assert.ok(gates(raw).filter(r => r.layout === 'four_contenders').every(r => r.status === 'missing'));
  assert.ok(counts([raw], {}).includes('desktop/cold/four_contenders: activity sample incomplete'));
});

// @tag spec: "clay.perf_budgets.frames"
test('one settled four-view orbit long task fails with its layout identity', () => {
  const raw = multiFeedSample();
  raw.feed_layouts[1].orbits[1].tasks = [{start: 5000, duration: 500}];
  assert.deepEqual(activityMetrics(raw).orbit_long_task_ms, [0, 0, 0, 0, 0, 0, 0, 500, 0]);
  const verdicts = activityVerdicts(raw).filter(r => r.id === 'orbit_long_task');
  assert.ok(verdicts.filter(r => r.layout !== 'four_contenders').every(r => r.status === 'pass'));
  const failed = verdicts.find(r => r.layout === 'four_contenders');
  assert.equal(failed.status, 'fail');
  assert.equal(failed.value, 500);
  assert.equal(failed.samples, 3);
});

// @tag spec: "clay.perf_budgets.frames"
test('orbit calculations reject an unmoved camera and keep frame intervals', () => {
  const sample = activityMetrics({orbits: [{begin: {at: 0}, at: 1000, moved: true,
    draws: [0, 10, 20, 60], tasks: [{duration: 75}]}], taps: [{painted: 0, confirmation_ms: null}]});
  assert.deepEqual(sample.orbit_fps, [4]);
  assert.deepEqual(sample.orbit_p95_ms, [40]);
  assert.deepEqual(sample.slow_frame_fraction, [1 / 3]);
  assert.deepEqual(sample.orbit_long_task_ms, [75]);
  assert.deepEqual(sample.tap_ms, [0]);
  assert.deepEqual(sample.confirmation_ms, [null]);
  assert.deepEqual(activityMetrics({orbits: [{begin: {at: 0}, at: 1000, moved: false, draws: [], tasks: []}]}).orbit_fps, [null]);
});

// @tag spec: "clay.perf_budgets.repeatability"
test('partial collection cannot meet the published sample cadence', () => {
  assert.ok(counts([], {}).includes('Declare the measured poster case'));
  assert.ok(counts([{poster: 'present'}], {poster: 'absent'}).includes('Observed poster case differs from declared case'));
  assert.ok(counts([], {}).includes('desktop/cold/p90: 0/20'));
});

// @tag spec: "clay.perf_budgets.repeatability"
test('fixture preparation pins real STL identities, rebases URLs and refuses reuse', () => {
  const dir = mkdtempSync(join(tmpdir(), 'clay-perf-test-'));
  try {
    const source = join(dir, 'source'), workspace = join(dir, 'workspace');
    mkdirSync(source); mkdirSync(workspace);
    let i = 0, mainBytes;
    for (const name of Object.values(fixtureSources)) {
      const root = join(source, name, '.clay/out');
      mkdirSync(join(root, 'objects'), {recursive: true});
      const bytes = Buffer.alloc(134); bytes.writeUInt32LE(1, 80); bytes.writeFloatLE(++i, 100);
      writeFileSync(join(root, 'objects/part.stl'), bytes);
      if (name === fixtureSources.p90) mainBytes = bytes;
      writeFileSync(join(root, '../scene.json'), JSON.stringify({version: 1, objects: []}));
      writeFileSync(join(root, 'card.png'), 'fixture card');
      const objects = [{id: 'part', url: '/files/personal/.clay/out/objects/part.stl?v=old'}];
      if (name.startsWith('zt_eval_')) {
        writeFileSync(join(root, 'objects/shared.stl'), mainBytes);
        objects.push({id: 'shared', url: '/files/personal/.clay/out/objects/shared.stl'});
      }
      writeFileSync(join(root, 'scene.json'), JSON.stringify({objects}));
    }
    const original = readFileSync(join(source, fixtureSources.p50, '.clay/out/objects/part.stl'));
    const fixtures = prepareFixtures(source, workspace);
    assert.equal(fixtures[0].meshes[0].sha256, sha256(original));
    assert.equal(fixtures[0].triangles, 1);
    assert.equal(fixtures[0].bytes, 134);
    const output = readFileSync(join(workspace, 'perf_p50/.clay/out/scene.json'), 'utf8');
    assert.ok(output.includes('/files/perf_p50/'));
    assert.ok(!output.includes('/files/personal/'));
    assert.deepEqual(readFileSync(join(source, fixtureSources.p50, '.clay/out/objects/part.stl')), original);
    assert.equal(feedFixtures(fixtures).four_contenders.resident.length, 5);
    assert.equal(feedFixtures(fixtures).four_contenders.visible.length, 4);
    const feeds = feedFixtures(fixtures).four_contenders.resident;
    for (const contender of feeds.slice(1)) {
      assert.ok(contender.meshes.some(h => feeds[0].meshes.includes(h)));
      assert.ok(contender.meshes.some(h => !feeds[0].meshes.includes(h)));
    }
    assert.throws(() => feedFixtures(fixtures.map(f => f.name.startsWith('contender') ? {...f, meshes: fixtures[1].meshes} : f)), /shared and unique/);
    const replay = join(dir, 'replay'); mkdirSync(replay);
    const replayed = prepareFixtures(workspace, replay);
    assert.deepEqual(replayed.map(f => f.output_scene_sha256), fixtures.map(f => f.output_scene_sha256));
    assert.deepEqual(replayed.map(f => f.meshes), fixtures.map(f => f.meshes));
    assert.throws(() => prepareFixtures(source, workspace), /EEXIST/);
    assert.throws(() => meshIdentity(Buffer.alloc(84)), /complete binary STL/);
  } finally {rmSync(dir, {recursive: true, force: true});}
});

// @tag spec: "clay.perf_budgets.repeatability"
test('the command exits nonzero for an exceeded budget and preserves its verdict', () => {
  const dir = mkdtempSync(join(tmpdir(), 'clay-perf-failure-'));
  try {
    const file = join(dir, 'report.json');
    writeFileSync(file, JSON.stringify({config: {phase: 'baseline'}, samples: [{...sample(0), fcp_ms: 9999}]}));
    const result = spawnSync(process.execPath, ['assets/perf/studio/harness.js', '--evaluate', file], {
      cwd: new URL('../../', import.meta.url), encoding: 'utf8',
    });
    assert.equal(result.status, 1, result.stderr);
    const verdict = JSON.parse(readFileSync(file + '.evaluation.json'));
    assert.equal(verdict.find(r => r.id === 'paint' && r.profile === 'desktop' && r.cache === 'cold').status, 'fail');
  } finally {rmSync(dir, {recursive: true, force: true});}
});

// @tag spec: "clay.perf_budgets.repeatability"
test('isolation preflight reads wrapped paths before opening a LiveView connection', () => {
  const markup = '<span id="settings-workspace">Projects live in <span data-phx-loc="253" class="font-mono break-words">/<wbr>lane/<wbr>tmp/<wbr>owned</span></span>';
  assert.equal(workspaceMatches(markup, '/lane/tmp/owned'), true);
  assert.equal(workspaceMatches(markup, '/personal/projects'), false);
  assert.equal(workspaceMatches('<span>no local workspace</span>', '/lane/tmp/owned'), false);
  assert.throws(() => harness.parseArgs(['--service-sha', 'short']), /40-character/);
  const metadata = harness.parseArgs(['--service-sha', 'a'.repeat(40), '--build', 'isolated dev']);
  assert.equal(metadata['service-sha'], 'a'.repeat(40));
  assert.equal(metadata.build, 'isolated dev');
});
