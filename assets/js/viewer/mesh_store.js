import {hydrateMesh, disposeMesh, byteLength} from "./mesh_prepare.js"
import {createMeshWorker} from "./mesh_worker.js"

const aborted = () => new DOMException("Mesh preparation cancelled", "AbortError")

// One lease per feed URL. Content identity replaces URL identity only after the
// worker hashes authenticated bytes. No manifest hash can alias unverified data.
export class MeshStore {
  constructor({worker = async () => createMeshWorker(), concurrency = 2, lruBytes = 0, idleWorkerMs = 0} = {}) {
    this.worker = worker
    this.concurrency = concurrency
    this.lruBytes = lruBytes
    this.idleWorkerMs = idleWorkerMs
    this.urls = new Map()
    this.content = new Map()
    this.lru = new Map()
    this.lruUrls = new Map()
    this.lruTotal = 0
    this.identities = new Map()
    this.observers = new Set()
    this.queue = []
    this.idle = []
    this.idleTimers = new Map()
    this.running = new Set()
    this.graphs = new Set()
    this.parses = 0
    this.sourceBytes = 0
  }

  acquire(url, {source} = {}) {
    let task = this.urls.get(url)
    if (!task) {
      task = {url, refs: 0, bytes: 0}
      // Re-acquiring a version-stamped URL already verified in this session's LRU
      // promotes it immediately without re-fetching or re-parsing.
      const cachedKey = !source && this.lruBytes > 0 ? this.lruUrls.get(url) : null
      const cached = cachedKey ? this.takeFromLru(cachedKey) : null
      if (cached) {
        cached.users.add(task)
        this.content.set(cached.key, cached)
        task.entry = cached
        task.promise = Promise.resolve(cached.resource)
        this.urls.set(url, task)
        this.changed()
      } else {
        if (source) {
          task.source = Promise.resolve(source).then(buffer => {
            if (task.cancelled) return null
            task.bytes = buffer?.byteLength || 0
            this.sourceBytes += task.bytes
            this.changed()
            return buffer
          })
          task.source.catch(() => {})
        }
        task.promise = new Promise((resolve, reject) => Object.assign(task, {resolve, reject}))
        // A cancelled lease can be released before its caller awaits it.
        task.promise.catch(() => {})
        this.urls.set(url, task)
        this.queue.push(task)
        this.pump()
      }
    }
    task.refs++
    let released = false
    return {promise: task.promise, release: () => {
      if (released) return
      released = true
      if (--task.refs) return
      if (this.urls.get(url) === task) this.urls.delete(url)
      task.cancelled = true
      task.reject?.(aborted())
      const entry = task.entry
      if (entry) {
        entry.users.delete(task)
        if (!entry.users.size) {
          if (this.content.get(entry.key) === entry) this.content.delete(entry.key)
          entry.graphCancel?.()
          if (entry.resource && this.retainInLru(entry, url)) {
            this.changed()
          } else if (entry.resource) {
            disposeMesh(entry.resource)
          }
          if (entry.owner) this.stop(entry.owner)
        }
      } else this.stop(task)
      this.pump()
    }}
  }

  retainInLru(entry, url) {
    const bytes = entry.resource?.cpuBytes || 0
    if (this.lruBytes <= 0 || bytes > this.lruBytes) return false
    const record = {key: entry.key, resource: entry.resource, bytes, urls: new Set()}
    if (this.isVersionedUrl(url)) {
      record.urls.add(url)
      this.lruUrls.set(url, entry.key)
    }
    this.lru.delete(entry.key)
    this.lru.set(entry.key, record)
    this.lruTotal += bytes
    while (this.lruTotal > this.lruBytes && this.lru.size > 0) {
      const oldestKey = this.lru.keys().next().value
      this.evictLru(oldestKey)
    }
    return true
  }

  takeFromLru(key) {
    const record = this.lru.get(key)
    if (!record) return null
    this.lru.delete(key)
    this.lruTotal -= record.bytes
    for (const u of record.urls) if (this.lruUrls.get(u) === key) this.lruUrls.delete(u)
    return {key: record.key, resource: record.resource, users: new Set(), owner: null}
  }

  evictLru(key) {
    const record = this.lru.get(key)
    if (!record) return
    this.lru.delete(key)
    this.lruTotal -= record.bytes
    for (const u of record.urls) if (this.lruUrls.get(u) === key) this.lruUrls.delete(u)
    disposeMesh(record.resource)
  }

  isVersionedUrl(url) {
    try {
      const u = new URL(url, globalThis.location?.href || "http://localhost/")
      return u.searchParams.has("v")
    } catch { return false }
  }

  clearCache() {
    for (const key of [...this.lru.keys()]) this.evictLru(key)
    this.disposeIdle()
    this.changed()
  }

  disposeIdle() {
    for (const [worker, timer] of this.idleTimers) {
      clearTimeout(timer)
      this.idleTimers.delete(worker)
    }
    while (this.idle.length) this.idle.pop().terminate()
  }

  takeIdleWorker() {
    const worker = this.idle.pop()
    if (!worker) return null
    const timer = this.idleTimers.get(worker)
    if (timer != null) {
      clearTimeout(timer)
      this.idleTimers.delete(worker)
    }
    return worker
  }

  parkIdleWorker(worker) {
    worker.onmessage = null
    worker.onerror = null
    this.idle.push(worker)
    if (this.idleWorkerMs > 0) {
      const timer = setTimeout(() => {
        this.idleTimers.delete(worker)
        const idx = this.idle.indexOf(worker)
        if (idx >= 0) {
          this.idle.splice(idx, 1)
          worker.terminate()
        }
      }, this.idleWorkerMs)
      timer.unref?.()
      this.idleTimers.set(worker, timer)
    }
  }

  pump() {
    while (this.running.size < this.concurrency && this.queue.length) {
      const task = this.queue.shift()
      if (task.cancelled) continue
      this.running.add(task)
      this.start(task)
    }
  }

  async start(task) {
    try {
      const worker = this.takeIdleWorker() || await this.worker()
      if (task.cancelled) { worker.terminate(); return }
      task.worker = worker
      worker.onmessage = ({data}) => {
        if (task.cancelled && !task.entry?.users.size) return
        try {
          if (data.type === "error") return this.fail(task, new Error(data.message))
          if (data.type === "source") {
            this.sourceBytes += data.bytes - task.bytes
            task.bytes = data.bytes
            this.changed()
          } else if (data.type === "hash") {
            this.identities.delete(task.url)
            this.identities.set(task.url, data.key)
            if (this.identities.size > 256) this.identities.delete(this.identities.keys().next().value)
            const existing = this.content.get(data.key) || this.takeFromLru(data.key)
            if (existing) {
              this.content.set(existing.key, existing)
              task.entry = existing
              existing.users.add(task)
              if (existing.resource) task.resolve(existing.resource)
              this.finish(task)
            } else {
              const entry = {key: data.key, users: new Set([task]), owner: task}
              this.content.set(data.key, entry)
              task.entry = entry
              this.parses++
              worker.postMessage({type: "prepare", key: data.key, source: data.source}, [data.source])
            }
          } else if (data.type === "mesh") {
            const entry = task.entry
            entry.resource = hydrateMesh(data.prepared, entry.key)
            entry.resource.prepared.loadGraph = () => this.loadGraph(entry)
            this.changed()
            for (const user of entry.users) user.resolve(entry.resource)
            this.finish(task)
          }
        } catch (error) { this.fail(task, error) }
      }
      worker.onerror = event => this.fail(task, new Error(event.message || "Mesh worker failed"))
      const source = await task.source
      task.source = null
      if (task.cancelled) return
      if (source) worker.postMessage({type: "source", source}, [source])
      else worker.postMessage({type: "fetch", url: task.url})
    } catch (error) { this.fail(task, error) }
  }

  finish(task) {
    this.stop(task, true)
    this.pump()
  }

  stop(task, reuse = false) {
    const wantQueue = this.queue.some(t => !t.cancelled)
    if (reuse && task.worker && (wantQueue || (this.idleWorkerMs > 0 && this.idle.length < this.concurrency))) {
      if (wantQueue) {
        task.worker.onmessage = null
        task.worker.onerror = null
        this.idle.push(task.worker)
      } else {
        this.parkIdleWorker(task.worker)
      }
    } else task.worker?.terminate()
    task.worker = null
    task.source = null
    this.sourceBytes -= task.bytes
    task.bytes = 0
    this.running.delete(task)
  }

  loadGraph(entry) {
    if (entry.graphPromise) return entry.graphPromise
    let worker, rejectGraph, done = false
    const position = entry.resource.prepared.position.slice()
    const copyBytes = position.byteLength
    this.graphs.add(entry)
    this.sourceBytes += position.byteLength
    this.changed()
    const finish = () => {
      if (done) return
      done = true
      this.sourceBytes -= copyBytes
      this.graphs.delete(entry)
      worker?.terminate()
      entry.graphCancel = null
    }
    entry.graphCancel = () => { finish(); rejectGraph(aborted()) }
    entry.graphPromise = new Promise((resolve, reject) => {
      rejectGraph = reject
      this.worker().then(w => {
        worker = w
        if (done) return worker.terminate()
        worker.onerror = event => { finish(); reject(new Error(event.message || "Graph worker failed")) }
        worker.onmessage = ({data}) => {
          if (done) return
          finish()
          if (data.type === "error") return reject(new Error(data.message))
          entry.resource.prepared.g = data.prepared
          entry.resource.cpuBytes += byteLength(data.prepared)
          this.changed()
          resolve(data.prepared)
        }
        worker.postMessage({type: "graph", position}, [position.buffer])
      }, error => { finish(); reject(error) })
    })
    return entry.graphPromise
  }

  fail(task, error) {
    const users = task.entry?.users || [task]
    if (task.entry && this.content.get(task.entry.key) === task.entry) this.content.delete(task.entry.key)
    for (const user of users) {
      if (this.urls.get(user.url) === user) this.urls.delete(user.url)
      user.reject(error)
    }
    this.stop(task)
    this.pump()
  }

  changed() { for (const observer of this.observers) observer() }

  get stats() {
    return {resources: this.content.size, leases: [...this.urls.values()].reduce((n, t) => n + t.refs, 0), workers: this.running.size + this.graphs.size,
      parses: this.parses, cpuBytes: this.sourceBytes + byteLength([...this.content.values()].map(e => e.resource)), sourceBytes: this.sourceBytes}
  }
}

export const meshStore = new MeshStore({lruBytes: 32 * 1024 * 1024, idleWorkerMs: 30_000})
