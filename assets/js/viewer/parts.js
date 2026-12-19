// The part engine (docs/PLUGINS.md 2.7, the `part` region rule): a crease-aware merge tree
// over a mesh's faces. prepare() runs once per rendered STL ("Preparing"); every hover,
// click and resize after that walks one ancestor chain, because the tree lays each node out
// as one contiguous range of faceOrder. refine() then snaps a part's border onto its crease:
// those are the faces a stroke paints. Pure typed-array code with no three.js, so it can run
// in a worker. py/src/clay_py/parts.py is the same algorithm step for step, and
// assets/viewer-test/parts-parity.mjs holds the two to bit-identical trees and refined parts.
//
// A mesh is always non-indexed STL order: face i is STL facet i, 9 floats in `position`.

export const NATURAL = 0.75 // the natural level: a click takes the highest part below it
export const STEP = 1.25 // each resize stop is at least this much bigger than the last

export const PARAMS = {
  beta: 0.4, // convex creases count this much of a concave one
  scale: 0.01, // weights are curvature x (scale x bbox diagonal)
  rho: 0.0033, // smoothing radius as a share of the diagonal: passes = (rho / spacing)^2
  lam: 0.3, // leaves never grow across an edge weighing more than this
  minFrac: 2e-5, // leaves smaller than this share of the area always merge (dust)
  maxFrac: 6e-4, // leaves never grow past this share of the area
  small: 0.004, // regions under this share of the area merge cheaper (x sqrt(area / small))
  short: 0.5, // + short x (sqrt(smaller area) / boundary length - r0) when positive
  r0: 0.5,
  wmax: 8.0, // quantisation range of edge weights
  sharp: 0.9, // an edge whose normals differ by more than this (|n1 - n2|, ~54 deg) weighs at least that
}

const RISE = 1e-6 // a parent stands at least this much above its children
const MIN_LENGTH = 1e-12 // a boundary shorter than this counts as this long
const PASSES_MAX = 8
const MIRROR_SAMPLES = 2000
const MIRROR_MAX = 0.01 // share of the diagonal: the median mirrored centroid's distance
const FAR_MM = 1 // a rule's point may sit this far off the surface, or 1 % of the diagonal
const FAR_SHARE = 0.01
const RESCALE = 0.01 // part_mm2 off by more than this share: try the point rescaled
const SAME_POINT = 1e-6 // mm: the stored face wins when it is this close to the nearest
const REACH = 0.75 // refine() takes faces this many leaves across (at most) from a part's border

export function prepare(position, params = {}) {
  const P = {...PARAMS, ...params}
  const pos = position
  const F = pos.length / 9
  if (!(F >= 1) || F !== Math.floor(F)) throw new Error("The mesh has no faces.")
  const nv3 = F * 3

  // 1. Weld: vertex ids by first appearance of each position on a 1e-4 mm grid.
  const bits = new Int32Array(nv3 * 3)
  for (let i = 0; i < nv3 * 3; i++) bits[i] = Math.floor(pos[i] * 1e4 + 0.5)
  let cap = 1
  while (cap < nv3 * 2) cap <<= 1
  const mask = cap - 1
  const table = new Int32Array(cap).fill(-1)
  const rep = new Int32Array(nv3) // vertex id -> its first corner
  const ids = new Int32Array(nv3)
  let nv = 0
  for (let v = 0; v < nv3; v++) {
    const x = bits[3 * v], y = bits[3 * v + 1], z = bits[3 * v + 2]
    let h = Math.imul(x, 0x9e3779b1) ^ Math.imul(y, 0x85ebca77) ^ Math.imul(z, 0xc2b2ae3d)
    h = (h ^ (h >>> 15)) & mask
    for (;;) {
      const id = table[h]
      if (id < 0) {
        table[h] = nv
        rep[nv] = v
        ids[v] = nv++
        break
      }
      const r = 3 * rep[id]
      if (bits[r] === x && bits[r + 1] === y && bits[r + 2] === z) {
        ids[v] = id
        break
      }
      h = (h + 1) & mask
    }
  }

  // 2. Twin half-edges: half-edge 3f+k runs from corner k to k+1 of face f. An edge with
  // exactly two half-edges pairs them; open, degenerate and non-manifold edges get -1.
  const tw = new Int32Array(nv3).fill(-1)
  {
    const ekA = new Int32Array(cap).fill(-1)
    const ekB = new Int32Array(cap)
    const eh1 = new Int32Array(cap)
    const eh2 = new Int32Array(cap)
    const ecount = new Uint8Array(cap)
    for (let h = 0; h < nv3; h++) {
      const f = (h / 3) | 0
      const k = h - 3 * f
      const p = ids[h], q = ids[3 * f + ((k + 1) % 3)]
      if (p === q) continue
      const lo = p < q ? p : q, hi = p < q ? q : p
      let s = (Math.imul(lo, 0x9e3779b1) ^ Math.imul(hi, 0x85ebca77)) >>> 0
      s = (s ^ (s >>> 15)) & mask
      for (;;) {
        if (ekA[s] < 0) {
          ekA[s] = lo
          ekB[s] = hi
          eh1[s] = h
          ecount[s] = 1
          break
        }
        if (ekA[s] === lo && ekB[s] === hi) {
          if (ecount[s] === 1) eh2[s] = h
          if (ecount[s] < 255) ecount[s]++
          break
        }
        s = (s + 1) & mask
      }
    }
    for (let s = 0; s < cap; s++) {
      if (ecount[s] !== 2) continue
      tw[eh1[s]] = eh2[s]
      tw[eh2[s]] = eh1[s]
    }
  }

  // 3. Orientation: a BFS over the twins (a twin running the same way means the neighbour
  // is flipped); each connected component keeps the orientation that covers more of it.
  const faceArea = new Float64Array(F)
  for (let f = 0; f < F; f++) {
    const o = 9 * f
    const e1x = pos[o + 3] - pos[o], e1y = pos[o + 4] - pos[o + 1], e1z = pos[o + 5] - pos[o + 2]
    const e2x = pos[o + 6] - pos[o], e2y = pos[o + 7] - pos[o + 1], e2z = pos[o + 8] - pos[o + 2]
    const nx = e1y * e2z - e1z * e2y, ny = e1z * e2x - e1x * e2z, nz = e1x * e2y - e1y * e2x
    faceArea[f] = Math.sqrt(nx * nx + ny * ny + nz * nz) / 2
  }
  const flip = new Uint8Array(F)
  {
    const seen = new Uint8Array(F)
    const queue = new Int32Array(F)
    for (let root = 0; root < F; root++) {
      if (seen[root]) continue
      seen[root] = 1
      let head = 0, tail = 0, a0 = 0, a1 = 0
      queue[tail++] = root
      while (head < tail) {
        const f = queue[head++]
        if (flip[f]) a1 += faceArea[f]
        else a0 += faceArea[f]
        for (let k = 0; k < 3; k++) {
          const h = 3 * f + k, t = tw[h]
          if (t < 0) continue
          const g = (t / 3) | 0
          if (seen[g]) continue
          seen[g] = 1
          flip[g] = flip[f] ^ (ids[h] === ids[t] ? 1 : 0)
          queue[tail++] = g
        }
      }
      if (a1 > a0) for (let i = 0; i < tail; i++) flip[queue[i]] ^= 1
    }
  }

  // 4. Unit normals with the flips applied, centroids, the bounding box and its diagonal.
  const nrm = new Float64Array(3 * F)
  const cen = new Float64Array(3 * F)
  let mnx = Infinity, mny = Infinity, mnz = Infinity, mxx = -Infinity, mxy = -Infinity, mxz = -Infinity
  for (let i = 0; i < nv3; i++) {
    const x = pos[3 * i], y = pos[3 * i + 1], z = pos[3 * i + 2]
    if (x < mnx) mnx = x
    if (y < mny) mny = y
    if (z < mnz) mnz = z
    if (x > mxx) mxx = x
    if (y > mxy) mxy = y
    if (z > mxz) mxz = z
  }
  for (let f = 0; f < F; f++) {
    const o = 9 * f
    const ax = pos[o], ay = pos[o + 1], az = pos[o + 2]
    const bx = pos[o + 3], by = pos[o + 4], bz = pos[o + 5]
    const cx = pos[o + 6], cy = pos[o + 7], cz = pos[o + 8]
    const e1x = bx - ax, e1y = by - ay, e1z = bz - az
    const e2x = cx - ax, e2y = cy - ay, e2z = cz - az
    const nx = e1y * e2z - e1z * e2y
    const ny = e1z * e2x - e1x * e2z
    const nz = e1x * e2y - e1y * e2x
    const ln = Math.sqrt(nx * nx + ny * ny + nz * nz)
    if (ln > 0) {
      const sg = flip[f] ? -1 : 1
      nrm[3 * f] = (sg * nx) / ln
      nrm[3 * f + 1] = (sg * ny) / ln
      nrm[3 * f + 2] = (sg * nz) / ln
    }
    cen[3 * f] = (ax + bx + cx) / 3
    cen[3 * f + 1] = (ay + by + cy) / 3
    cen[3 * f + 2] = (az + bz + cz) / 3
  }
  const dx0 = mxx - mnx, dy0 = mxy - mny, dz0 = mxz - mnz
  const diag = Math.sqrt(dx0 * dx0 + dy0 * dy0 + dz0 * dz0)
  const L = P.scale * diag

  // 5. Edges: face pairs f < g, ordered by (f, g) so a face's winding doesn't change the
  // order, and the signed curvature across each: positive (concave) when the normals turn
  // towards each other.
  let E = 0
  for (let h = 0; h < nv3; h++) if (tw[h] >= 0 && ((tw[h] / 3) | 0) > ((h / 3) | 0)) E++
  const ef = new Int32Array(E), eg = new Int32Array(E), eh = new Int32Array(E)
  for (let h = 0, e = 0; h < nv3; h++) {
    if (tw[h] < 0) continue
    const f = (h / 3) | 0
    const g = (tw[h] / 3) | 0
    if (g <= f) continue
    // a stable insertion into this face's run (at most three edges), by g
    let i = e++
    while (i > 0 && ef[i - 1] === f && eg[i - 1] > g) {
      ef[i] = ef[i - 1]
      eg[i] = eg[i - 1]
      eh[i] = eh[i - 1]
      i--
    }
    ef[i] = f
    eg[i] = g
    eh[i] = h
  }
  const elen = new Float64Array(E), kap = new Float64Array(E), hd = new Float64Array(E), sharp = new Float64Array(E)
  const crease = new Float64Array(E)
  const eidx = new Int32Array(nv3).fill(-1)
  for (let e = 0; e < E; e++) {
    const f = ef[e], g = eg[e], h = eh[e]
    const k = h - 3 * f
    eidx[h] = e
    eidx[tw[h]] = e
    const a = 3 * rep[ids[3 * f + k]], b = 3 * rep[ids[3 * f + ((k + 1) % 3)]]
    const lx = pos[a] - pos[b], ly = pos[a + 1] - pos[b + 1], lz = pos[a + 2] - pos[b + 2]
    elen[e] = Math.sqrt(lx * lx + ly * ly + lz * lz)
    const dx = cen[3 * g] - cen[3 * f], dy = cen[3 * g + 1] - cen[3 * f + 1], dz = cen[3 * g + 2] - cen[3 * f + 2]
    const d = Math.sqrt(dx * dx + dy * dy + dz * dz)
    hd[e] = d
    const mx = nrm[3 * f] - nrm[3 * g], my = nrm[3 * f + 1] - nrm[3 * g + 1], mz = nrm[3 * f + 2] - nrm[3 * g + 2]
    const theta = Math.sqrt(mx * mx + my * my + mz * mz)
    const sigma = dx * mx + dy * my + dz * mz
    kap[e] = d > 0 ? (sigma > 0 ? theta : -theta) / d : 0
    sharp[e] = theta
    crease[e] = sigma > 0 ? theta : P.beta * theta
  }
  // Each face's edges, ascending (-1 for none), and the face across each.
  const fe = new Int32Array(nv3)
  const fn = new Int32Array(nv3)
  for (let f = 0; f < F; f++) {
    let x = eidx[3 * f], y = eidx[3 * f + 1], z = eidx[3 * f + 2], t
    if (x > y) (t = x), (x = y), (y = t)
    if (y > z) (t = y), (y = z), (z = t)
    if (x > y) (t = x), (x = y), (y = t)
    fe[3 * f] = x
    fe[3 * f + 1] = y
    fe[3 * f + 2] = z
    for (let k = 0; k < 3; k++) {
      const e = fe[3 * f + k]
      fn[3 * f + k] = e < 0 ? -1 : ef[e] === f ? eg[e] : ef[e]
    }
  }

  // 6. Curvature per face: the length-weighted mean of its edges', smoothed over one-rings
  // at a fixed physical radius, so a finer mesh takes more passes.
  let kf = new Float64Array(F)
  for (let f = 0; f < F; f++) {
    let num = 0, den = 0
    for (let k = 0; k < 3; k++) {
      const x = fe[3 * f + k]
      if (x < 0) continue
      num += kap[x] * elen[x]
      den += elen[x]
    }
    kf[f] = den > 0 ? num / den : 0
  }
  let passes = 1
  let spacing = 0
  if (E > 0) {
    for (let i = 0; i < E; i++) spacing += hd[i]
    spacing /= E
    const xr = spacing > 0 ? (P.rho * diag) / spacing : 1
    passes = Math.min(PASSES_MAX, Math.max(1, Math.floor(xr * xr + 0.5)))
  }
  let kn = new Float64Array(F)
  for (let it = 0; it < passes; it++) {
    for (let f = 0; f < F; f++) {
      let s = kf[f], c = 1
      for (let k = 0; k < 3; k++) {
        const g = fn[3 * f + k]
        if (g < 0) continue
        s += kf[g]
        c += 1
      }
      kn[f] = s / c
    }
    const tmp = kf
    kf = kn
    kn = tmp
  }

  // 7. Edge weights: concave crease strength (a convex one counts beta of it); a sharp
  // (CAD) edge weighs at least its normal turn. Quantised, then a stable radix sort.
  const w = new Float64Array(E)
  const q = new Uint32Array(E)
  const qs = 4294967295.0 / P.wmax
  for (let i = 0; i < E; i++) {
    const wm = ((kf[ef[i]] + kf[eg[i]]) / 2) * L
    let x = wm > 0 ? wm : -P.beta * wm
    if (sharp[i] > P.sharp && sharp[i] > x) x = sharp[i]
    w[i] = x
    q[i] = Math.floor(Math.min(x, P.wmax) * qs)
  }
  const order = radixOrder(q)
  // refine()'s order: edges by their crease alone, the turn of the normals across each (a
  // convex one counts beta of it), unsmoothed. The smoothing that steadies the tree blurs a
  // lip next to a groove, a shoe's collar say, to nothing. hrank is each half-edge's edge's
  // place in it, rh the lower face's half-edge at each place.
  const cq = new Uint32Array(E)
  for (let i = 0; i < E; i++) cq[i] = Math.floor(Math.min(crease[i], P.wmax) * qs)
  const corder = radixOrder(cq)
  const hrank = new Int32Array(nv3).fill(-1)
  const rh = new Int32Array(E)
  for (let r = 0; r < E; r++) {
    const h = eh[corder[r]]
    rh[r] = h
    hrank[h] = r
    hrank[tw[h]] = r
  }

  // 8. Leaves: a capped Kruskal flood. Regions grow across edges lighter than lam up to
  // maxFrac of the area; dust (under minFrac) always joins.
  let total = 0
  for (let f = 0; f < F; f++) total += faceArea[f]
  const uf = new Int32Array(F)
  for (let f = 0; f < F; f++) uf[f] = f
  const size = Float64Array.from(faceArea)
  const amin = P.minFrac * total, amax = P.maxFrac * total, lam = P.lam
  const find = x => {
    let r = x
    while (uf[r] !== r) r = uf[r]
    while (uf[x] !== r) {
      const nx = uf[x]
      uf[x] = r
      x = nx
    }
    return r
  }
  for (let j = 0; j < E; j++) {
    const i = order[j]
    let a = find(ef[i]), b = find(eg[i])
    if (a === b) continue
    if ((w[i] <= lam && size[a] + size[b] <= amax) || size[a] < amin || size[b] < amin) {
      if (size[a] < size[b] || (size[a] === size[b] && a > b)) {
        const tmp = a
        a = b
        b = tmp
      }
      uf[b] = a
      size[a] = size[a] + size[b]
    }
  }
  // A face with no paired edge (a duplicate, a sliver on a non-manifold edge) joins the
  // leaf of the first paired face sharing one of its corners.
  {
    const first = new Int32Array(nv).fill(-1)
    const orphan = f => tw[3 * f] < 0 && tw[3 * f + 1] < 0 && tw[3 * f + 2] < 0
    for (let f = 0; f < F; f++) {
      if (orphan(f)) continue
      for (let k = 0; k < 3; k++) if (first[ids[3 * f + k]] < 0) first[ids[3 * f + k]] = f
    }
    for (let f = 0; f < F; f++) {
      if (!orphan(f)) continue
      for (let k = 0; k < 3; k++) {
        const g = first[ids[3 * f + k]]
        if (g < 0) continue
        const a = find(g), b = find(f)
        if (a !== b) {
          uf[b] = a
          size[a] = size[a] + size[b]
        }
        break
      }
    }
  }
  const leaf = new Int32Array(F)
  const rootId = new Int32Array(F).fill(-1)
  let n = 0
  for (let f = 0; f < F; f++) {
    const r = find(f)
    if (rootId[r] < 0) rootId[r] = n++
    leaf[f] = rootId[r]
  }

  // 9. Leaf adjacency: boundary length and length x weight per pair of leaves.
  const ragKey = new Map()
  const rl = [], rs = [], ra = [], rb = []
  for (let i = 0; i < E; i++) {
    let a = leaf[ef[i]], b = leaf[eg[i]]
    if (a === b) continue
    if (a > b) {
      const tmp = a
      a = b
      b = tmp
    }
    const key = a * n + b
    const id = ragKey.get(key)
    if (id === undefined) {
      ragKey.set(key, rl.length)
      rl.push(elen[i])
      rs.push(elen[i] * w[i])
      ra.push(a)
      rb.push(b)
    } else {
      rl[id] = rl[id] + elen[i]
      rs[id] = rs[id] + elen[i] * w[i]
    }
  }
  const leafArea = new Float64Array(n)
  for (let f = 0; f < F; f++) leafArea[leaf[f]] += faceArea[f]

  // 10. The merge tree, then 11. its layout.
  const tree = agglomerate(n, ra, rb, rl, rs, leafArea, total, P)
  const lay = layout(n, tree, leaf, F)
  const rim = rims(F, n, leaf, lay.leafpos, tw)
  const bbox = [[mnx, mny, mnz], [mxx, mxy, mxz]]
  // refine()'s reach in face hops.
  const band = spacing > 0 ? Math.max(1, Math.floor((REACH * Math.sqrt(amax)) / spacing + 0.5)) : 1
  return {F, E, n, passes, band, diag, total, bbox, leaf, faceArea, cen, tw, hrank, rh, position, ...tree, ...lay, ...rim}
}

// Stable LSD radix sort of uint32 keys, returning the permutation.
function radixOrder(q) {
  const n = q.length
  let src = new Uint32Array(n)
  let dst = new Uint32Array(n)
  for (let i = 0; i < n; i++) src[i] = i
  const cnt = new Uint32Array(65536)
  for (const shift of [0, 16]) {
    cnt.fill(0)
    for (let i = 0; i < n; i++) cnt[(q[src[i]] >>> shift) & 0xffff]++
    let sum = 0
    for (let i = 0; i < 65536; i++) {
      const c = cnt[i]
      cnt[i] = sum
      sum += c
    }
    for (let i = 0; i < n; i++) {
      const v = src[i]
      dst[cnt[(q[v] >>> shift) & 0xffff]++] = v
    }
    const tmp = src
    src = dst
    dst = tmp
  }
  return src
}

// The mean crease weight along a boundary; a small region merges cheaper, and a boundary
// short for the smaller side's size (a neck) dearer.
function mergeCost(blen, bsum, aa, ab, small, short, r0) {
  const lo = aa < ab ? aa : ab
  const len = blen > MIN_LENGTH ? blen : MIN_LENGTH
  let m = bsum / len
  const s = lo / small
  if (s < 1.0) m = m * Math.sqrt(s)
  const r = Math.sqrt(lo) / len - r0
  if (r > 0.0) m = m + short * r
  return m
}

// Binary min-heap of (cost, a, b) in lexicographic order, as Python's heapq tuples.
class Heap {
  constructor(cap) {
    this.c = new Float64Array(cap)
    this.a = new Int32Array(cap)
    this.b = new Int32Array(cap)
    this.size = 0
  }
  less(i, j) {
    const c = this.c
    if (c[i] !== c[j]) return c[i] < c[j]
    if (this.a[i] !== this.a[j]) return this.a[i] < this.a[j]
    return this.b[i] < this.b[j]
  }
  swap(i, j) {
    const c = this.c[i], a = this.a[i], b = this.b[i]
    this.c[i] = this.c[j]
    this.a[i] = this.a[j]
    this.b[i] = this.b[j]
    this.c[j] = c
    this.a[j] = a
    this.b[j] = b
  }
  grow() {
    const cap = this.c.length * 2
    const c = new Float64Array(cap), a = new Int32Array(cap), b = new Int32Array(cap)
    c.set(this.c)
    a.set(this.a)
    b.set(this.b)
    this.c = c
    this.a = a
    this.b = b
  }
  push(cost, a, b) {
    if (this.size === this.c.length) this.grow()
    let i = this.size++
    this.c[i] = cost
    this.a[i] = a
    this.b[i] = b
    while (i > 0) {
      const p = (i - 1) >> 1
      if (!this.less(i, p)) break
      this.swap(i, p)
      i = p
    }
  }
  // Leaves the popped entry at index size, one past the end, and returns that index.
  pop() {
    const last = --this.size
    this.swap(0, last)
    let i = 0
    for (;;) {
      const l = 2 * i + 1
      if (l >= last) break
      let m = l
      if (l + 1 < last && this.less(l + 1, l)) m = l + 1
      if (!this.less(m, i)) break
      this.swap(m, i)
      i = m
    }
    return last
  }
}

// Average linkage over the leaf adjacency, cheapest boundary first. Heights strictly rise
// up the tree, so "the highest ancestor at or below a level" is one node and the areas
// along a chain strictly rise too. Separate bodies are chained under virtual roots.
function agglomerate(n, ra, rb, rl, rs, leafArea, total, P) {
  const small = P.small * total, sh = P.short, r0 = P.r0
  const N = Math.max(1, 2 * n - 1)
  const area = new Float64Array(N)
  area.set(leafArea)
  const height = new Float64Array(N)
  const left = new Int32Array(N).fill(-1)
  const right = new Int32Array(N).fill(-1)
  const parent = new Int32Array(N).fill(-1)
  const alive = new Uint8Array(N)
  alive.fill(1, 0, n)
  const nb = new Array(N)
  for (let i = 0; i < n; i++) nb[i] = new Map()
  for (let i = 0; i < ra.length; i++) {
    nb[ra[i]].set(rb[i], [rl[i], rs[i]])
    nb[rb[i]].set(ra[i], [rl[i], rs[i]])
  }
  const heap = new Heap(Math.max(16, ra.length * 2))
  for (let i = 0; i < ra.length; i++) heap.push(mergeCost(rl[i], rs[i], area[ra[i]], area[rb[i]], small, sh, r0), ra[i], rb[i])
  let next = n
  while (heap.size) {
    const k = heap.pop()
    const c = heap.c[k], a = heap.a[k], b = heap.b[k]
    if (!(alive[a] && alive[b])) continue
    const t = next++
    let hh = c
    if (height[a] + RISE > hh) hh = height[a] + RISE
    if (height[b] + RISE > hh) hh = height[b] + RISE
    height[t] = hh
    left[t] = a
    right[t] = b
    parent[a] = parent[b] = t
    alive[a] = alive[b] = 0
    alive[t] = 1
    area[t] = area[a] + area[b]
    const m = new Map()
    for (const x of [a, b]) {
      for (const [y, v] of nb[x]) {
        if (y === a || y === b) continue
        const cur = m.get(y)
        if (cur === undefined) m.set(y, [v[0], v[1]])
        else m.set(y, [cur[0] + v[0], cur[1] + v[1]])
        nb[y].delete(x)
      }
    }
    nb[t] = m
    for (const [y, v] of m) {
      nb[y].set(t, v)
      const cost = mergeCost(v[0], v[1], area[t], area[y], small, sh, r0)
      if (y < t) heap.push(cost, y, t)
      else heap.push(cost, t, y)
    }
    nb[a] = nb[b] = null
  }
  const roots = []
  for (let i = 0; i < next; i++) if (alive[i]) roots.push(i)
  let top = 0
  if (next > n) for (let i = 0; i < next; i++) if (height[i] > top) top = height[i]
  let head = 0
  while (roots.length - head > 1) {
    const a = roots[head++], b = roots[head++]
    const t = next++
    let hh = top + 1.0
    if (height[a] + RISE > hh) hh = height[a] + RISE
    if (height[b] + RISE > hh) hh = height[b] + RISE
    height[t] = hh
    left[t] = a
    right[t] = b
    parent[a] = parent[b] = t
    area[t] = area[a] + area[b]
    roots.push(t)
  }
  const cut = x => x.slice(0, next)
  return {N: next, root: roots[roots.length - 1], height: cut(height), left: cut(left), right: cut(right), parent: cut(parent), area: cut(area)}
}

// A depth-first leaf order, so each node's leaves, and so its faces, are one range.
function layout(n, tree, leaf, F) {
  const {N, left, right, root} = tree
  const lo = new Int32Array(N), hi = new Int32Array(N), leafpos = new Int32Array(n)
  let at = 0
  const sv = new Int32Array(2 * N + 2), ss = new Uint8Array(2 * N + 2)
  let sp = 0
  sv[sp] = root
  ss[sp++] = 0
  while (sp) {
    const v = sv[--sp], st = ss[sp]
    if (v < n) {
      lo[v] = at
      leafpos[v] = at++
      hi[v] = at
      continue
    }
    if (st === 0) {
      lo[v] = at
      sv[sp] = v
      ss[sp++] = 1
      sv[sp] = right[v]
      ss[sp++] = 0
      sv[sp] = left[v]
      ss[sp++] = 0
    } else hi[v] = at
  }
  const leafStart = new Int32Array(n + 1)
  for (let f = 0; f < F; f++) leafStart[leafpos[leaf[f]] + 1]++
  for (let i = 0; i < n; i++) leafStart[i + 1] += leafStart[i]
  const fill = leafStart.slice(0, n)
  const faceOrder = new Int32Array(F)
  for (let f = 0; f < F; f++) faceOrder[fill[leafpos[leaf[f]]]++] = f
  return {lo, hi, leafpos, faceOrder, leafStart}
}

// The faces on their leaf's border, in leaf order as faceOrder: a node's border runs
// through rimOrder[rimStart[lo] .. rimStart[hi]).
function rims(F, n, leaf, leafpos, tw) {
  const rimStart = new Int32Array(n + 1)
  const on = new Uint8Array(F)
  for (let f = 0; f < F; f++)
    for (let j = 0; j < 3; j++) {
      const t = tw[3 * f + j]
      if (t >= 0 && leaf[(t / 3) | 0] !== leaf[f]) {
        on[f] = 1
        rimStart[leafpos[leaf[f]] + 1]++
        break
      }
    }
  for (let i = 0; i < n; i++) rimStart[i + 1] += rimStart[i]
  const fill = rimStart.slice(0, n)
  const rimOrder = new Int32Array(rimStart[n])
  for (let f = 0; f < F; f++) if (on[f]) rimOrder[fill[leafpos[leaf[f]]]++] = f
  return {rimOrder, rimStart}
}

// --- walking the tree ----------------------------------------------------------------

function climb(tree, leaf, cap) {
  const {height, parent} = tree
  let best = leaf
  for (let v = parent[leaf]; v >= 0 && height[v] <= cap; v = parent[v]) best = v
  return best
}

const holds = (tree, v, p) => tree.lo[v] <= p && p < tree.hi[v]

// The highest ancestor of the face's leaf at or below `cap`: the part a click takes.
export function natural(tree, face, cap = NATURAL) {
  return climb(tree, tree.leaf[face], cap)
}

// The node's faces as [start, end) into tree.faceOrder: a draw range.
export function range(tree, node) {
  return [tree.leafStart[tree.lo[node]], tree.leafStart[tree.hi[node]]]
}

export function faces(tree, node) {
  const [a, b] = range(tree, node)
  return tree.faceOrder.subarray(a, b)
}

// The node a click on `face` with `key` takes, given the strokes so far ({node, face, key}):
// the highest ancestor of its leaf at or below `cap`, unless that is exactly another key's
// stroke: then its child under the cursor, so a click inside a painted part paints a part of
// it (a Remove on a shoe painted with its leg takes the shoe). Smaller strokes sit on top of
// bigger ones (layers()).
export function region(tree, strokes, face, key, cap = NATURAL) {
  const {leaf, parent} = tree
  const l = leaf[face]
  const D = climb(tree, l, cap)
  if (D === l || !strokes.some(s => s.key !== key && s.node === D)) return D
  let v = l
  while (parent[v] !== D) v = parent[v]
  return v
}

// The resize ladder at a face, smallest first: the ancestors of its leaf, each at least STEP
// times the area of the one before, through the part a click takes now (at `cap`) and up to
// the whole mesh. Leave the stroke being resized out of `strokes`.
export function stops(tree, face, strokes = [], key = null, cap = NATURAL) {
  const {area, parent} = tree
  const at = region(tree, strokes, face, key, cap)
  const below = []
  for (let v = tree.leaf[face]; v !== at; v = parent[v]) below.push(v)
  const out = []
  let last = area[at]
  for (let i = below.length - 1; i >= 0; i--) {
    if (area[below[i]] * STEP > last) continue
    out.push(below[i])
    last = area[below[i]]
  }
  out.reverse()
  out.push(at)
  for (let v = parent[at]; v >= 0; v = parent[v]) if (area[v] >= STEP * area[out[out.length - 1]]) out.push(v)
  return out
}

// The order strokes on `nodes` paint in: the biggest part first, equal parts in their order,
// so smaller strokes sit on top of bigger ones and a later one on top of its equal.
export function layers(tree, nodes) {
  return nodes.map((_, i) => i).sort((a, b) => tree.area[nodes[b]] - tree.area[nodes[a]] || a - b)
}

// --- a part's border on its crease ------------------------------------------------------

const IN = 1
const OUT = 2
const ALIKE = 3
const DIGIT = 11 // radix sort digit, bits

// The node's faces with its border snapped to the creases. Below the natural level a part's
// border runs along its leaves' borders, as much as a leaf across off the crease. Faces
// within reach of the border, on each side, are taken again by the minimax rule (a seeded
// watershed): the faces further in and out are the seeds, and edges join regions in order
// of their crease (hrank), but never an inner seed's region to an outer one's. The reach is
// tree.band hops, or less than half the depth of a side thinner than that, so a small part
// keeps its middle; a piece of either side wholly within reach (a hole in the part, say)
// keeps all its faces. Faces within reach in `keep` (a stroke's own face) are inner seeds
// too. The nodes in `same` (parts painted alike) that lie outside this one are no border:
// their faces next to the band are seeds of their own, and a face they take stays as it was
// (a face of this part stays in it, another stays out), so two parts of one colour stay
// joined and neither takes the other's faces. A face no seed reaches stays as it was too.
// Returns the kept faces in faceOrder order, then the gained ones ascending.
export function refine(tree, node, {keep = [], same = []} = {}) {
  const {tw, hrank, leaf, leafpos, leafStart, faceOrder, rimOrder, rimStart, band} = tree
  const vlo = tree.lo[node], vhi = tree.hi[node]
  // The leaf ranges of the parts painted alike, outside this one.
  const alike = []
  for (const v of same) if (tree.hi[v] <= vlo || tree.lo[v] >= vhi) alike.push(tree.lo[v], tree.hi[v])
  const like = p => {
    for (let i = 0; i < alike.length; i += 2) if (p >= alike[i] && p < alike[i + 1]) return true
    return false
  }
  const [a, b] = range(tree, node)
  const s = scratch(tree)
  const gen = ++s.gen
  const {mark} = s
  // By local id, a face's place in `list`: the faces by hop level from the border, both
  // sides at once; its side and level; a union-find parent, first for the pieces of each
  // side, then for the watershed; its label.
  let {list, side, level, uf} = s
  let m = 0
  for (let k = rimStart[vlo], end = rimStart[vhi]; k < end; k++) {
    const f = rimOrder[k]
    for (let j = 0; j < 3; j++) {
      const t = tw[3 * f + j]
      if (t < 0) continue
      const g = (t / 3) | 0
      const p = leafpos[leaf[g]]
      if ((p >= vlo && p < vhi) || (alike.length && like(p))) continue
      if (m + 2 > list.length) ({list, side, level, uf} = grow(s, m + 2))
      if (mark[2 * f] !== gen) {
        mark[2 * f] = gen
        mark[2 * f + 1] = m
        list[m] = f
        side[m] = IN
        uf[m] = m
        level[m++] = 0
      }
      if (mark[2 * g] !== gen) {
        mark[2 * g] = gen
        mark[2 * g + 1] = m
        list[m] = g
        side[m] = OUT
        uf[m] = m
        level[m++] = 0
      }
    }
  }
  if (!m) return faceOrder.slice(a, b)
  // Every face next to the other side is at level 0, so a new face is on its finder's side
  // and piece; a face of a part alike is a seed of its own past the band, never walked from.
  // Each edge out of a face at a level up to `band` goes on the list once: as the crease's
  // place and the two local ids.
  let {key, ex, ey} = s
  let n = 0
  const last = [0, 0, 0]
  for (let d = 0, u = 0; d <= band && u < m; d++) {
    for (const end = m; u < end; u++) {
      if (level[u] > band) continue
      const f = list[u], sd = side[u]
      for (let j = 0; j < 3; j++) {
        const h = 3 * f + j
        const t = tw[h]
        if (t < 0) continue
        const g = (t / 3) | 0
        let w
        if (mark[2 * g] !== gen) {
          if (m === list.length) ({list, side, level, uf} = grow(s, m + 1))
          mark[2 * g] = gen
          mark[2 * g + 1] = w = m
          list[m] = g
          if (alike.length && like(leafpos[leaf[g]])) {
            side[m] = ALIKE
            uf[m] = m
            level[m++] = band + 1
          } else {
            side[m] = sd
            uf[m] = u
            level[m++] = d + 1
            last[sd] = d + 1
            if (d < band && g < f) continue
          }
        } else {
          w = mark[2 * g + 1]
          if (side[w] === sd) {
            let x = u, y = w
            while (uf[x] !== x) x = uf[x] = uf[uf[x]]
            while (uf[y] !== y) y = uf[y] = uf[uf[y]]
            if (x !== y) uf[y] = x
          }
          if (level[w] <= band && g < f) continue
        }
        if (hrank[h] < 0) continue
        if (n === key.length) ({key, ex, ey} = growEdges(s, n + 1))
        key[n] = hrank[h]
        ex[n] = u
        ey[n++] = w
      }
    }
  }
  let reach = band
  for (const sd of [IN, OUT]) if (last[sd] <= band) reach = Math.min(reach, (last[sd] - 1) >> 1)
  if (reach < 0) return faceOrder.slice(a, b)
  // Seeds carry their side; faces within reach are free (label 0), but for a piece that lies
  // wholly within it.
  const {lab, top} = s
  for (let u = 0; u < m; u++) top[u] = -1
  for (let u = 0; u < m; u++) {
    let x = u
    while (uf[x] !== x) x = uf[x] = uf[uf[x]]
    uf[u] = x
    if (level[u] > top[x]) top[x] = level[u]
  }
  for (let u = 0; u < m; u++) lab[u] = level[u] <= reach && top[uf[u]] > reach ? 0 : side[u]
  for (let u = 0; u < m; u++) uf[u] = u
  for (const f of keep) if (mark[2 * f] === gen && !lab[mark[2 * f + 1]]) lab[mark[2 * f + 1]] = IN
  sortEdges(s, n, tree.E)
  ;({key, ex, ey} = s)
  for (let i = 0; i < n; i++) {
    let x = ex[i], y = ey[i]
    while (uf[x] !== x) x = uf[x] = uf[uf[x]]
    while (uf[y] !== y) y = uf[y] = uf[uf[y]]
    if (x === y) continue
    const lx = lab[x], ly = lab[y]
    if (lx && ly && lx !== ly) continue
    uf[y] = x
    if (!lx) lab[x] = ly
  }
  // Faces that changed side (`level` is done with: it holds 1 for those); the leaves that
  // lost one are copied face by face.
  const moved = level
  const gained = []
  let dropped = 0
  const {leafSeen} = s
  for (let u = 0; u < m; u++) {
    let x = u
    while (uf[x] !== x) x = uf[x] = uf[uf[x]]
    const l = lab[x]
    moved[u] = (side[u] === IN && l === OUT) || (side[u] === OUT && l === IN) ? 1 : 0
    if (!moved[u]) continue
    const f = list[u]
    if (side[u] === OUT) gained.push(f)
    else {
      dropped++
      leafSeen[leafpos[leaf[f]]] = gen
    }
  }
  const out = new Int32Array(b - a - dropped + gained.length)
  if (!dropped) out.set(faceOrder.subarray(a, b))
  else
    for (let p = vlo, i = 0; p < vhi; p++) {
      const x = leafStart[p], y = leafStart[p + 1]
      if (leafSeen[p] !== gen) {
        out.set(faceOrder.subarray(x, y), i)
        i += y - x
        continue
      }
      for (let k = x; k < y; k++) {
        const f = faceOrder[k]
        if (mark[2 * f] !== gen || !moved[mark[2 * f + 1]]) out[i++] = f
      }
    }
  out.set(Int32Array.from(gained).sort(), b - a - dropped)
  return out
}

const scratches = new WeakMap()

// refine()'s work arrays for a tree: by face a stamp (this call's or not) and a local id,
// side by side; by leaf a stamp; the rest by local id or by edge, grown as a band needs.
function scratch(tree) {
  let s = scratches.get(tree)
  if (!s || s.gen >= 0x7fffffff) {
    s = {gen: 0, mark: new Int32Array(2 * tree.F), leafSeen: new Int32Array(tree.n)}
    grow(s, 1024)
    growEdges(s, 2048)
    scratches.set(tree, s)
  }
  return s
}

const LOCAL = [["list", Int32Array], ["side", Uint8Array], ["level", Int32Array], ["uf", Int32Array], ["lab", Uint8Array], ["top", Int32Array]]
const EDGES = ["key", "ex", "ey", "key2", "ex2", "ey2"]

function grow(s, need) {
  const cap = Math.max(need, 2 * (s.list?.length || 0))
  for (const [k, T] of LOCAL) {
    const next = new T(cap)
    if (s[k]) next.set(s[k])
    s[k] = next
  }
  return s
}

function growEdges(s, need) {
  const cap = Math.max(need, 2 * (s.key?.length || 0))
  for (const k of EDGES) {
    const next = new Int32Array(cap)
    if (s[k]) next.set(s[k])
    s[k] = next
  }
  return s
}

// The first n edges (s.key, s.ex, s.ey) in rising key order, each key below E: an LSD radix
// sort. The sorted edges end up in s.key, s.ex, s.ey.
function sortEdges(s, n, E) {
  const size = 1 << DIGIT, mask = size - 1
  const cnt = new Int32Array(size)
  for (let shift = 0; shift < 32 && (E - 1) >>> shift; shift += DIGIT) {
    const {key, ex, ey, key2, ex2, ey2} = s
    cnt.fill(0)
    for (let i = 0; i < n; i++) cnt[(key[i] >>> shift) & mask]++
    for (let i = 0, sum = 0; i < size; i++) {
      const c = cnt[i]
      cnt[i] = sum
      sum += c
    }
    for (let i = 0; i < n; i++) {
      const j = cnt[(key[i] >>> shift) & mask]++
      key2[j] = key[i]
      ex2[j] = ex[i]
      ey2[j] = ey[i]
    }
    Object.assign(s, {key: key2, ex: ex2, ey: ey2, key2: key, ex2: ex, ey2: ey})
  }
}

// --- part rules (docs/PLUGINS.md 2.7) --------------------------------------------------

const round4 = x => Math.floor(x * 1e4 + 0.5) / 1e4
const positive = x => typeof x === "number" && x > 0
const xyz = p => (p.length === 3 ? [+p[0], +p[1], +p[2]] : [+p.x, +p.y, +p.z])

// The part rule for `node`, clicked at `point` on `face`, on the render `sha`.
export function describe(tree, node, face, point, sha) {
  const rule = {at: xyz(point).map(round4), face, area_mm2: tree.area[node], part_mm2: tree.total}
  if (sha) rule.stl_sha256 = sha
  return rule
}

// The ancestor of `leaf` whose area is nearest `target` by ratio; ties go to the lower node.
function nearestArea(tree, leaf, target) {
  const {area, parent} = tree
  let best = leaf, bd = Infinity
  for (let v = leaf; v >= 0; v = parent[v]) {
    const d = Math.abs(Math.log(area[v] / target))
    if (d < bd) {
      bd = d
      best = v
    }
  }
  return best
}

// A part rule back to its node. On the render it was made on (same sha) its face's chain
// holds a node of exactly its area. On another render the face is the one nearest `at`,
// and the area follows a uniform rescale when the point lands on the rescaled surface;
// throws when the point is off the surface. No area means the natural part there.
export function resolve(tree, rule, sha = tree.sha256) {
  return place(tree, rule, sha).node
}

// resolve(), and the face the rule stands on: {node, face}.
export function place(tree, rule, sha = tree.sha256) {
  const at = rule.at ? xyz(rule.at) : []
  if (at.length !== 3 || !at.every(Number.isFinite)) throw new Error(`A part rule's at is a point [x, y, z], not ${JSON.stringify(rule.at)}.`)
  let f = -1, scale = 1
  const face = rule.face
  if (sha && rule.stl_sha256 === sha && Number.isInteger(face) && face >= 0 && face < tree.F) f = face
  else {
    const bvh = treeBVH(tree)
    const far = Math.max(FAR_MM, FAR_SHARE * tree.diag)
    const ratio = positive(rule.part_mm2) ? tree.total / rule.part_mm2 : 1
    let hit = closest(bvh, tree.position, at)
    if (Math.abs(ratio - 1) > RESCALE) {
      const s = Math.sqrt(ratio)
      const [mn, mx] = tree.bbox
      for (const c of [[0, 0, 0], [0, 1, 2].map(k => (mn[k] + mx[k]) / 2)]) {
        const other = closest(bvh, tree.position, at.map((x, k) => c[k] + (x - c[k]) * s))
        if (other.d < hit.d) {
          hit = other
          scale = ratio
        }
      }
    }
    if (!(hit.d <= far)) throw new Error(`The part's point is ${hit.d.toFixed(1)} mm from the surface: paint it again.`)
    f = hit.face
    if (scale === 1 && Number.isInteger(face) && face >= 0 && face < tree.F && faceDistance(tree.position, face, at) <= hit.d + SAME_POINT) f = face
  }
  const node = positive(rule.area_mm2) ? nearestArea(tree, tree.leaf[f], rule.area_mm2 * scale) : natural(tree, f)
  return {node, face: f}
}

// Each face's owner among `items` ({rule, key}): the item's index, or -1. Items paint in
// layers() order, so smaller parts sit on top. With `refine` each part's border is snapped
// to its crease (refine()), keeping the item's own face, and parts of one key stay joined.
export function replay(tree, items, opts = {}) {
  const owner = new Int32Array(tree.F).fill(-1)
  const placed = items.map(({rule}) => place(tree, rule))
  for (const i of layers(tree, placed.map(p => p.node))) {
    const {node, face} = placed[i]
    const key = items[i].key
    const same = key == null ? [] : placed.filter((_, j) => j !== i && items[j].key === key).map(p => p.node)
    if (opts.refine) for (const f of refine(tree, node, {keep: [face], same})) owner[f] = i
    else {
      const [a, b] = range(tree, node)
      for (let k = a; k < b; k++) owner[tree.faceOrder[k]] = i
    }
  }
  return owner
}

// --- picking: a flat binned BVH over the faces ------------------------------------------

export function buildBVH(position, leafSize = 4) {
  const F = position.length / 9
  const idx = new Int32Array(F)
  const cx = new Float32Array(F), cy = new Float32Array(F), cz = new Float32Array(F)
  const bmin = new Float32Array(3 * F), bmax = new Float32Array(3 * F)
  for (let f = 0; f < F; f++) {
    idx[f] = f
    const o = 9 * f
    for (let k = 0; k < 3; k++) {
      const a = position[o + k], b = position[o + 3 + k], c = position[o + 6 + k]
      bmin[3 * f + k] = Math.min(a, b, c)
      bmax[3 * f + k] = Math.max(a, b, c)
    }
    cx[f] = (bmin[3 * f] + bmax[3 * f]) / 2
    cy[f] = (bmin[3 * f + 1] + bmax[3 * f + 1]) / 2
    cz[f] = (bmin[3 * f + 2] + bmax[3 * f + 2]) / 2
  }
  const cap = Math.max(1, 2 * F + 1)
  const nmin = new Float32Array(3 * cap), nmax = new Float32Array(3 * cap)
  const nleft = new Int32Array(cap), nstart = new Int32Array(cap), ncount = new Int32Array(cap)
  let nodes = 0
  const C = [cx, cy, cz]
  const stack = [[0, F, nodes++]]
  while (stack.length) {
    const [s, e, id] = stack.pop()
    let x0 = Infinity, y0 = Infinity, z0 = Infinity, x1 = -Infinity, y1 = -Infinity, z1 = -Infinity
    let c0 = Infinity, c1 = Infinity, c2 = Infinity, d0 = -Infinity, d1 = -Infinity, d2 = -Infinity
    for (let i = s; i < e; i++) {
      const f = idx[i]
      if (bmin[3 * f] < x0) x0 = bmin[3 * f]
      if (bmin[3 * f + 1] < y0) y0 = bmin[3 * f + 1]
      if (bmin[3 * f + 2] < z0) z0 = bmin[3 * f + 2]
      if (bmax[3 * f] > x1) x1 = bmax[3 * f]
      if (bmax[3 * f + 1] > y1) y1 = bmax[3 * f + 1]
      if (bmax[3 * f + 2] > z1) z1 = bmax[3 * f + 2]
      if (cx[f] < c0) c0 = cx[f]
      if (cy[f] < c1) c1 = cy[f]
      if (cz[f] < c2) c2 = cz[f]
      if (cx[f] > d0) d0 = cx[f]
      if (cy[f] > d1) d1 = cy[f]
      if (cz[f] > d2) d2 = cz[f]
    }
    nmin[3 * id] = x0
    nmin[3 * id + 1] = y0
    nmin[3 * id + 2] = z0
    nmax[3 * id] = x1
    nmax[3 * id + 1] = y1
    nmax[3 * id + 2] = z1
    if (e - s <= leafSize) {
      nstart[id] = s
      ncount[id] = e - s
      continue
    }
    const ext = [d0 - c0, d1 - c1, d2 - c2]
    const ax = ext[0] >= ext[1] && ext[0] >= ext[2] ? 0 : ext[1] >= ext[2] ? 1 : 2
    const split = ax === 0 ? (c0 + d0) / 2 : ax === 1 ? (c1 + d1) / 2 : (c2 + d2) / 2
    const ca = C[ax]
    let i = s, j = e - 1
    while (i <= j) {
      if (ca[idx[i]] < split) i++
      else {
        const t = idx[i]
        idx[i] = idx[j]
        idx[j--] = t
      }
    }
    let mid = i
    if (mid === s || mid === e) mid = (s + e) >> 1
    const l = nodes++, r = nodes++
    nleft[id] = l
    ncount[id] = 0
    stack.push([mid, e, r], [s, mid, l])
  }
  // The node arrays were sized for the worst case: keep the nodes made.
  return {idx, nmin: nmin.slice(0, 3 * nodes), nmax: nmax.slice(0, 3 * nodes), nleft: nleft.slice(0, nodes), nstart: nstart.slice(0, nodes), ncount: ncount.slice(0, nodes), nodes}
}

const bvhs = new WeakMap()

export function installBVH(position, bvh) {
  bvhs.set(position, bvh)
}

// One BVH per position array, whoever asks first: picking a big mesh (objects.js), Colors,
// Curve split and part rules all search the same faces.
export function bvhFor(position) {
  let bvh = bvhs.get(position)
  if (!bvh) {
    bvh = buildBVH(position)
    bvhs.set(position, bvh)
  }
  return bvh
}

function treeBVH(tree) {
  if (!tree.position) throw new Error("This part tree has no positions to search.")
  return bvhFor(tree.position)
}

// The nearest hit of the ray origin + t dir (t > 0) that `accept(face, t)` takes, if given
// (a section plane's clipped side, say): {face, point, t}, or null.
export function raycast(bvh, position, origin, dir, accept = null) {
  const [ox, oy, oz] = xyz(origin)
  const [dx, dy, dz] = xyz(dir)
  const {idx, nmin, nmax, nleft, nstart, ncount} = bvh
  if (!bvh.nodes || !idx.length) return null
  const ix = 1 / dx, iy = 1 / dy, iz = 1 / dz
  const stack = new Int32Array(256)
  let sp = 0
  stack[sp++] = 0
  let best = -1, bt = Infinity
  while (sp) {
    const id = stack[--sp]
    let t0 = (nmin[3 * id] - ox) * ix, t1 = (nmax[3 * id] - ox) * ix
    let tmin = Math.min(t0, t1), tmax = Math.max(t0, t1)
    t0 = (nmin[3 * id + 1] - oy) * iy
    t1 = (nmax[3 * id + 1] - oy) * iy
    tmin = Math.max(tmin, Math.min(t0, t1))
    tmax = Math.min(tmax, Math.max(t0, t1))
    t0 = (nmin[3 * id + 2] - oz) * iz
    t1 = (nmax[3 * id + 2] - oz) * iz
    tmin = Math.max(tmin, Math.min(t0, t1))
    tmax = Math.min(tmax, Math.max(t0, t1))
    if (tmax < Math.max(tmin, 0) || tmin > bt) continue
    if (ncount[id] > 0) {
      for (let k = nstart[id]; k < nstart[id] + ncount[id]; k++) {
        const f = idx[k], o = 9 * f
        // Moller-Trumbore
        const e1x = position[o + 3] - position[o], e1y = position[o + 4] - position[o + 1], e1z = position[o + 5] - position[o + 2]
        const e2x = position[o + 6] - position[o], e2y = position[o + 7] - position[o + 1], e2z = position[o + 8] - position[o + 2]
        const px = dy * e2z - dz * e2y, py = dz * e2x - dx * e2z, pz = dx * e2y - dy * e2x
        const det = e1x * px + e1y * py + e1z * pz
        if (Math.abs(det) < 1e-12) continue
        const inv = 1 / det
        const sx = ox - position[o], sy = oy - position[o + 1], sz = oz - position[o + 2]
        const u = (sx * px + sy * py + sz * pz) * inv
        if (u < 0 || u > 1) continue
        const qx = sy * e1z - sz * e1y, qy = sz * e1x - sx * e1z, qz = sx * e1y - sy * e1x
        const v = (dx * qx + dy * qy + dz * qz) * inv
        if (v < 0 || u + v > 1) continue
        const t = (e2x * qx + e2y * qy + e2z * qz) * inv
        if (t > 1e-9 && t < bt && (!accept || accept(f, t))) {
          bt = t
          best = f
        }
      }
    } else {
      stack[sp++] = nleft[id] + 1
      stack[sp++] = nleft[id]
    }
  }
  return best < 0 ? null : {face: best, point: [ox + bt * dx, oy + bt * dy, oz + bt * dz], t: bt}
}

// Squared distance from p to face f, the closest point written into out (Ericson's
// Voronoi regions).
// clay_py.parts does the same arithmetic in the same order, so both find the same face.
function closestOnFace(position, f, px, py, pz, out) {
  const o = 9 * f
  const ax = position[o], ay = position[o + 1], az = position[o + 2]
  const bx = position[o + 3], by = position[o + 4], bz = position[o + 5]
  const cx = position[o + 6], cy = position[o + 7], cz = position[o + 8]
  const abx = bx - ax, aby = by - ay, abz = bz - az
  const acx = cx - ax, acy = cy - ay, acz = cz - az
  const apx = px - ax, apy = py - ay, apz = pz - az
  const d1 = abx * apx + aby * apy + abz * apz
  const d2 = acx * apx + acy * apy + acz * apz
  const bpx = px - bx, bpy = py - by, bpz = pz - bz
  const d3 = abx * bpx + aby * bpy + abz * bpz
  const d4 = acx * bpx + acy * bpy + acz * bpz
  const cpx = px - cx, cpy = py - cy, cpz = pz - cz
  const d5 = abx * cpx + aby * cpy + abz * cpz
  const d6 = acx * cpx + acy * cpy + acz * cpz
  const vc = d1 * d4 - d3 * d2
  const vb = d5 * d2 - d1 * d6
  const va = d3 * d6 - d5 * d4
  // the closest point is a + u ab + v ac
  let u = 0, v = 0
  if (d1 <= 0 && d2 <= 0) u = 0
  else if (d3 >= 0 && d4 <= d3) u = 1
  else if (vc <= 0 && d1 >= 0 && d3 <= 0) u = d1 / (d1 - d3)
  else if (d6 >= 0 && d5 <= d6) v = 1
  else if (vb <= 0 && d2 >= 0 && d6 <= 0) v = d2 / (d2 - d6)
  else if (va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0) {
    v = (d4 - d3) / (d4 - d3 + (d5 - d6))
    u = 1 - v
  } else {
    const denom = 1 / (va + vb + vc)
    u = vb * denom
    v = vc * denom
  }
  const qx = ax + u * abx + v * acx, qy = ay + u * aby + v * acy, qz = az + u * abz + v * acz
  const ex = px - qx, ey = py - qy, ez = pz - qz
  if (out) {
    out[0] = qx
    out[1] = qy
    out[2] = qz
  }
  return ex * ex + ey * ey + ez * ez
}

function faceDistance(position, f, p) {
  return Math.sqrt(closestOnFace(position, f, p[0], p[1], p[2], null))
}

// The surface point nearest `point`: {face, point, d}; the lowest face wins a tie.
export function closest(bvh, position, point) {
  const [px, py, pz] = xyz(point)
  const {idx, nmin, nmax, nleft, nstart, ncount} = bvh
  const q = [0, 0, 0]
  let best = -1, bd = Infinity, bp = [px, py, pz]
  if (!bvh.nodes || !idx.length) return {face: -1, point: bp, d: Infinity}
  const boxDist = id => {
    let s = 0
    for (let k = 0; k < 3; k++) {
      const v = k === 0 ? px : k === 1 ? py : pz
      const lo = nmin[3 * id + k], hi = nmax[3 * id + k]
      const e = v < lo ? lo - v : v > hi ? v - hi : 0
      s += e * e
    }
    return s
  }
  const stack = [0]
  while (stack.length) {
    const id = stack.pop()
    if (boxDist(id) > bd * (1 + 1e-9)) continue
    if (ncount[id] > 0) {
      for (let k = nstart[id]; k < nstart[id] + ncount[id]; k++) {
        const f = idx[k]
        const d = closestOnFace(position, f, px, py, pz, q)
        if (d < bd || (d === bd && f < best)) {
          bd = d
          best = f
          bp = [q[0], q[1], q[2]]
        }
      }
    } else {
      const l = nleft[id], r = l + 1
      if (boxDist(l) <= boxDist(r)) stack.push(r, l)
      else stack.push(l, r)
    }
  }
  return {face: best, point: bp, d: Math.sqrt(bd)}
}

// --- mirror ----------------------------------------------------------------------------

// Exact nearest face centroid (lowest index on ties) on a uniform grid.
export function centroidGrid(tree, cellsPerAxis = 64) {
  const {cen, F} = tree
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity]
  for (let f = 0; f < F; f++)
    for (let k = 0; k < 3; k++) {
      const v = cen[3 * f + k]
      if (v < mn[k]) mn[k] = v
      if (v > mx[k]) mx[k] = v
    }
  const size = Math.max(mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]) / cellsPerAxis || 1
  const dim = [0, 1, 2].map(k => Math.max(1, Math.ceil((mx[k] - mn[k]) / size) + 1))
  const cell = (x, k) => Math.min(dim[k] - 1, Math.max(0, Math.floor((x - mn[k]) / size)))
  const outside = (x, c, k) => Math.max(0, mn[k] + c * size - x, x - (mn[k] + (c + 1) * size))
  const count = new Int32Array(dim[0] * dim[1] * dim[2] + 1)
  const cid = new Int32Array(F)
  for (let f = 0; f < F; f++) {
    const c = cell(cen[3 * f], 0) + dim[0] * (cell(cen[3 * f + 1], 1) + dim[1] * cell(cen[3 * f + 2], 2))
    cid[f] = c
    count[c + 1]++
  }
  for (let i = 1; i < count.length; i++) count[i] += count[i - 1]
  const fill = count.slice()
  const items = new Int32Array(F)
  for (let f = 0; f < F; f++) items[fill[cid[f]]++] = f
  const reachMax = Math.max(...dim)
  return (x, y, z) => {
    const cx = cell(x, 0), cy = cell(y, 1), cz = cell(z, 2)
    const ox = outside(x, cx, 0), oy = outside(y, cy, 1), oz = outside(z, cz, 2)
    const dOut = Math.sqrt(ox * ox + oy * oy + oz * oz)
    let best = -1, bd = Infinity
    for (let r = 0; ; r++) {
      // the shell r cells around the cell; stop once it is farther than the best
      for (let i = cx - r; i <= cx + r; i++)
        for (let j = cy - r; j <= cy + r; j++)
          for (let k = cz - r; k <= cz + r; k++) {
            if (Math.max(Math.abs(i - cx), Math.abs(j - cy), Math.abs(k - cz)) !== r) continue
            if (i < 0 || j < 0 || k < 0 || i >= dim[0] || j >= dim[1] || k >= dim[2]) continue
            const c = i + dim[0] * (j + dim[1] * k)
            for (let t = count[c]; t < count[c + 1]; t++) {
              const f = items[t]
              const dx = cen[3 * f] - x, dy = cen[3 * f + 1] - y, dz = cen[3 * f + 2] - z
              const d = dx * dx + dy * dy + dz * dz
              if (d < bd || (d === bd && f < best)) {
                bd = d
                best = f
              }
            }
          }
      const reach = r * size - dOut // every face not yet visited is at least this far
      if (best >= 0 && reach > 0 && reach * reach > bd) return best
      if (r > reachMax) return best
    }
  }
}

// The part's mirror plane, {axis (0 x, 1 y), offset, score}, or null when it isn't
// symmetric: centroids mirrored through the area-weighted centre must land, at the median,
// within MIRROR_MAX of the diagonal of another centroid.
export function mirror(tree) {
  const {F, cen, faceArea, total, diag} = tree
  if (!(total > 0) || !(diag > 0)) return null
  let sx = 0, sy = 0
  for (let f = 0; f < F; f++) {
    sx += cen[3 * f] * faceArea[f]
    sy += cen[3 * f + 1] * faceArea[f]
  }
  const mid = [sx / total, sy / total]
  const near = centroidGrid(tree)
  const S = Math.min(MIRROR_SAMPLES, F)
  let best = null
  for (const axis of [0, 1]) {
    const offset = mid[axis]
    const d = new Float64Array(S)
    for (let i = 0; i < S; i++) {
      const f = (i * F - ((i * F) % S)) / S
      const p = [cen[3 * f], cen[3 * f + 1], cen[3 * f + 2]]
      p[axis] = 2 * offset - p[axis]
      const g = near(p[0], p[1], p[2])
      const dx = cen[3 * g] - p[0], dy = cen[3 * g + 1] - p[1], dz = cen[3 * g + 2] - p[2]
      d[i] = Math.sqrt(dx * dx + dy * dy + dz * dz)
    }
    d.sort()
    const score = d[S >> 1] / diag
    if (!best || score < best.score) best = {axis, offset, score}
  }
  return best.score <= MIRROR_MAX ? best : null
}

// A rule's mirror image across `plane`: the face nearest the mirrored point and the
// ancestor of its leaf nearest the original's area. Null when the mirrored point falls in
// the original part (a centred part, like a face).
export function twin(tree, bvh, position, rule, plane, sha = tree.sha256) {
  const node = resolve(tree, rule, sha)
  const p = xyz(rule.at)
  p[plane.axis] = 2 * plane.offset - p[plane.axis]
  const hit = closest(bvh, position, p)
  if (hit.face < 0) return null
  const l = tree.leaf[hit.face]
  if (holds(tree, node, tree.leafpos[l])) return null
  return describe(tree, nearestArea(tree, l, tree.area[node]), hit.face, hit.point, sha)
}

// --- outlines --------------------------------------------------------------------------

// Segment endpoints (6 floats each) along every edge whose two faces have different labels.
export function outlines(tree, position, labels) {
  const {tw, F} = tree
  let count = 0
  for (let h = 0; h < 3 * F; h++) {
    const t = tw[h]
    if (t > h && labels[(h / 3) | 0] !== labels[(t / 3) | 0]) count++
  }
  const out = new Float32Array(count * 6)
  for (let h = 0, i = 0; h < 3 * F; h++) {
    const t = tw[h]
    if (!(t > h && labels[(h / 3) | 0] !== labels[(t / 3) | 0])) continue
    const f = (h / 3) | 0, k = h - 3 * f
    const a = 9 * f + 3 * k, b = 9 * f + 3 * ((k + 1) % 3)
    out[i++] = position[a]
    out[i++] = position[a + 1]
    out[i++] = position[a + 2]
    out[i++] = position[b]
    out[i++] = position[b + 1]
    out[i++] = position[b + 2]
  }
  return out
}
