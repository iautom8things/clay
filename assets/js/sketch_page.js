// Loaded only by /dev/sketch. The viewer and runner stay outside the shell.
window.claySketchHook = async () => {
  const [{Viewer}, {sketch}] = await Promise.all([
    import("./viewer/viewer.js"), import("./sketch.js"),
  ])
  return sketch(Viewer)
}
