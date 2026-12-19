// Mesh kernels for Curve split (docs/PLUGINS.md 8.1): a part's welded vertex graph and
// its edges, the valley strength of every edge, valley-weighted routes between vertices,
// the faces a set of loop edges cuts apart, and contour lines on a grid. Pure typed-array
// code with no three.js. py/src/clay_py/seams.py (Surface, route, piece_from_curve) follows
// the same rules, but its solver and search are scipy's, so a route can differ slightly
// where costs nearly tie; the viewer sends the curve's points, and step 2 draws Python's seams.
//
// A mesh is non-indexed STL order: face f is STL facet f, 9 floats at position[9f].

export const VALLEY_RADIUS = 1.0 // mm, the geodesic smoothing radius of the valley strength
export const VALLEY_PERCENTILE = 97
export const ROUTE_CREASE = 0.85 // a drawn segment's edge costs len * (1 - 0.85 v)
export const BACKTRACK = 0.3 // share of a loop that may retrace itself
const WELD = 1e4 // 1 / the weld grid in mm, as parts.js welds
const CG_RTOL = 1e-4
const CG_ITERS = 200

const graphs = new WeakMap()

// The welded graph of a non-indexed position buffer, cached per buffer:
//   ids (Int32, 3F): each corner's vertex; V (Float64, 3nv): vertex positions
//   live (Uint8, F): faces with three distinct vertices; the rest are in no graph
//   E (Int32, 2ne): each edge's vertices, low id first; EF (Int32, 2ne): the face holding
//   half-edge lo -> hi (the face on its left), then the other; FE (Int32, 3F): face f's
//   edge from corner k to k + 1, -1 on a dead face
//   elen (Float64, ne), fn (Float64, 3F) unit normals, farea, cen (Float64, 3F)
//   vstart/vnbr/vedge: CSR vertex adjacency; meanEdge
//   open: edges that aren't shared by exactly two faces turned the same way
export function graph(position) {
  let g = graphs.get(position)
  if (g) return g
  const F = position.length / 9
  const nv3 = 3 * F
  // Weld: vertex ids by first appearance of each position on the 1e-4 mm grid (parts.js step 1).
  const bits = new Int32Array(nv3 * 3)
  for (let i = 0; i < nv3 * 3; i++) bits[i] = Math.floor(position[i] * WELD + 0.5)
  let cap = 1
  while (cap < nv3 * 2) cap <<= 1
  const mask = cap - 1
  const table = new Int32Array(cap).fill(-1)
  const rep = new Int32Array(nv3)
  const ids = new Int32Array(nv3)
  let nv = 0
  for (let c = 0; c < nv3; c++) {
    const x = bits[3 * c], y = bits[3 * c + 1], z = bits[3 * c + 2]
    let h = Math.imul(x, 0x9e3779b1) ^ Math.imul(y, 0x85ebca77) ^ Math.imul(z, 0xc2b2ae3d)
    h = (h ^ (h >>> 15)) & mask
    for (;;) {
      const id = table[h]
      if (id < 0) {
        table[h] = nv
        rep[nv] = c
        ids[c] = nv++
        break
      }
      const r = 3 * rep[id]
      if (bits[r] === x && bits[r + 1] === y && bits[r + 2] === z) {
        ids[c] = id
        break
      }
      h = (h + 1) & mask
    }
  }
  const V = new Float64Array(3 * nv)
  for (let v = 0; v < nv; v++) for (let k = 0; k < 3; k++) V[3 * v + k] = position[3 * rep[v] + k]

  const live = new Uint8Array(F)
  for (let f = 0; f < F; f++) {
    const a = ids[3 * f], b = ids[3 * f + 1], c = ids[3 * f + 2]
    live[f] = a !== b && b !== c && c !== a ? 1 : 0
  }

  // Edges: one per vertex pair, from the live faces' half-edges.
  const ekLo = new Int32Array(cap).fill(-1)
  const ekHi = new Int32Array(cap)
  const eid = new Int32Array(cap)
  const E = new Int32Array(2 * nv3)
  const EF = new Int32Array(2 * nv3).fill(-1)
  const count = new Uint8Array(nv3)
  const forward = new Uint8Array(nv3)
  const FE = new Int32Array(nv3).fill(-1)
  let ne = 0
  for (let f = 0; f < F; f++) {
    if (!live[f]) continue
    for (let k = 0; k < 3; k++) {
      const a = ids[3 * f + k], b = ids[3 * f + ((k + 1) % 3)]
      const lo = a < b ? a : b, hi = a < b ? b : a
      let s = (Math.imul(lo, 0x9e3779b1) ^ Math.imul(hi, 0x85ebca77)) >>> 0
      s = (s ^ (s >>> 15)) & mask
      let e
      for (;;) {
        if (ekLo[s] < 0) {
          ekLo[s] = lo
          ekHi[s] = hi
          eid[s] = e = ne++
          E[2 * e] = lo
          E[2 * e + 1] = hi
          break
        }
        if (ekLo[s] === lo && ekHi[s] === hi) {
          e = eid[s]
          break
        }
        s = (s + 1) & mask
      }
      FE[3 * f + k] = e
      if (count[e] < 255) count[e]++
      if (a === lo) {
        forward[e]++
        EF[2 * e] = f
      } else EF[2 * e + 1] = f
    }
  }
  const open = []
  for (let e = 0; e < ne; e++) if (count[e] !== 2 || forward[e] !== 1) open.push(e)

  const fn = new Float64Array(3 * F)
  const farea = new Float64Array(F)
  const cen = new Float64Array(3 * F)
  for (let f = 0; f < F; f++) {
    const a = 3 * ids[3 * f], b = 3 * ids[3 * f + 1], c = 3 * ids[3 * f + 2]
    const ux = V[b] - V[a], uy = V[b + 1] - V[a + 1], uz = V[b + 2] - V[a + 2]
    const wx = V[c] - V[a], wy = V[c + 1] - V[a + 1], wz = V[c + 2] - V[a + 2]
    const nx = uy * wz - uz * wy, ny = uz * wx - ux * wz, nz = ux * wy - uy * wx
    const n = Math.hypot(nx, ny, nz)
    farea[f] = n / 2
    const s = 1 / Math.max(n, 1e-30)
    fn[3 * f] = nx * s
    fn[3 * f + 1] = ny * s
    fn[3 * f + 2] = nz * s
    for (let k = 0; k < 3; k++) cen[3 * f + k] = (V[a + k] + V[b + k] + V[c + k]) / 3
  }
  const elen = new Float64Array(ne)
  let total = 0
  for (let e = 0; e < ne; e++) {
    const a = 3 * E[2 * e], b = 3 * E[2 * e + 1]
    elen[e] = Math.hypot(V[a] - V[b], V[a + 1] - V[b + 1], V[a + 2] - V[b + 2])
    total += elen[e]
  }
  const vstart = new Int32Array(nv + 1)
  for (let e = 0; e < ne; e++) {
    vstart[E[2 * e] + 1]++
    vstart[E[2 * e + 1] + 1]++
  }
  for (let v = 0; v < nv; v++) vstart[v + 1] += vstart[v]
  const fill = vstart.slice(0, nv)
  const vnbr = new Int32Array(2 * ne)
  const vedge = new Int32Array(2 * ne)
  for (let e = 0; e < ne; e++) {
    const a = E[2 * e], b = E[2 * e + 1]
    vnbr[fill[a]] = b
    vedge[fill[a]++] = e
    vnbr[fill[b]] = a
    vedge[fill[b]++] = e
  }
  g = {F, nv, ne, ids, V, live, E: E.subarray(0, 2 * ne), EF: EF.subarray(0, 2 * ne), FE, elen, fn, farea, cen, vstart, vnbr, vedge, meanEdge: ne ? total / ne : 0, open}
  graphs.set(position, g)
  return g
}

// The edge between two vertices, or -1.
export function edgeId(g, a, b) {
  for (let k = g.vstart[a]; k < g.vstart[a + 1]; k++) if (g.vnbr[k] === b) return g.vedge[k]
  return -1
}

// The face holding half-edge a -> b (on the left walking a to b), or -1.
export function leftFace(g, a, b) {
  const e = edgeId(g, a, b)
  if (e < 0) return -1
  return a < b ? g.EF[2 * e] : g.EF[2 * e + 1]
}

// The vertex of face f nearest a point on it.
export function nearestCorner(g, f, p) {
  let best = g.ids[3 * f], bd = Infinity
  for (let k = 0; k < 3; k++) {
    const v = g.ids[3 * f + k]
    const d = (g.V[3 * v] - p[0]) ** 2 + (g.V[3 * v + 1] - p[1]) ** 2 + (g.V[3 * v + 2] - p[2]) ** 2
    if (d < bd) {
      bd = d
      best = v
    }
  }
  return best
}

export const vertex = (g, v) => [g.V[3 * v], g.V[3 * v + 1], g.V[3 * v + 2]]

// ---- valley strength ---------------------------------------------------------------------

// Valley strength per edge in [0, 1] (seams.Surface._valley), cached on the graph: the signed
// dihedral (positive in a valley), averaged onto vertices by edge length, diffused over a
// VALLEY_RADIUS geodesic radius, divided by its 97th percentile and clipped.
export function valley(g) {
  if (g.valley) return g.valley
  const {E, EF, fn, cen, farea, elen, nv, ne} = g
  const acc = new Float64Array(nv)
  const cnt = new Float64Array(nv)
  for (let e = 0; e < ne; e++) {
    const f0 = EF[2 * e], f1 = EF[2 * e + 1]
    let signed = 0
    if (f0 >= 0 && f1 >= 0 && farea[f0] >= 1e-12 && farea[f1] >= 1e-12) {
      const cos = Math.min(1, Math.max(-1, fn[3 * f0] * fn[3 * f1] + fn[3 * f0 + 1] * fn[3 * f1 + 1] + fn[3 * f0 + 2] * fn[3 * f1 + 2]))
      const rise = (cen[3 * f1] - cen[3 * f0]) * fn[3 * f0] + (cen[3 * f1 + 1] - cen[3 * f0 + 1]) * fn[3 * f0 + 1] + (cen[3 * f1 + 2] - cen[3 * f0 + 2]) * fn[3 * f0 + 2]
      signed = Math.acos(cos) * Math.sign(rise)
    }
    const w = elen[e]
    for (const v of [E[2 * e], E[2 * e + 1]]) {
      acc[v] += signed * w
      cnt[v] += w
    }
  }
  const x = new Float64Array(nv)
  for (let v = 0; v < nv; v++) x[v] = acc[v] / Math.max(cnt[v], 1e-12)
  const vs = diffuse(g, x, VALLEY_RADIUS)
  const es = new Float64Array(ne)
  const mag = new Float64Array(ne)
  for (let e = 0; e < ne; e++) {
    es[e] = 0.5 * (vs[E[2 * e]] + vs[E[2 * e + 1]])
    mag[e] = Math.abs(es[e])
  }
  const scale = percentile(mag, VALLEY_PERCENTILE) + 1e-12
  const out = new Float32Array(ne)
  for (let e = 0; e < ne; e++) out[e] = Math.min(1, Math.max(0, es[e] / scale))
  g.valley = out
  return out
}

// Heat diffusion of a vertex field to an RMS spread of `radius` mm: two implicit steps of a
// length-weighted Laplacian (seams._diffuse), each solved by Jacobi-preconditioned CG.
function diffuse(g, x0, radius) {
  const {elen, nv, ne, vstart, vnbr, vedge} = g
  const floor = 0.1 * g.meanEdge
  const w = new Float64Array(ne)
  for (let e = 0; e < ne; e++) w[e] = 1 / Math.max(elen[e], floor) ** 2
  const t = (radius * radius) / 8
  const diag = new Float64Array(nv)
  const quarter = new Float64Array(nv)
  for (let v = 0; v < nv; v++) {
    let sum = 0
    for (let k = vstart[v]; k < vstart[v + 1]; k++) sum += w[vedge[k]]
    quarter[v] = (vstart[v + 1] - vstart[v]) / 4
    diag[v] = quarter[v] + t * sum
  }
  const apply = (p, out) => {
    for (let v = 0; v < nv; v++) {
      let s = diag[v] * p[v]
      for (let k = vstart[v]; k < vstart[v + 1]; k++) s -= t * w[vedge[k]] * p[vnbr[k]]
      out[v] = s
    }
  }
  let x = Float64Array.from(x0)
  const r = new Float64Array(nv), z = new Float64Array(nv), p = new Float64Array(nv), q = new Float64Array(nv), b = new Float64Array(nv)
  for (let step = 0; step < 2; step++) {
    for (let v = 0; v < nv; v++) b[v] = quarter[v] * x[v]
    apply(x, q)
    let bnorm = 0, rz = 0
    for (let v = 0; v < nv; v++) {
      r[v] = b[v] - q[v]
      z[v] = r[v] / (diag[v] || 1)
      p[v] = z[v]
      rz += r[v] * z[v]
      bnorm += b[v] * b[v]
    }
    const tol = CG_RTOL * Math.sqrt(bnorm)
    for (let it = 0; it < CG_ITERS; it++) {
      let rn = 0
      for (let v = 0; v < nv; v++) rn += r[v] * r[v]
      if (Math.sqrt(rn) <= tol) break
      apply(p, q)
      let pq = 0
      for (let v = 0; v < nv; v++) pq += p[v] * q[v]
      if (!(pq > 0)) break
      const alpha = rz / pq
      let next = 0
      for (let v = 0; v < nv; v++) {
        x[v] += alpha * p[v]
        r[v] -= alpha * q[v]
        z[v] = r[v] / (diag[v] || 1)
        next += r[v] * z[v]
      }
      const beta = next / rz
      rz = next
      for (let v = 0; v < nv; v++) p[v] = z[v] + beta * p[v]
    }
  }
  return x
}

// numpy's default (linear) percentile.
function percentile(values, q) {
  if (!values.length) return 0
  const s = Float64Array.from(values).sort()
  const at = (q / 100) * (s.length - 1)
  const lo = Math.floor(at)
  const hi = Math.min(s.length - 1, lo + 1)
  return s[lo] + (at - lo) * (s[hi] - s[lo])
}

// ---- routes --------------------------------------------------------------------------------

const searches = new WeakMap()

// The cheapest vertex path from a to b, [a, ..., b], or null when b can't be reached. Edges
// cost len * (1 - ROUTE_CREASE v) along valleys (seams.route), or their length with
// `crease: false`. A* with the straight-line distance times the cheapest cost per mm, which
// never overestimates, so it finds what Dijkstra would.
export function route(g, a, b, {crease = true} = {}) {
  if (a === b) return [a]
  const v = crease ? valley(g) : null
  let s = searches.get(g)
  if (!s || s.gen >= 0x7fffffff) {
    s = {gen: 0, stamp: new Int32Array(g.nv), done: new Int32Array(g.nv), dist: new Float64Array(g.nv), pred: new Int32Array(g.nv), heap: new Heap(1024)}
    searches.set(g, s)
  }
  const gen = ++s.gen
  const {stamp, done, dist, pred, heap} = s
  const {V, vstart, vnbr, vedge, elen} = g
  const k = crease ? 1 - ROUTE_CREASE : 1
  const bx = V[3 * b], by = V[3 * b + 1], bz = V[3 * b + 2]
  const h = u => k * Math.hypot(V[3 * u] - bx, V[3 * u + 1] - by, V[3 * u + 2] - bz)
  heap.clear()
  stamp[a] = gen
  dist[a] = 0
  pred[a] = -1
  heap.push(h(a), a)
  while (heap.size) {
    const u = heap.pop()
    if (done[u] === gen) continue
    done[u] = gen
    if (u === b) break
    const du = dist[u]
    for (let j = vstart[u]; j < vstart[u + 1]; j++) {
      const w = vnbr[j]
      if (done[w] === gen) continue
      const e = vedge[j]
      const nd = du + (v ? elen[e] * (1 - ROUTE_CREASE * v[e]) : elen[e]) + 1e-9
      if (stamp[w] === gen && nd >= dist[w]) continue
      stamp[w] = gen
      dist[w] = nd
      pred[w] = u
      heap.push(nd + h(w), w)
    }
  }
  if (done[b] !== gen) return null
  const path = [b]
  while (path[path.length - 1] !== a) path.push(pred[path[path.length - 1]])
  return path.reverse()
}

// There-and-back steps cancelled (a b a -> a); on a closed cycle round its ends too
// (seams._despur).
export function despur(list, closed = false) {
  const out = []
  for (const v of list) {
    if (out.length >= 2 && out[out.length - 2] === v) out.pop()
    else out.push(v)
  }
  let changed = closed
  while (changed && out.length > 2) {
    changed = false
    if (out[0] === out[out.length - 1]) {
      out.pop()
      changed = true
    } else if (out[1] === out[out.length - 1]) {
      out.shift()
      changed = true
    } else if (out[0] === out[out.length - 2]) {
      out.pop()
      out.pop()
      changed = true
    }
  }
  return out
}

// The length of a vertex path, round to its start when closed.
export function pathLength(g, path, closed = false) {
  const {V} = g
  let sum = 0
  const n = path.length
  for (let i = 0; i + 1 < n + (closed ? 1 : 0); i++) {
    const a = 3 * path[i], b = 3 * path[(i + 1) % n]
    sum += Math.hypot(V[a] - V[b], V[a + 1] - V[b + 1], V[a + 2] - V[b + 2])
  }
  return sum
}

// The first vertex a path visits twice, or -1.
export function repeated(path) {
  const seen = new Set()
  for (const v of path) {
    if (seen.has(v)) return v
    seen.add(v)
  }
  return -1
}

// ---- what loops cut apart -------------------------------------------------------------

// Each face's component once the `cut` edges (a Uint8 mask per edge) are removed, with the
// number of components; dead faces get -1.
export function components(g, cut) {
  const {F, live, FE, EF} = g
  const label = new Int32Array(F).fill(-1)
  const stack = new Int32Array(F)
  let n = 0
  for (let s = 0; s < F; s++) {
    if (!live[s] || label[s] >= 0) continue
    let top = 0
    stack[top++] = s
    label[s] = n
    while (top) {
      const f = stack[--top]
      for (let k = 0; k < 3; k++) {
        const e = FE[3 * f + k]
        if (e < 0 || cut[e]) continue
        const o = EF[2 * e] === f ? EF[2 * e + 1] : EF[2 * e]
        if (o < 0 || label[o] >= 0) continue
        label[o] = n
        stack[top++] = o
      }
    }
    n++
  }
  return {label, count: n}
}

// The cut edges of closed vertex cycles, as a mask per edge.
export function cutMask(g, cycles) {
  const cut = new Uint8Array(g.ne)
  for (const c of cycles) {
    for (let i = 0; i < c.length; i++) {
      const e = edgeId(g, c[i], c[(i + 1) % c.length])
      if (e >= 0) cut[e] = 1
    }
  }
  return cut
}

// Two sides of the surface when the loops divide it: {side (Uint8 per face, 1 on one
// side), attached: false}; {attached: true} when they don't; {crossed: true} when the
// pieces can't be told apart by sides (two loops that cross).
export function sides(g, cycles) {
  const cut = cutMask(g, cycles)
  const {label, count} = components(g, cut)
  const {EF} = g
  // Components joined across a cut edge must alternate, like a two-colouring.
  const adj = Array.from({length: count}, () => new Set())
  for (let e = 0; e < g.ne; e++) {
    if (!cut[e]) continue
    const a = label[EF[2 * e]], b = label[EF[2 * e + 1]]
    if (a < 0 || b < 0) continue
    if (a === b) return {attached: true, cut}
    adj[a].add(b)
    adj[b].add(a)
  }
  const color = new Int8Array(count).fill(-1)
  for (let s = 0; s < count; s++) {
    if (color[s] >= 0) continue
    color[s] = 0
    const queue = [s]
    while (queue.length) {
      const c = queue.shift()
      for (const o of adj[c]) {
        if (color[o] < 0) {
          color[o] = 1 - color[c]
          queue.push(o)
        } else if (color[o] === color[c]) return {crossed: true, cut}
      }
    }
  }
  const side = new Uint8Array(g.F)
  for (let f = 0; f < g.F; f++) side[f] = label[f] >= 0 && color[label[f]] === 1 ? 1 : 0
  return {side, attached: false, cut}
}

// Where a loop that doesn't separate still holds on: the faces of the shortest walk from
// its left side to its right that crosses no loop, by centroid distance. Its midpoint face
// is where to show "still attached". Null when nothing joins them.
export function attachedWalk(g, cycles, cut = cutMask(g, cycles)) {
  const {F, FE, EF, cen} = g
  const left = new Uint8Array(F)
  const right = new Uint8Array(F)
  for (const c of cycles) {
    for (let i = 0; i < c.length; i++) {
      const a = c[i], b = c[(i + 1) % c.length]
      const l = leftFace(g, a, b), r = leftFace(g, b, a)
      if (l >= 0) left[l] = 1
      if (r >= 0) right[r] = 1
    }
  }
  const dist = new Float64Array(F).fill(Infinity)
  const pred = new Int32Array(F).fill(-1)
  const heap = new Heap(1024)
  for (let f = 0; f < F; f++) {
    if (left[f] && !right[f]) {
      dist[f] = 0
      heap.push(0, f)
    }
  }
  let end = -1
  while (heap.size) {
    const d = heap.peekKey()
    const f = heap.pop()
    if (d > dist[f]) continue
    if (right[f] && !left[f]) {
      end = f
      break
    }
    for (let k = 0; k < 3; k++) {
      const e = FE[3 * f + k]
      if (e < 0 || cut[e]) continue
      const o = EF[2 * e] === f ? EF[2 * e + 1] : EF[2 * e]
      if (o < 0) continue
      const nd = d + Math.hypot(cen[3 * o] - cen[3 * f], cen[3 * o + 1] - cen[3 * f + 1], cen[3 * o + 2] - cen[3 * f + 2])
      if (nd < dist[o]) {
        dist[o] = nd
        pred[o] = f
        heap.push(nd, o)
      }
    }
  }
  if (end < 0) return null
  const walk = [end]
  while (pred[walk[walk.length - 1]] >= 0) walk.push(pred[walk[walk.length - 1]])
  walk.reverse()
  const half = dist[end] / 2
  let mid = walk[0]
  for (const f of walk) {
    mid = f
    if (dist[f] >= half) break
  }
  return {walk, mid, length: dist[end]}
}

// ---- contours ------------------------------------------------------------------------------

// The level-`level` contour of a field sampled at the centres of an nx x ny grid (row j,
// column i at values[j * nx + i]), by marching squares, chained into polylines. Each point is
// [x, y, key, t]: grid coordinates (in cells from the first centre), then the edge it
// crosses and how far along it, for reading other layers there (contourAt). A polyline that closes
// repeats its first point at the end.
export function contour(values, nx, ny, level) {
  // A crossing on the edge from centre (i, j) to its right (2 * id) or up (2 * id + 1).
  const id = (i, j) => j * nx + i
  const crossing = new Map()
  const at = key => {
    let p = crossing.get(key)
    if (p) return p
    const c = key >> 1, i = c % nx, j = (c - i) / nx
    const a = values[c], b = key & 1 ? values[c + nx] : values[c + 1]
    const t = a === b ? 0.5 : (level - a) / (b - a)
    p = key & 1 ? [i, j + t, key, t] : [i + t, j, key, t]
    crossing.set(key, p)
    return p
  }
  const links = new Map()
  const link = (p, q) => {
    for (const [x, y] of [
      [p, q],
      [q, p],
    ]) {
      const list = links.get(x)
      if (list) list.push(y)
      else links.set(x, [y])
    }
  }
  for (let j = 0; j + 1 < ny; j++) {
    for (let i = 0; i + 1 < nx; i++) {
      const v0 = values[id(i, j)], v1 = values[id(i + 1, j)], v2 = values[id(i + 1, j + 1)], v3 = values[id(i, j + 1)]
      const c = (v0 >= level ? 1 : 0) | (v1 >= level ? 2 : 0) | (v2 >= level ? 4 : 0) | (v3 >= level ? 8 : 0)
      if (c === 0 || c === 15) continue
      const bottom = 2 * id(i, j), right = 2 * id(i + 1, j) + 1, top = 2 * id(i, j + 1), leftE = 2 * id(i, j) + 1
      switch (c) {
        case 1:
        case 14:
          link(leftE, bottom)
          break
        case 2:
        case 13:
          link(bottom, right)
          break
        case 3:
        case 12:
          link(leftE, right)
          break
        case 4:
        case 11:
          link(right, top)
          break
        case 6:
        case 9:
          link(bottom, top)
          break
        case 7:
        case 8:
          link(leftE, top)
          break
        case 5:
        case 10: {
          // A saddle: the centre's average decides which corners join.
          const inside = (v0 + v1 + v2 + v3) / 4 >= level
          if ((c === 5) === inside) {
            link(leftE, top)
            link(bottom, right)
          } else {
            link(leftE, bottom)
            link(right, top)
          }
        }
      }
    }
  }
  const used = new Set()
  const lines = []
  const walk = start => {
    const line = [at(start)]
    used.add(start)
    let prev = -1
    let cur = start
    for (;;) {
      const list = links.get(cur) || []
      const next = list.find(k => k !== prev && !used.has(k))
      if (next === undefined) {
        if (line.length > 2 && list.includes(start) && prev !== start) line.push(at(start))
        break
      }
      line.push(at(next))
      used.add(next)
      prev = cur
      cur = next
    }
    return line
  }
  // Open lines start at their ends (an edge with one link), then the closed ones.
  for (const [k, list] of links) if (list.length === 1 && !used.has(k)) lines.push(walk(k))
  for (const k of links.keys()) if (!used.has(k)) lines.push(walk(k))
  return lines
}

// A layer's value at a contour point: linear along the edge the point crosses.
export function contourAt(layer, nx, p) {
  const c = p[2] >> 1
  const a = layer[c], b = p[2] & 1 ? layer[c + nx] : layer[c + 1]
  return a + (b - a) * p[3]
}

// The SHA-256 of what a URL serves (the browser's cached copy), hex, or null where the page
// can't hash (crypto.subtle needs a secure context).
export async function digest(url) {
  try {
    if (!url || !window.crypto?.subtle) return null
    const res = await fetch(url, {cache: "force-cache"})
    if (!res.ok) return null
    const hash = await crypto.subtle.digest("SHA-256", await res.arrayBuffer())
    return [...new Uint8Array(hash)].map(b => b.toString(16).padStart(2, "0")).join("")
  } catch {
    return null
  }
}

// ---- a growable binary min-heap of (key, value) ------------------------------------------

export class Heap {
  constructor(cap = 1024) {
    this.keys = new Float64Array(cap)
    this.vals = new Int32Array(cap)
    this.size = 0
  }

  clear() {
    this.size = 0
  }

  push(key, val) {
    if (this.size === this.keys.length) {
      const keys = new Float64Array(this.size * 2)
      const vals = new Int32Array(this.size * 2)
      keys.set(this.keys)
      vals.set(this.vals)
      this.keys = keys
      this.vals = vals
    }
    const {keys, vals} = this
    let i = this.size++
    while (i > 0) {
      const p = (i - 1) >> 1
      if (keys[p] <= key) break
      keys[i] = keys[p]
      vals[i] = vals[p]
      i = p
    }
    keys[i] = key
    vals[i] = val
  }

  peekKey() {
    return this.keys[0]
  }

  pop() {
    const {keys, vals} = this
    const top = vals[0]
    const n = --this.size
    if (n > 0) {
      const key = keys[n], val = vals[n]
      let i = 0
      for (;;) {
        const l = 2 * i + 1
        if (l >= n) break
        const r = l + 1
        const c = r < n && keys[r] < keys[l] ? r : l
        if (keys[c] >= key) break
        keys[i] = keys[c]
        vals[i] = vals[c]
        i = c
      }
      keys[i] = key
      vals[i] = val
    }
    return top
  }
}
