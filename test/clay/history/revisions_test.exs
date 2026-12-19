defmodule Clay.History.RevisionsTest do
  # Checkpoint and journal writes saturated the VM's shared file server during async runs.
  # shared: checkpoint writes saturate the VM file server during async runs
  use Clay.TestCase, async: false
  @moduletag area: :history
  alias Clay.{Chat, History, Project}

  setup do
    unique = "#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-history-test-#{unique}")
    File.mkdir_p!(Path.join(dir, ".clay"))

    on_exit(fn ->
      Clay.TestTasks.settle_and_rm_rf!(dir)
    end)

    project = %Project{
      slug: "zt_history_#{unique}",
      dir: dir,
      title: "Holder",
      main: "holder.scad"
    }

    Chat.subscribe(Clay.Project.key(project))
    %{project: project, dir: dir}
  end

  defp put(dir, rel, text), do: File.write!(Path.join(dir, rel), text)

  defp rev(dir, n, file), do: Path.join([dir, ".clay/history", n, file])

  @tag spec: ["clay.history.changed_checkpoints"]
  test "saves root .scad files and the scene, and skips a state it already has", %{
    project: p,
    dir: dir
  } do
    put(dir, "holder.scad", "cube(10);\n")
    put(dir, "clip.scad", "sphere(3);\n")
    put(dir, ".clay/scene.json", ~s({"version": 1, "objects": []}\n))
    File.mkdir_p!(Path.join(dir, "lib"))
    put(dir, "lib/helper.scad", "// not in the root\n")

    assert {:ok, first} = History.checkpoint(p, "Added a lock tongue", "agent")
    assert_received {:history, :changed}

    assert %{
             "n" => 1,
             "label" => "Added a lock tongue",
             "source" => "agent",
             "files" => ["clip.scad", "holder.scad", ".clay/scene.json"],
             "thumb_url" => nil
           } = first

    assert {:ok, _, _} = DateTime.from_iso8601(first["at"])
    assert File.read!(rev(dir, "0001", "holder.scad")) == "cube(10);\n"
    assert File.read!(rev(dir, "0001", "scene.json")) =~ ~s("objects": [])
    refute File.exists?(rev(dir, "0001", "helper.scad"))
    assert Jason.decode!(File.read!(rev(dir, "0001", "meta.json")))["hash"] == first["hash"]

    assert :unchanged = History.checkpoint(p, "Same again", "user")
    refute_received {:history, :changed}

    put(dir, "holder.scad", "cube(12);\n")
    assert {:ok, %{"n" => 2, "source" => "user"}} = History.checkpoint(p, "Wider", "user")
  end

  @tag spec: ["clay.history.changed_checkpoints"]
  test "a file's name counts as much as its contents", %{project: p, dir: dir} do
    put(dir, "a.scad", "cube(1);\n")
    assert {:ok, %{"n" => 1}} = History.checkpoint(p, nil, "user")

    File.rename!(Path.join(dir, "a.scad"), Path.join(dir, "b.scad"))
    assert {:ok, %{"n" => 2, "files" => ["b.scad"]}} = History.checkpoint(p, nil, "user")
  end

  test "labels are one line of at most 80 characters, with a default per source", %{
    project: p,
    dir: dir
  } do
    put(dir, "holder.scad", "cube(1);\n")

    long =
      "Made the hook pocket deeper so the 3/4 in rail seats fully, and   moved\nthe tongue up to 20.6 mm"

    assert {:ok, %{"label" => label}} = History.checkpoint(p, long, "agent")
    assert String.length(label) <= 80
    assert label == "Made the hook pocket deeper so the 3/4 in rail seats fully, and moved the…"

    put(dir, "holder.scad", "cube(2);\n")
    assert {:ok, %{"label" => "Saved from the phone"}} = History.checkpoint(p, "  ", "user")
  end

  test "refuses an unknown source and an empty project", %{project: p, dir: dir} do
    assert {:error, msg} = History.checkpoint(p, "x", "user")
    assert msg =~ "nothing to save"

    put(dir, "holder.scad", "cube(1);\n")
    assert {:error, msg} = History.checkpoint(p, "x", "robot")
    assert msg =~ "agent, user or restore"
    assert History.list(p) == []
  end

  @tag spec: ["clay.history.retained_revision_numbers"]
  test "keeps the newest revisions, numbering on", %{project: p, dir: dir} do
    assert History.retention_limit() == 100

    for i <- 1..5 do
      put(dir, "holder.scad", "cube(#{i});\n")
      assert {:ok, %{"n" => ^i}} = History.hold(p, "user", fn save -> save.("v#{i}") end, keep: 3)
    end

    ns = Enum.map(History.list(p), & &1["n"])
    assert length(ns) == 3
    assert hd(ns) == 5 and List.last(ns) == 3
    refute File.exists?(Path.join(dir, ".clay/history/0002"))
    assert File.dir?(Path.join(dir, ".clay/history/0005"))
  end

  test "newest first, and a revision by number or #number", %{project: p, dir: dir} do
    for i <- 1..3 do
      put(dir, "holder.scad", "cube(#{i});\n")
      History.checkpoint(p, "v#{i}", "user")
    end

    assert ["v3", "v2", "v1"] = Enum.map(History.list(p), & &1["label"])
    assert %{"n" => 2, "label" => "v2"} = History.get(p, 2)
    assert %{"n" => 2} = History.get(p, "#2")
    assert %{"n" => 2} = History.get(p, "0002")
    assert History.get(p, 9) == nil
    assert History.get(p, "../../x") == nil
  end

  test "shows the revision's lines as - and the current ones as +, file by file", %{
    project: p,
    dir: dir
  } do
    put(dir, "holder.scad", "w = 10;\ncube(w);\n")
    put(dir, "old.scad", "sphere(1);\n")
    assert {:ok, _} = History.checkpoint(p, "v1", "user")
    assert History.diff(p, 1) == "Revision #1 matches the current files."

    put(dir, "holder.scad", "w = 12;\ncube(w);\n")
    File.rm!(Path.join(dir, "old.scad"))
    put(dir, "new.scad", "cylinder(1);\n")

    diff = History.diff(p, 1)
    assert diff =~ "--- #1/holder.scad\n+++ now/holder.scad\n"
    assert diff =~ "\n-w = 10;\n+w = 12;\n"
    assert diff =~ "--- #1/old.scad\n+++ now/old.scad\n@@ -1 +0,0 @@\n-sphere(1);\n"
    assert diff =~ "+cylinder(1);\n"
    assert History.diff(p, 7) == "No revision #7."
  end

  test "takes the reply's first sentence without Markdown" do
    assert History.first_sentence("Added a **3 mm** lock tongue. It clears the rail.") ==
             "Added a 3 mm lock tongue."

    assert History.first_sentence("## Done\n\nMore text.") == "Done"

    assert History.first_sentence("- Moved `clip` up 2.5 mm! Next: fillets.") ==
             "Moved clip up 2.5 mm!"

    assert History.first_sentence("1.5 mm more clearance, as asked") ==
             "1.5 mm more clearance, as asked"

    assert History.first_sentence("See [the look](.clay/out/looks/1.png) now.") ==
             "See the look now."

    assert History.first_sentence("") == ""
    assert History.first_sentence(nil) == ""
    assert History.first_sentence(String.duplicate("word ", 40)) =~ ~r/\Aword( word){14}…\z/
  end
end
