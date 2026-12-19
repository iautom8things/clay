defmodule Clay.Gateway.ShapesTest do
  # shared: application config gateway_shapes_file is global
  use Clay.TestCase, async: false
  @moduletag area: :runner
  alias Clay.Gateway.Shapes

  test "registry retains old digests and refuses missing or corrupt registrations" do
    path = Path.join(System.tmp_dir!(), "clay-shapes-#{System.unique_integer([:positive])}.json")
    previous = Application.get_env(:clay, :gateway_shapes_file)
    Application.put_env(:clay, :gateway_shapes_file, path)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:clay, :gateway_shapes_file, previous),
        else: Application.delete_env(:clay, :gateway_shapes_file)

      File.rm(path)
    end)

    first = "sha256:" <> String.duplicate("a", 64)
    second = "sha256:" <> String.duplicate("b", 64)
    prefix = "Clay instructions"

    shape = %{
      "image_digest" => first,
      "instruction_prefix" => prefix,
      "instruction_sha256" =>
        "sha256:" <> Base.encode16(:crypto.hash(:sha256, prefix), case: :lower),
      "tools_sha256" => first,
      "codex_version" => "fixture"
    }

    File.write!(
      path,
      Jason.encode!(%{first => shape, second => %{shape | "image_digest" => second}})
    )

    assert {:ok, ^shape} = Clay.Gateway.Shapes.fetch(first)
    assert {:ok, _} = Clay.Gateway.Shapes.fetch(second)
    assert {:error, :unregistered_shape} = Clay.Gateway.Shapes.fetch("latest")
    File.write!(path, Jason.encode!(%{first => %{shape | "instruction_prefix" => "changed"}}))
    assert {:error, :unregistered_shape} = Clay.Gateway.Shapes.fetch(first)
    File.write!(path, "invalid JSON")
    assert {:error, :unregistered_shape} = Clay.Gateway.Shapes.fetch(first)

    # A worker shape may register Codex's compaction prefix, if it is a hash.
    native = %{
      "request_format" => "codex_input",
      "image_digest" => first,
      "codex_version" => "0.160.0",
      "input_prefix_sha256" => first,
      "tools_sha256" => second
    }

    for {compaction, result} <- [{nil, :ok}, {second, :ok}, {"invalid", :error}] do
      native =
        if compaction,
          do: Map.put(native, "compaction_input_prefix_sha256", compaction),
          else: native

      File.write!(path, Jason.encode!(%{first => native}))
      assert elem(Clay.Gateway.Shapes.fetch(first), 0) == result
    end
  end

  # A worker shape registers these hashes of the capture's prefixes, so a change
  # to the capture must update them here.
  test "the worker capture's prefixes hash to the pinned shape values" do
    [tools | messages] =
      prefix =
      "test/fixtures/gateway/codex-worker-0.160.0.json"
      |> File.read!()
      |> Jason.decode!()
      |> get_in(["request", "input"])
      |> Enum.take(3)

    assert Shapes.input_hash(prefix) ==
             "sha256:57f437af30c5fdbeead1aca2685161e848b3cbf8aaf26ec71c2d5c8ff1a4f672"

    assert Shapes.input_hash([Map.put(tools, "tools", []) | messages]) ==
             "sha256:e7073b3485a75e8b5487f4014e71654a26805581e6584eb40ca105859c107840"

    assert Shapes.hash(tools["tools"]) ==
             "sha256:575ff4ca4780e853d02d15fbac4c94fa2d0fcaaa0f160142a05beecad48f262d"
  end
end
