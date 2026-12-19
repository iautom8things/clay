defmodule Clay.Storage.LocalTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  alias Clay.Storage.Local
  @moduletag :tmp_dir

  test "local objects support metadata, conditional copy and idempotent deletion", %{
    tmp_dir: directory
  } do
    config = %{root: Path.join(directory, "objects")}
    assert :ok = Local.put(config, "staging/source", "first")
    assert {:ok, %{size: 5} = metadata} = Local.head(config, "staging/source")
    assert :ok = Local.copy(config, "staging/source", "checkpoints/destination", metadata)
    assert {:ok, "first"} = Local.get(config, "checkpoints/destination")
    assert :ok = Local.put(config, "staging/source", "replacement")

    assert {:error, :object_changed} =
             Local.copy(config, "staging/source", "checkpoints/destination", metadata)

    assert :ok = Local.delete(config, "checkpoints/destination")
    assert :ok = Local.delete(config, "checkpoints/destination")
  end

  test "unsafe keys and linked object directories are refused", %{tmp_dir: directory} do
    root = Path.join(directory, "objects")
    File.mkdir_p!(root)
    config = %{root: root}

    for key <- ["../escape", "/absolute", "staging//empty", "staging/./dot"] do
      assert {:error, :invalid_key} = Local.put(config, key, "data")
    end

    outside = Path.join(directory, "outside")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(root, "staging"))
    assert {:error, :invalid_key} = Local.put(config, "staging/object", "data")
    refute File.exists?(Path.join(outside, "object"))
  end

  test "conditional creation leaves existing bytes intact", %{tmp_dir: directory} do
    config = %{root: directory}
    assert :ok = Local.put_new(config, "downloads/snapshot", "original")
    assert {:error, :already_exists} = Local.put_new(config, "downloads/snapshot", "replacement")
    assert {:ok, "original"} = Local.get(config, "downloads/snapshot")
  end
end
