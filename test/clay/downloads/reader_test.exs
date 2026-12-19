defmodule Clay.Downloads.ReaderTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  alias Clay.Downloads.Reader
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    File.write!(Path.join(tmp, "model.stl"), "MODEL-DATA")
    {:ok, path} = Clay.SafePath.resolve(tmp, "model.stl")
    %{path: path, stat: File.stat!(path)}
  end

  test "reads the matching regular descriptor", %{path: path, stat: stat} do
    assert {:ok, "MODEL-DATA"} = Reader.read(path, stat)
  end

  test "does not follow a swapped file even when the target is the admitted inode", %{
    path: path,
    stat: stat
  } do
    File.rename!(path, path <> "-moved")
    File.ln_s!(path <> "-moved", path)
    assert {:error, :invalid_file} = Reader.read(path, stat)
  end

  test "does not follow a swapped ancestor even when the target is the admitted inode", %{
    path: path,
    stat: stat
  } do
    directory = Path.dirname(path)
    File.rename!(directory, directory <> "-moved")
    File.ln_s!(directory <> "-moved", directory)

    try do
      assert {:error, :invalid_file} = Reader.read(path, stat)
    after
      File.rm!(directory)
      File.rename!(directory <> "-moved", directory)
    end
  end

  test "rejects replaced identities, hard links and growth after admission", %{
    path: path,
    stat: stat
  } do
    File.rename!(path, path <> "-old")
    File.write!(path, "OTHER-DATA")
    assert {:error, :invalid_file} = Reader.read(path, stat)

    File.rm!(path)
    File.rename!(path <> "-old", path)
    File.ln!(path, path <> "-link")
    assert {:error, :invalid_file} = Reader.read(path, stat)
    File.rm!(path <> "-link")
    File.write!(path, "GROWN-MODEL-DATA")
    assert {:error, :invalid_file} = Reader.read(path, stat)
  end
end
