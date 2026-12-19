defmodule Clay.Assembly.DraftBroadcastTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Chat, Project, Scene}
  alias Clay.Workpad.Drafts

  setup do
    dir = Path.join(System.tmp_dir!(), "clay-draft-broadcast-#{Ecto.UUID.generate()}")
    File.mkdir_p!(dir)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    parent = %Project{id: Ecto.UUID.generate(), slug: "broadcast", dir: dir}
    {:ok, meta} = Drafts.open(parent, "Wall 2.6 mm")
    Chat.subscribe(parent.id)
    %{parent: parent, draft: Drafts.project(parent, meta), id: meta["id"]}
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "draft renders broadcast start and completion to the parent without its scene", ctx do
    assert {:ok, _} = Assembly.render(ctx.draft, views: false)
    assert_received {:area, :rendering, id}
    assert id == ctx.id
    assert_received {:area, :rendered, ^id}
    refute_received {:viewer, _, _}

    assert {:ok, _} = Assembly.render(ctx.draft, views: false, broadcast: false)
    refute_received {:area, _, _}
    refute_received {:area, _, _, _}
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "failed draft renders broadcast their scoped error to the parent", ctx do
    {:ok, _} =
      Scene.put_object(ctx.draft, %{
        "id" => "wall",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "missing.scad"}
      })

    assert {:error, %{"wall" => _}} = Assembly.render(ctx.draft, views: false)
    assert_received {:area, :rendered, id}
    assert id == ctx.id
    assert_received {:area, :render_error, ^id, message}
    assert message =~ "wall"
    refute_received {:render_error, _}
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "fit and hardware checks publish the draft render lifecycle", ctx do
    for check <- [&Assembly.check_fit/1, &Clay.Hardware.Check.check/1] do
      assert {:ok, _} = check.(ctx.draft)
      assert_received {:area, :rendering, id}
      assert id == ctx.id
      assert_received {:area, :rendered, ^id}
    end
  end
end
