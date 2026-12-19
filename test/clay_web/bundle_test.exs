defmodule ClayWeb.BundleTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui

  @tag :integration
  @tag :tmp_dir
  @tag spec: "clay.perf_budgets.bundle"
  test "the built ESM shell excludes the viewer and complete Studio imports fit gzip budgets", %{
    tmp_dir: tmp
  } do
    unless File.exists?(Esbuild.bin_path()), do: Esbuild.install()
    config = Esbuild.config_for!(:clay)
    args = config[:args] ++ ["--minify", "--outdir=#{tmp}", "--metafile=#{tmp}/meta.json"]

    assert {output, 0} =
             System.cmd(Esbuild.bin_path(), args,
               cd: config[:cd],
               env:
                 Enum.map(config[:env], fn {key, value} ->
                   {key, if(is_list(value), do: Enum.join(value, ":"), else: value)}
                 end),
               stderr_to_stdout: true
             )

    assert output != ""
    meta = tmp |> Path.join("meta.json") |> File.read!() |> Jason.decode!()
    outputs = meta["outputs"]

    {_shell, shell_info} =
      Enum.find(outputs, fn {_, info} -> info["entryPoint"] == "js/app.js" end)

    assert shell_info["imports"] |> Enum.any?(&(&1["kind"] == "dynamic-import"))

    refute Enum.any?(shell_info["inputs"], fn {name, _} ->
             String.contains?(name, ["three/", "js/viewer/"])
           end)

    gzip_total = fn files ->
      Enum.reduce(files, 0, fn {file, _}, total ->
        total + byte_size(:zlib.gzip(File.read!(Path.expand(file, config[:cd]))))
      end)
    end

    viewer? = fn {_, info} -> info["entryPoint"] == "js/viewer/index.js" end

    studio =
      Enum.filter(outputs, fn {_, info} = output ->
        viewer?.(output) or is_nil(info["entryPoint"])
      end)

    shell_files = Enum.reject(outputs, viewer?)
    assert Enum.any?(studio, viewer?)

    refute Enum.any?(shell_files, fn {_, info} ->
             Enum.any?(info["inputs"], fn {name, _} ->
               String.contains?(name, ["three/", "js/viewer/"])
             end)
           end)

    assert gzip_total.(shell_files) <= 120_000
    # Time budgets gate the viewer; Studio bytes only warn (clay.decision.time_gates_studio).
    if (studio_gzip = gzip_total.(studio)) > 300_000 do
      IO.warn("Studio chunk is #{studio_gzip} bytes gzip, over the 300 KB warning line")
    end

    {viewer_file, _} = Enum.find(outputs, viewer?)

    # The same emitted Studio entry must run without a window in a mesh worker.
    worker_probe = """
    import assert from "node:assert/strict"
    import {Worker} from "node:worker_threads"
    import {once} from "node:events"
    import {pathToFileURL} from "node:url"
    const entry = pathToFileURL(process.argv[1]).href
    const source = `
      import {parentPort} from "node:worker_threads"
      globalThis.WorkerGlobalScope = class {static [Symbol.hasInstance]() {return true}}
      globalThis.postMessage = (data, transfer) => parentPort.postMessage(data, transfer)
      parentPort.on("message", data => globalThis.onmessage({data}))
      await import(${JSON.stringify(entry)})
      parentPort.postMessage({type: "ready"})
    `
    const worker = new Worker(new URL(`data:text/javascript,${encodeURIComponent(source)}`))
    const next = async type => {
      const [data] = await once(worker, "message")
      assert.equal(data.type, type, data.message)
      return data
    }
    try {
      await next("ready")
      const source = new TextEncoder().encode("solid t\\nfacet normal 0 0 1\\nouter loop\\nvertex 0 0 0\\nvertex 1 0 0\\nvertex 0 1 0\\nendloop\\nendfacet\\nendsolid t").buffer
      worker.postMessage({type: "source", source}, [source])
      assert.equal(source.byteLength, 0)
      const {bytes} = await next("source")
      const {key, source: verified} = await next("hash")
      assert.match(key, /^stl-facets-2:[a-f0-9]{64}$/)
      assert.equal(verified.byteLength, bytes)
      worker.postMessage({type: "prepare", key, source: verified}, [verified])
      assert.equal(verified.byteLength, 0)
      const {prepared} = await next("mesh")
      assert.equal(prepared.tree.F, 1)
      assert.equal(prepared.attributes.smoothNormal.normalized, true)
      assert.deepEqual(Array.from(prepared.attributes.smoothNormal.array), [0, 0, 127, 0, 0, 127, 0, 0, 127])
      const position = prepared.attributes.position.array
      worker.postMessage({type: "graph", position}, [position.buffer])
      assert.equal((await next("graph")).prepared.F, 1)
    } finally {await worker.terminate()}
    """

    assert {_, 0} =
             System.cmd(
               "node",
               [
                 "--input-type=module",
                 "-e",
                 worker_probe,
                 Path.expand(viewer_file, config[:cd])
               ],
               stderr_to_stdout: true
             )
  end
end
