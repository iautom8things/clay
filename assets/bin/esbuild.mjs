#!/usr/bin/env node
import {spawn} from "node:child_process"
import {createHash} from "node:crypto"
import {mkdtemp, readFile, rm, writeFile} from "node:fs/promises"
import {tmpdir} from "node:os"
import {join, resolve} from "node:path"
import {createRequire} from "node:module"
import {minify} from "terser"

const require = createRequire(import.meta.url)
const args = process.argv.slice(2)
const optimize = args.includes("--minify") && !args.some(arg => arg.startsWith("--sourcemap"))
let temporary, meta

try {
  if (optimize) {
    meta = args.find(arg => arg.startsWith("--metafile="))?.slice("--metafile=".length)
    if (!meta) {
      temporary = await mkdtemp(join(tmpdir(), "clay-js-"))
      meta = join(temporary, "meta.json")
      args.push(`--metafile=${meta}`)
    }
    // Include the optimizer and its pinned versions in esbuild's cache identity.
    const identity = createHash("sha256")
      .update(await readFile(new URL(import.meta.url)))
      .update(await readFile(new URL("../package-lock.json", import.meta.url)))
      .digest("hex")
    args.push(`--banner:js=/* clay build ${identity} */`)
  }

  const child = spawn(require.resolve("esbuild/bin/esbuild"), args, {stdio: "inherit"})
  for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => child.kill(signal))
  const code = await new Promise((done, reject) => {
    child.once("error", reject)
    child.once("exit", code => done(code ?? 1))
  })
  process.exitCode = code

  if (code === 0 && optimize) {
    const metadata = JSON.parse(await readFile(meta, "utf8"))
    for (const [file, info] of Object.entries(metadata.outputs)) {
      if (!file.endsWith(".js")) continue
      const output = await minify(await readFile(resolve(file), "utf8"), {
        module: args.includes("--format=esm"),
        compress: {passes: 2, pure_getters: false},
        format: {comments: /@license|@preserve|^!/},
      })
      await writeFile(file, output.code)
      info.bytes = Buffer.byteLength(output.code)
    }
    await writeFile(meta, JSON.stringify(metadata))
  }
} finally {
  if (temporary) await rm(temporary, {recursive: true, force: true})
}
