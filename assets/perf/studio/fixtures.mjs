import {createHash} from 'node:crypto';
import {readFileSync, writeFileSync, mkdirSync, lstatSync, realpathSync, existsSync} from 'node:fs';
import {join, resolve, basename, sep} from 'node:path';
import {gzipSync} from 'node:zlib';

export const fixtureSources = {
  p50: 'pen_holder_with_three_slots',
  p90: 'birdhouse',
  large: 'jack_o_lantern_slinky_set',
  phone_refusal: 'w7_demo_lithophane',
  contender_1: 'zt_eval_birdhouse_regression_20261005_102156_2',
  contender_2: 'zt_eval_birdhouse_regression_20261005_114915_1',
  contender_3: 'zt_eval_birdhouse_regression_20261005_141731_2',
  contender_4: 'zt_eval_birdhouse_regression_20261005_102410_1'
};
export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

export function meshIdentity(bytes) {
  if (bytes.length < 84 || bytes.readUInt32LE(80) === 0 || bytes.length !== 84 + 50 * bytes.readUInt32LE(80)) {
    throw new Error('Fixture must be a complete binary STL');
  }
  return {sha256: sha256(bytes), bytes: bytes.length, gzip_bytes: gzipSync(bytes).length,
    triangles: bytes.readUInt32LE(80)};
}

function readOwned(root, relative) {
  const file = resolve(root, relative);
  if (!file.startsWith(realpathSync(root) + sep) || lstatSync(file).isSymbolicLink() || realpathSync(file) !== file) {
    throw new Error(`Fixture path escapes source or follows a symlink: ${relative}`);
  }
  return readFileSync(file);
}

// Copy only the immutable scene and its meshes. No sessions, chat, plugins,
// absolute links, or agent inputs cross into the disposable workspace.
export function prepareFixtures(sourceRoot, workspace) {
  const fixtures = [];
  for (const [name, source] of Object.entries(fixtureSources)) {
    const original = join(sourceRoot, source);
    const root = realpathSync(existsSync(original) ? original : join(sourceRoot, `perf_${name}`));
    const input = readOwned(root, '.clay/out/scene.json');
    const authored = readOwned(root, '.clay/scene.json');
    const card = readOwned(root, '.clay/out/card.png');
    const scene = JSON.parse(input);
    const slug = `perf_${name}`;
    const dir = join(workspace, slug);
    mkdirSync(dir); // Refuse reuse, including leftovers from interrupted runs.
    mkdirSync(join(dir, '.clay/out/objects'), {recursive: true});
    const files = new Map();
    const dependencies = new Map();
    for (const object of scene.objects) {
      if (!object.url) continue;
      const file = basename(new URL(object.url, 'http://fixture').pathname);
      if (!file.endsWith('.stl')) throw new Error(`Unsupported fixture asset: ${file}`);
      const bytes = readOwned(root, `.clay/out/objects/${file}`);
      const identity = meshIdentity(bytes);
      files.set(file, identity);
      writeFileSync(join(dir, '.clay/out/objects', file), bytes);
      object.url = `/files/${slug}/.clay/out/objects/${file}?v=${identity.sha256}`;
    }
    const rebase = value => {
      if (Array.isArray(value)) return value.map(rebase);
      if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([key, child]) => [key, rebase(child)]));
      if (typeof value !== 'string' || !/^\/(files|project-assets)\//.test(value)) return value;
      const url = new URL(value, 'http://fixture');
      const relative = decodeURIComponent(url.pathname).split('/').slice(3).join('/');
      const bytes = readOwned(root, relative);
      const destination = join(dir, relative);
      mkdirSync(resolve(destination, '..'), {recursive: true});
      writeFileSync(destination, bytes);
      dependencies.set(relative, {file: relative, sha256: sha256(bytes), bytes: bytes.length});
      return `/files/${slug}/${relative}?v=${sha256(bytes)}`;
    };
    const rebased = rebase(scene);
    // Fixed metadata keeps fixture hashes identical across independent runs.
    writeFileSync(join(dir, '.clay/project.json'), JSON.stringify({title: `Performance ${name}`,
      main: 'fixture.scad', created_at: '2026-11-06T00:00:00Z'}));
    writeFileSync(join(dir, 'fixture.scad'), '// Immutable performance playback. Do not render.\n');
    rebased.version = 1;
    const output = JSON.stringify(rebased);
    writeFileSync(join(dir, '.clay/out/scene.json'), output);
    writeFileSync(join(dir, '.clay/scene.json'), authored);
    // A current card keeps the production thumbnail queue from re-rendering
    // deterministic playback on the index. Write it after every source file.
    writeFileSync(join(dir, '.clay/out/card.png'), card);
    const meshes = [...files].map(([file, info]) => ({file, ...info}));
    fixtures.push({name, slug, route: `/p/${slug}`, parts: scene.objects.length,
      authored_scene_sha256: sha256(authored), card_sha256: sha256(card),
      input_scene_sha256: sha256(input), output_scene_sha256: sha256(output), meshes, dependencies: [...dependencies.values()],
      bytes: meshes.reduce((n, m) => n + m.bytes, 0),
      gzip_bytes: meshes.reduce((n, m) => n + m.gzip_bytes, 0),
      triangles: meshes.reduce((n, m) => n + m.triangles, 0)});
  }
  return fixtures;
}

// Real birdhouse revisions keep shared and unique bytes in Main's coordinates.
export function feedFixtures(fixtures) {
  const feed = (id, fixture) => ({id, fixture: fixture.name,
    scene_url: `/files/${fixture.slug}/.clay/out/scene.json?v=${fixture.output_scene_sha256}`,
    meshes: fixture.meshes.map(m => m.sha256)});
  const main = feed('main', fixtures.find(f => f.name === 'p90'));
  const shared = new Set(main.meshes);
  const feeds = [main];
  for (let i = 1; i <= 4; i++) {
    const contender = feed(`contender_${i}`, fixtures.find(f => f.name === `contender_${i}`));
    if (!contender.meshes.some(h => shared.has(h)) || !contender.meshes.some(h => !shared.has(h))) {
      throw new Error(`contender_${i} must contain both shared and unique geometry`);
    }
    feeds.push(contender);
  }
  return {main_plus_three: {visible: feeds.slice(0, 4), resident: feeds.slice(0, 4)},
    four_contenders: {visible: feeds.slice(1), resident: feeds}};
}
