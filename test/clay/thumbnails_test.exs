defmodule Clay.ThumbnailsTest do
  use Clay.TestCase, async: true
  @moduletag area: :print

  alias Clay.{Project, Thumbnails}

  setup do
    dir = Path.join(System.tmp_dir!(), "clay-thumbs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{project: %Project{slug: "thumbs", dir: dir}}
  end

  test "a card is stale until drawn, and again once a file it shows changes", %{project: p} do
    refute Thumbnails.stale?(p), "nothing to draw"

    File.write!(Path.join(p.dir, "box.scad"), "cube(10);")
    assert Thumbnails.stale?(p), "no card yet"

    File.write!(Thumbnails.path(p), "png")
    File.touch!(Path.join(p.dir, "box.scad"), System.os_time(:second) - 10)
    refute Thumbnails.stale?(p)

    File.touch!(Path.join(p.dir, "box.scad"), System.os_time(:second) + 10)
    assert Thumbnails.stale?(p)
  end

  test "draw/1 refuses a deleted project directory without recreating it", %{project: p} do
    File.rm_rf!(p.dir)
    assert :error = Thumbnails.draw(p)
    refute File.exists?(p.dir)
  end
end
