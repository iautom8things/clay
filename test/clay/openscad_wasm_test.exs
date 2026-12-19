defmodule Clay.OpenscadWasmTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.OpenscadWasm

  @moduletag :tmp_dir

  defp zip(files) do
    entries = for {name, data} <- files, do: {String.to_charlist(name), data}
    {:ok, {_, zip}} = :zip.create(~c"build.zip", entries, [:memory])
    zip
  end

  defp sha(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  test "installs the build when its checksum matches", %{tmp_dir: dir} do
    zip = zip(%{"openscad.js" => "export default 1", "openscad.wasm" => <<0, 97, 115, 109>>})

    assert :ok = OpenscadWasm.install(zip, dir, sha(zip))
    assert File.read!(Path.join(dir, "openscad.js")) == "export default 1"
    assert File.read!(Path.join(dir, "openscad.wasm")) == <<0, 97, 115, 109>>
    assert OpenscadWasm.installed?(dir)
  end

  test "writes nothing when the checksum is wrong", %{tmp_dir: dir} do
    zip = zip(%{"openscad.js" => "x", "openscad.wasm" => "y"})

    assert {:error, "checksum " <> _} = OpenscadWasm.install(zip, dir)
    assert File.ls!(dir) == []
    refute OpenscadWasm.installed?(dir)
  end

  test "refuses a zip without both files", %{tmp_dir: dir} do
    zip = zip(%{"openscad.js" => "x"})

    assert {:error, "the zip lacks " <> _} = OpenscadWasm.install(zip, dir, sha(zip))
    assert File.ls!(dir) == []
  end

  test "fetch installs only what the pinned checksum allows", %{tmp_dir: dir} do
    Req.Test.stub(:openscad_wasm, fn conn ->
      assert conn.request_path =~ "OpenSCAD-#{OpenscadWasm.version()}-WebAssembly-web.zip"
      Plug.Conn.send_resp(conn, 200, zip(%{"openscad.js" => "x", "openscad.wasm" => "y"}))
    end)

    assert {:error, "checksum " <> _} =
             OpenscadWasm.fetch(dir, plug: {Req.Test, :openscad_wasm})

    Req.Test.stub(:openscad_wasm, &Plug.Conn.send_resp(&1, 404, ""))
    assert {:error, msg} = OpenscadWasm.fetch(dir, plug: {Req.Test, :openscad_wasm})
    assert msg =~ "answered 404"
  end
end
