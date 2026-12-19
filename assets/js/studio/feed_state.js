// Tab-local recovery is a request. The server validates its identity before use.
const KEY = "clay:area-hold"
export function readFeedState(storage) {
  try { return JSON.parse((storage ?? globalThis.sessionStorage).getItem(KEY)) } catch { return null }
}
export function saveFeedState(state, pose, storage) {
  try {
    storage ??= globalThis.sessionStorage
    if (!state.turn_id || !state.running) return storage.removeItem(KEY)
    storage.setItem(KEY, JSON.stringify({project: state.project_id, turn: state.turn_id,
      area: state.feed_id, held: state.held, pose}))
  } catch { /* Camera ownership does not depend on storage availability. */ }
}
export function recoveredPose(saved, state) {
  const pose = saved?.pose
  if (saved?.project !== state.project_id || saved?.turn !== state.turn_id || saved?.area !== state.feed_id || !state.running) return null
  if (!pose || ![pose.position, pose.target].every(v => Array.isArray(v) && v.length === 3 && v.every(Number.isFinite)) || !Number.isFinite(pose.zoom) || pose.zoom < 1 || pose.zoom > 250) return null
  return pose
}
