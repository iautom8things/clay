defmodule Clay.MCP.WorkpadTest do
  # shared: application config hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :mcp
  import ExUnit.CaptureLog

  alias Clay.{Chat, History, Project, Projects, Workpad}
  alias Clay.MCP.{Auth, LocalActor, Tools, WorkerActor}

  setup do
    dir = Path.join(System.tmp_dir!(), "clay-pad-#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, dir)
    root = Path.join(dir, "zt_pad")
    File.mkdir_p!(Path.join(root, ".clay/analysis"))
    File.write!(Path.join(root, "main.scad"), "cube(10);\n")

    File.write!(
      Path.join(root, ".clay/analysis.json"),
      Jason.encode!(%{"summary" => "Reference"})
    )

    File.cp!(
      "priv/static/images/kiln/t_trophy.png",
      Path.join(root, ".clay/analysis/reference.png")
    )

    project = Projects.get!("zt_pad")

    on_exit(fn ->
      History.settle()

      Application.put_env(:clay, :workspace, workspace)
      File.rm_rf(dir)
    end)

    %{project: project, actor: %LocalActor{tenant_id: project.tenant_id, project_id: project.id}}
  end

  @tag :clay_py
  @tag spec: "clay.drafting_sheets.agent_sees_it"
  test "a real sheet returns measured text and bytes, records once, and changes no design or seen baseline",
       %{project: p, actor: actor} do
    object = fn id ->
      %{
        "id" => id,
        "name" => id,
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      }
    end

    write = fn objects ->
      File.write!(
        Project.path(p, "scene.json"),
        Jason.encode!(%{"version" => 1, "objects" => objects})
      )
    end

    write.([object.("base")])
    Clay.Agent.Seen.commit(p, Clay.Agent.Seen.note(p))
    baseline = File.read!(Clay.Agent.Seen.path(p))
    write.([object.("base"), object.("lid")])
    fingerprint = History.fingerprint(p)
    Chat.subscribe(Project.key(p))

    assert %{
             isError: false,
             content: [
               %{type: "text", text: text},
               %{type: "image", mimeType: "image/png", data: data}
             ]
           } =
             Tools.call("draw_sheet", sheet_args(), p.id, actor)

    assert text =~ "Sheet drawn, 1 view. Saved: .clay/out/sheets/"
    assert text =~ "Dimensions: 66 mm"

    assert text =~
             "Read it before you model: does everything fit, and does each sweep clear what it passes?"

    assert_received {:chat,
                     %{"kind" => "pad_item", "source" => "draw_sheet", "pictures" => [rel]} = row}

    assert Chat.history(p) == [row]
    assert File.read!(Path.join(p.dir, rel)) == Base.decode64!(data)
    assert File.read!(Path.join(p.dir, rel)) =~ <<137, 80, 78, 71>>
    assert History.fingerprint(p) == fingerprint
    assert File.read!(Clay.Agent.Seen.path(p)) == baseline
    assert %{isError: false} = Tools.call("scene", %{}, p.id, actor)
    refute File.read!(Clay.Agent.Seen.path(p)) == baseline
  end

  @tag :clay_py
  @tag spec: "clay.drafting_sheets.contract"
  test "the real sheet tool refuses untrusted specs and outside paths without drawing", %{
    project: p,
    actor: actor
  } do
    args = sheet_args()

    for {bad, reason} <- [
          {Map.put(args, "views", []), "1 to 4"},
          {Map.put(args, "views", [%{"shapes" => []}]), "one shape"},
          {Map.put(args, "title", "Odd" <> <<0>>), "control characters"},
          {Map.put(args, "out", "../outside.png"), "output path"},
          {Map.put(args, "views", [
             %{"shapes" => [%{"type" => "circle", "at" => [0, 0], "d" => -1}]}
           ]), "positive"},
          {Map.put(args, "views", [
             %{"shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [100_000, 2]}]}
           ]), "10000"}
        ] do
      assert %{isError: true, content: [%{text: message}]} =
               Tools.call("draw_sheet", bad, p.id, actor)

      assert message =~ reason
      refute message =~ "Traceback"
    end

    assert Path.wildcard(Path.join(p.dir, ".clay/out/sheets/*")) == []
    assert Chat.history(p) == []
    outside = Path.join(p.dir, "../outside")
    File.mkdir_p!(outside)
    File.rm_rf!(Path.join(p.dir, ".clay/out/sheets"))
    File.ln_s!(outside, Path.join(p.dir, ".clay/out/sheets"))

    assert %{isError: true, content: [%{text: message}]} =
             Tools.call("draw_sheet", args, p.id, actor)

    assert message =~ "folder inside the project"
    assert File.ls!(outside) == []
    assert Chat.history(p) == []
  end

  @tag spec: "clay.drafting_sheets.local_only"
  test "draw_sheet omits and refuses workers and every hosted actor", %{project: p, actor: local} do
    worker = %WorkerActor{project: p}

    assert %{isError: true, content: [%{text: refusal}]} =
             Tools.call("draw_sheet", sheet_args(), p.id, worker)

    assert refusal =~ Clay.Hosted.message()
    refute "draw_sheet" in Tools.worker_profile()
    assert Enum.any?(Tools.definitions(), &(&1.name == "draw_sheet"))
    previous = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :hosted, value)
        :error -> Application.delete_env(:clay, :hosted)
      end
    end)

    for actor <- [local, Projects.local_scope(), worker] do
      assert %{isError: true, content: [%{text: message}]} =
               Tools.call("draw_sheet", sheet_args(), p.id, actor)

      assert message =~ Clay.Hosted.message()
    end

    refute Enum.any?(Tools.definitions(), &(&1.name == "draw_sheet"))
    refute File.exists?(Path.join(p.dir, ".clay/out/sheets"))
    assert Chat.history(p) == []
  end

  describe "the draw_sheet result" do
    @two_views %{
      "title" => "Case",
      "views" => [
        %{
          "name" => "Plan",
          "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [66, 44]}],
          "dims" => [
            %{"from" => [0, 0], "to" => [66, 0], "offset" => -6},
            %{"from" => [0, 0], "to" => [0, 44.5], "offset" => -6}
          ]
        },
        %{"name" => "Side", "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [44, 42]}]}
      ]
    }

    @tag :clay_py
    @tag spec: ["clay.drafting_sheets.agent_sees_it", "clay.drafting_sheets.contract"]
    test "the text counts the views, accepts project/Scope, prunes old sheets to forty, and names the real file",
         %{project: p} do
      dir = Path.join(p.dir, ".clay/out/sheets")
      File.mkdir_p!(dir)
      for n <- 1..41, do: File.write!(Path.join(dir, "#{n}_1.png"), "old")
      File.write!(Path.join(dir, "foo.png"), "stray")

      args = Map.put(@two_views, "project", p.id)

      assert %{
               isError: false,
               content: [%{text: text}, %{type: "image", mimeType: "image/png", data: data}]
             } =
               Tools.call("draw_sheet", args, p.id, Projects.local_scope())

      assert text =~ "Sheet drawn, 2 views."
      assert text =~ "Dimensions: 66 mm, 44.5 mm\n"
      assert [_, saved] = Regex.run(~r/Saved: (\S+)\n/, text)
      assert File.read!(Path.join(p.dir, saved)) == Base.decode64!(data)

      assert [%{"kind" => "pad_item", "source" => "draw_sheet", "summary" => "Plan, Side"}] =
               Chat.history(p)

      refute File.exists?(Path.join(dir, "1_1.png"))
      refute File.exists?(Path.join(dir, "2_1.png"))
      assert File.read!(Path.join(dir, "3_1.png")) == "old"
      assert File.read!(Path.join(dir, "foo.png")) == "stray"
      assert length(Path.wildcard(Path.join(dir, "*_*.png"))) == 40
      assert Path.wildcard(Path.join(dir, "*.json")) == []
    end

    @tag spec: "clay.drafting_sheets.contract"
    test "a file where the sheets folder belongs is a plain error", %{project: p, actor: actor} do
      File.mkdir_p!(Path.join(p.dir, ".clay/out"))
      File.write!(Path.join(p.dir, ".clay/out/sheets"), "in the way")

      assert %{isError: true, content: [%{text: message}]} =
               Tools.call("draw_sheet", @two_views, p.id, actor)

      assert message =~ "Could not save the sheet"
      assert File.read!(Path.join(p.dir, ".clay/out/sheets")) == "in the way"
    end

    @tag spec: "clay.drafting_sheets.contract"
    test "a symlinked parent creates nothing outside the project", %{project: p, actor: actor} do
      outside = Path.join(p.dir, "../outside_parent")
      File.mkdir_p!(outside)
      out = Path.join(p.dir, ".clay/out")
      if File.dir?(out), do: File.rmdir!(out)
      File.ln_s!(outside, out)

      assert %{isError: true, content: [%{text: message}]} =
               Tools.call("draw_sheet", @two_views, p.id, actor)

      assert message =~ "folder inside the project"
      assert File.ls!(outside) == []
    end
  end

  defp sheet_args do
    %{
      "title" => "Case",
      "views" => [
        %{
          "name" => "Plan",
          "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [66, 44]}],
          "dims" => [%{"from" => [0, 0], "to" => [66, 0], "offset" => -6}]
        }
      ]
    }
  end

  @tag spec: "clay.drafting_pictures.recorded_on_take"
  test "a production tool saves and broadcasts its image bytes before returning", %{
    project: p,
    actor: actor
  } do
    Chat.subscribe(Project.key(p))
    result = Tools.call("get_reference", %{}, p.id, actor)
    assert %{isError: false} = result
    refute Map.has_key?(result, :check)

    assert_received {:chat,
                     %{"kind" => "pad_item", "source" => "get_reference", "pictures" => [rel]} =
                       entry}

    assert Chat.pad_item(p, entry["id"]) == entry
    image = Enum.find(result.content, &(&1.type == "image"))
    assert File.read!(Path.join(p.dir, rel)) == Base.decode64!(image.data)
  end

  @tag spec: "clay.drafting_pictures.turn_only"
  test "worker callers keep their result shape without recording, and hosted Scope skips recording",
       %{project: p} do
    assert %{isError: false, content: [_, _]} =
             worker_result = Tools.call("get_reference", %{}, p.id, %WorkerActor{project: p})

    refute Map.has_key?(worker_result, :check)
    assert Chat.history(p) == []

    previous = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)
    Application.put_env(:clay, :hosted, true)

    assert %{isError: false, content: [_, _]} =
             scope_result = Tools.call("get_reference", %{}, p.id, Projects.local_scope())

    refute Map.has_key?(scope_result, :check)
    assert Chat.history(p) == []
  end

  @tag spec: "clay.drafting_pictures.recorded_on_take"
  test "the hook covers new image results, multiple pictures, exclusions and errors", %{
    project: p,
    actor: actor
  } do
    result = %{
      isError: false,
      content: [
        %{type: "image", data: Base.encode64("first")},
        %{type: "image", data: Base.encode64("second")}
      ],
      check: %{"tone" => "pass", "label" => "All clear"}
    }

    assert Workpad.took(result, "future_tool", %{}, p, actor) == Map.delete(result, :check)
    assert [%{"pictures" => [a, b]}] = Chat.history(p)
    assert File.read!(Path.join(p.dir, a)) == "first"
    assert File.read!(Path.join(p.dir, b)) == "second"

    for name <- ~w(Read render export_print export_guide export_laser) do
      Workpad.took(result, name, %{}, p, actor)
    end

    Workpad.took(%{result | isError: true}, "look", %{}, p, actor)
    assert length(Chat.history(p)) == 1
  end

  @tag spec: "clay.drafting_pictures.outlives_looks"
  test "a recorded image keeps its own bytes when its source is overwritten", %{
    project: p,
    actor: actor
  } do
    source = Project.path(p, "out/looks/joint_pin.png")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "before")
    image = Clay.MCP.ToolGroup.image(source)
    File.write!(source, "after")
    Workpad.took(%{isError: false, content: [image]}, "joint", %{}, p, actor)
    [%{"pictures" => [joint]}] = Chat.history(p)
    assert File.read!(Path.join(p.dir, joint)) == "before"
  end

  @tag spec: "clay.drafting_pictures.never_costs_result"
  test "an unwritable workpad warns and leaves the tool result intact", %{
    project: p,
    actor: actor
  } do
    expected = Tools.call("get_reference", %{}, p.id, %WorkerActor{project: p})
    File.write!(Path.join(p.dir, ".clay/workpad"), "a file blocks the directory")

    assert capture_warning(fn ->
             assert Tools.call("get_reference", %{}, p.id, actor) == expected
           end) =~ "Could not record working picture"

    assert Chat.history(p) == []
  end

  @tag spec: "clay.drafting_pictures.check_badges"
  test "structured check results give exact labels and tones", %{project: p, actor: actor} do
    assert Workpad.fit_check([], []) == nil

    assert Workpad.fit_check([%{"status" => "ok"}], []) == %{
             "tone" => "pass",
             "label" => "All clear"
           }

    assert Workpad.fit_check([%{"status" => "tight"}], []) == %{
             "tone" => "warn",
             "label" => "1 tight fit"
           }

    assert Workpad.fit_check(
             [%{"status" => "interferes"}, %{"status" => "interferes"}, %{"status" => "tight"}],
             [%{}]
           ) == %{"tone" => "fail", "label" => "2 collisions, 1 tight fit, 1 standing proud"}

    assert Workpad.assembly_check(%{}) == %{"tone" => "pass", "label" => "All clear"}

    assert Workpad.assembly_check(%{"issues" => [%{"severity" => "warning"}]}) == %{
             "tone" => "warn",
             "label" => "1 warning"
           }

    report = %{
      "issues" =>
        List.duplicate(%{"severity" => "error"}, 3) ++
          List.duplicate(%{"severity" => "warning"}, 4)
    }

    assert Workpad.assembly_check(report) == %{
             "tone" => "fail",
             "label" => "3 errors, 4 warnings"
           }

    assert Workpad.print_check(%{}) == %{"tone" => "pass", "label" => "Prints as it is"}
    assert Workpad.print_check(%{"issues" => [%{}]})["label"] == "1 print issue"
    check = Workpad.print_check(%{"issues" => [%{}, %{}, %{}]})
    assert check == %{"tone" => "warn", "label" => "3 print issues"}
    result = %{isError: false, content: [%{type: "text", text: "Check"}], check: check}
    assert Workpad.took(result, "printability", %{}, p, actor) == Map.delete(result, :check)
    assert [%{"pictures" => [], "check" => ^check}] = Chat.history(p)

    assert Workpad.took(result, "printability", %{}, p, %WorkerActor{project: p}) ==
             Map.delete(result, :check)

    assert [%{"pictures" => [], "check" => ^check}] = Chat.history(p)

    assert Workpad.took(result, "printability", %{}, p, Projects.local_scope()) ==
             Map.delete(result, :check)

    assert [%{"pictures" => [], "check" => ^check}, %{"pictures" => [], "check" => ^check}] =
             Chat.history(p)
  end

  @tag spec: "clay.drafting_pictures.outlives_looks"
  test "a production recording prunes named files and ignores unrelated pictures", %{
    project: p,
    actor: actor
  } do
    directory = Path.join(p.dir, ".clay/workpad")
    File.mkdir_p!(directory)
    for n <- 1..1000, do: File.write!(Path.join(directory, "1000_#{n}_0.png"), "old")
    File.write!(Path.join(directory, "foo.png"), "unrelated")
    assert %{isError: false} = Tools.call("get_reference", %{}, p.id, actor)
    assert [%{"pictures" => [rel]}] = Chat.history(p)
    assert File.regular?(Path.join(p.dir, rel))
    assert length(Path.wildcard(Path.join(directory, "1000_*.png"))) == 999
    refute File.exists?(Path.join(directory, "1000_1_0.png"))
    assert File.read!(Path.join(directory, "foo.png")) == "unrelated"
  end

  @tag spec: "clay.drafting_pictures.never_costs_result"
  test "a prune failure keeps the row and the tool result", %{project: p, actor: actor} do
    directory = Path.join(p.dir, ".clay/workpad")
    File.write!(directory, "a file blocks cleanup")

    result = %{
      isError: false,
      content: [%{type: "text", text: "Checked"}],
      check: %{"tone" => "pass", "label" => "All clear"}
    }

    assert capture_warning(fn ->
             assert Workpad.took(result, "check_fit", %{}, p, actor) == Map.delete(result, :check)
           end) =~ "Could not prune working pictures"

    assert [%{"check" => %{"label" => "All clear"}}] = Chat.history(p)
    File.rm!(directory)
    File.mkdir_p!(Path.join(directory, "0_0_0.png"))
    for n <- 1..1000, do: File.write!(Path.join(directory, "1000_#{n}_0.png"), "old")

    assert capture_warning(fn ->
             assert Workpad.took(result, "check_fit", %{}, p, actor) == Map.delete(result, :check)
           end) =~ "Could not prune working pictures"

    assert length(Chat.history(p)) == 2
  end

  @tag spec: "clay.drafting_pictures.appears_unprompted"
  test "text-only tools with no check leave the drafting area absent", %{project: p, actor: actor} do
    plain = %{isError: false, content: [%{type: "text", text: "Read"}]}

    for result <- [plain, Map.put(plain, :check, nil)] do
      assert Workpad.took(result, "scene", %{}, p, actor) == plain
      assert Chat.history(p) == []
    end
  end

  @tag spec: "clay.drafting_pictures.not_the_design"
  test "working pictures stay outside the design fingerprint", %{
    project: p,
    actor: actor
  } do
    before = History.fingerprint(p)
    Tools.call("get_reference", %{}, p.id, actor)
    assert History.fingerprint(p) == before
  end

  @tag spec: "clay.drafting_pictures.recorded_on_take"
  test "saving a picture returns its project-relative path without a directory API", %{project: p} do
    rel = Workpad.save_picture(p, "picture bytes", 0)

    assert Path.dirname(rel) == ".clay/workpad"
    assert Path.extname(rel) == ".png"
    assert File.read!(Path.join(p.dir, rel)) == "picture bytes"
  end

  @tag spec: "clay.drafting_pictures.recorded_on_take"
  test "parallel picture writes with the same block index keep every caller's bytes", %{
    project: p
  } do
    supervisor = start_supervised!({Task.Supervisor, []})
    parent = self()
    go = make_ref()

    tasks =
      for n <- 1..32 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(parent, {:ready, self()})

          receive do
            ^go ->
              bytes = "picture-#{n}"
              {Workpad.save_picture(p, bytes, 0), bytes}
          end
        end)
      end

    ready =
      for _ <- tasks do
        assert_receive {:ready, pid}
        pid
      end

    Enum.each(ready, &send(&1, go))
    pictures = Task.await_many(tasks, :infinity)
    assert length(Enum.uniq_by(pictures, &elem(&1, 0))) == 32

    unique =
      for {rel, bytes} <- pictures do
        assert File.read!(Path.join(p.dir, rel)) == bytes
        assert [_, suffix] = Regex.run(~r/\A\d+_(\d+)_0\.png\z/, Path.basename(rel))
        suffix
      end

    assert length(Enum.uniq(unique)) == 32
  end

  @tag spec: "clay.drafting_notes.post_note_contract"
  test "post_note copies each allowed picture format and posts every note kind", %{
    project: p,
    actor: actor
  } do
    Chat.subscribe(p.id)
    before = History.fingerprint(p)

    for {kind, ext} <-
          Enum.zip(~w(measurement decision assumption problem), ~w(png jpg jpeg webp)) do
      source = "picture.#{ext}"
      bytes = "picture bytes #{ext}"
      File.write!(Path.join(p.dir, source), bytes)

      assert %{isError: false, content: [%{type: "text", text: "Posted."}]} =
               Tools.call(
                 "post_note",
                 %{"kind" => kind, "text" => "Pocket: 17 mm", "image" => source},
                 p.id,
                 actor
               )

      assert_received {:chat,
                       %{
                         "kind" => "pad_item",
                         "source" => "post_note",
                         "note" => ^kind,
                         "text" => "Pocket: 17 mm",
                         "pictures" => [rel]
                       }}

      assert String.starts_with?(rel, ".clay/workpad/")
      assert Path.extname(rel) == ".#{ext}"
      assert File.read!(Path.join(p.dir, rel)) == bytes
      File.write!(Path.join(p.dir, source), "overwritten")
      assert File.read!(Path.join(p.dir, rel)) == bytes
    end

    assert History.fingerprint(p) == before
    assert History.list(p) == []
    assert length(Chat.history(p)) == 4

    assert %{inputSchema: %{required: ["kind", "text"], properties: props}} =
             Enum.find(Tools.definitions(), &(&1.name == "post_note"))

    assert props.kind.enum == ~w(measurement decision assumption problem)
  end

  @tag spec: "clay.drafting_notes.not_a_step"
  test "post_note leaves the seen baseline alone, and scene moves it", %{project: p, actor: actor} do
    box = fn id ->
      %{
        "id" => id,
        "name" => id,
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      }
    end

    write = fn objects ->
      File.write!(
        Project.path(p, "scene.json"),
        Jason.encode!(%{"version" => 1, "objects" => objects})
      )
    end

    write.([box.("a")])
    Clay.Agent.Seen.commit(p, Clay.Agent.Seen.note(p))
    baseline = File.read!(Clay.Agent.Seen.path(p))
    write.([box.("a"), box.("b")])
    note = %{"kind" => "decision", "text" => "Opens flat"}

    assert %{isError: false} = Tools.call("post_note", note, p.id, actor)
    assert File.read!(Clay.Agent.Seen.path(p)) == baseline
    assert %{isError: false} = Tools.call("scene", %{}, p.id, actor)
    refute File.read!(Clay.Agent.Seen.path(p)) == baseline
  end

  @tag :openscad
  @tag timeout: 180_000
  @tag spec: "clay.drafting_notes.post_note_contract"
  test "a note keeps the picture at the path a real look saved", %{project: p, actor: actor} do
    assert %{isError: false, content: [%{text: text} | _]} = Tools.call("look", %{}, p.id, actor)
    assert [_, source] = Regex.run(~r/Saved: (\S+)/, text)
    assert String.starts_with?(source, ".clay/out/looks/")
    bytes = File.read!(Path.join(p.dir, source))

    assert %{isError: false, content: [%{text: "Posted."}]} =
             Tools.call(
               "post_note",
               %{"kind" => "measurement", "text" => "Pocket: 17 mm", "image" => source},
               p.id,
               actor
             )

    File.rm!(Path.join(p.dir, source))

    assert [%{"pictures" => [copy]}] =
             Enum.filter(Chat.history(p), &(&1["source"] == "post_note"))

    assert File.read!(Path.join(p.dir, copy)) == bytes
  end

  @tag spec: "clay.drafting_notes.post_note_contract"
  test "a linked workpad refuses picture copies without writing outside", %{
    project: p,
    actor: actor
  } do
    outside = Path.join(Path.dirname(p.dir), "outside-workpad")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(p.dir, ".clay/workpad"))
    source = ".clay/analysis/reference.png"

    assert {:error, ".clay/workpad must be a folder inside the project."} =
             Workpad.copy_picture(p, source)

    assert File.ls!(outside) == []

    assert %{isError: true, content: [%{text: refusal}]} =
             Tools.call(
               "post_note",
               %{"kind" => "measurement", "text" => "Pocket: 17 mm", "image" => source},
               p.id,
               actor
             )

    assert refusal == ".clay/workpad must be a folder inside the project."
    assert Chat.history(p) == []
    assert File.ls!(outside) == []
  end

  @tag spec: "clay.drafting_pictures.never_costs_result"
  test "a linked workpad leaves a real tool result intact and logs the failed save", %{
    project: p,
    actor: actor
  } do
    outside = Path.join(Path.dirname(p.dir), "outside-workpad")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(p.dir, ".clay/workpad"))

    log =
      capture_warning(fn ->
        assert %{isError: false, content: [%{type: "text"}, %{type: "image", data: data}]} =
                 Tools.call("get_reference", %{}, p.id, actor)

        assert Base.decode64!(data) ==
                 File.read!(Path.join(p.dir, ".clay/analysis/reference.png"))
      end)

    assert log =~ "Could not record working picture"
    assert log =~ ".clay/workpad must be a folder inside the project."
    assert Chat.history(p) == []
    assert File.ls!(outside) == []
  end

  @tag spec: "clay.drafting_pictures.never_costs_result"
  test "cleanup refuses a linked workpad and keeps outside pictures", %{project: p} do
    outside = Path.join(Path.dirname(p.dir), "outside-workpad")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(p.dir, ".clay/workpad"))
    for n <- 1..1001, do: File.write!(Path.join(outside, "1000_#{n}_0.png"), "outside")

    assert capture_warning(fn -> Workpad.prune(p) end) =~ "Could not prune working pictures"
    assert length(File.ls!(outside)) == 1001
  end

  @tag spec: "clay.drafting_notes.post_note_contract"
  test "invalid notes explain the fix and post nothing, including existing outside pictures", %{
    project: p,
    actor: actor
  } do
    outside = Path.join(Path.dirname(p.dir), "outside.png")
    File.write!(outside, "a real outside picture")
    File.write!(Path.join(p.dir, "other.txt"), "not a picture")
    File.write!(Path.join(p.dir, "drawing.svg"), "<svg/>")
    File.write!(Path.join(p.dir, "anim.gif"), "GIF89a")
    File.mkdir_p!(Path.join(p.dir, "directory.png"))
    File.ln_s!(outside, Path.join(p.dir, "escape.png"))
    valid = %{"kind" => "decision", "text" => "The lid opens flat."}

    for {args, message} <-
          [
            {Map.put(valid, "kind", "guess"), "Choose kind"},
            {Map.delete(valid, "kind"), "Choose kind"},
            {Map.put(valid, "text", String.duplicate("é", 201)), "200 characters"},
            {Map.put(valid, "text", String.duplicate("x", 200) <> " "), "200 characters"},
            {Map.put(valid, "text", " \t"), "nonempty"},
            {Map.put(valid, "text", "one\ntwo"), "one line"},
            {Map.put(valid, "text", "one\rtwo"), "one line"},
            {Map.put(valid, "text", 42), "as text"},
            {Map.delete(valid, "text"), "as text"}
          ] ++
            Enum.map(
              [
                "../outside.png",
                outside,
                "escape.png",
                "missing.png",
                "other.txt",
                "drawing.svg",
                "anim.gif",
                "directory.png",
                42,
                nil
              ],
              &{Map.put(valid, "image", &1), "picture in this project"}
            ) do
      assert %{isError: true, content: [%{text: text}]} =
               Tools.call("post_note", args, p.id, actor)

      assert text =~ message
      assert Chat.history(p) == []
    end

    assert %{isError: false, content: [%{text: "Posted."}]} =
             Tools.call("post_note", %{valid | "text" => String.duplicate("é", 200)}, p.id, actor)

    assert [%{"pictures" => [], "text" => text}] = Chat.history(p)
    assert String.length(text) == 200
  end

  @tag spec: "clay.drafting_notes.post_note_contract"
  test "a blocked workpad destination is a validation error without a note", %{
    project: p,
    actor: actor
  } do
    File.write!(Path.join(p.dir, ".clay/workpad"), "blocks the destination")

    assert %{isError: true, content: [%{text: message}]} =
             Tools.call(
               "post_note",
               %{
                 "kind" => "measurement",
                 "text" => "Pocket: 17 mm",
                 "image" => ".clay/analysis/reference.png"
               },
               p.id,
               actor
             )

    assert message == ".clay/workpad must be a folder inside the project."
    assert Chat.history(p) == []
  end

  @tag spec: "clay.drafting_notes.post_note_contract"
  test "a read-only workpad rescues the copy error and posts no note", %{
    project: p,
    actor: actor
  } do
    directory = Path.join(p.dir, ".clay/workpad")
    File.mkdir_p!(directory)
    mode = Bitwise.band(File.stat!(directory).mode, 0o7777)
    on_exit(fn -> File.chmod!(directory, mode) end)
    File.chmod!(directory, 0o555)
    source = ".clay/analysis/reference.png"

    copy = Workpad.copy_picture(p, source)

    assert match?({:error, _}, copy),
           "chmod 0555 did not deny the picture write; run as an unprivileged user " <>
             "on a filesystem that enforces Unix permissions (root can bypass them)"

    assert {:error, "Could not keep the picture: could not write to file " <> detail} = copy
    assert detail =~ "permission denied"
    assert Chat.history(p) == []

    assert %{isError: true, content: [%{text: message}]} =
             Tools.call(
               "post_note",
               %{"kind" => "measurement", "text" => "Pocket: 17 mm", "image" => source},
               p.id,
               actor
             )

    assert "Could not keep the picture: could not write to file " <> detail = message
    assert detail =~ "permission denied"
    assert Chat.history(p) == []
    assert File.ls!(directory) == []
  end

  @tag spec: "clay.drafting_notes.local_turn_only"
  test "owner Scope posts notes while worker calls refuse, and hosted discovery and dispatch omit notes",
       %{
         project: p,
         actor: local
       } do
    args = %{"kind" => "decision", "text" => "The lid opens flat."}

    assert %{isError: false} = Tools.call("post_note", args, p.id, Projects.local_scope())
    history_before_hosted = Chat.history(p)
    assert length(history_before_hosted) == 1

    assert %{isError: true, content: [%{text: refusal}]} =
             Tools.call("post_note", args, p.id, %WorkerActor{project: p})

    assert refusal == "`post_note` is #{Clay.Hosted.message()}."
    refute "post_note" in Tools.worker_profile()
    assert Enum.any?(Tools.definitions(), &(&1.name == "post_note"))

    previous = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :hosted, value)
        :error -> Application.delete_env(:clay, :hosted)
      end
    end)

    for actor <- [local, Projects.local_scope(), %WorkerActor{project: p}] do
      assert %{isError: true, content: [%{text: message}]} =
               Tools.call("post_note", args, p.id, actor)

      assert message =~ Clay.Hosted.message()
      assert Chat.history(p) == history_before_hosted
    end

    refute Enum.any?(Tools.definitions(), &(&1.name == "post_note"))
    refute "post_note" in Tools.worker_profile()
  end

  @tag spec: "clay.drafting_notes.bounded"
  test "the thirtieth note posts, the next does not, and only a user row resets the cap", %{
    project: p,
    actor: actor
  } do
    args = %{"kind" => "decision", "text" => "The lid opens flat."}
    Chat.insert(p, for(_ <- 1..30, do: {:pad_item, [note: "decision", pictures: []]}))
    Chat.append(p, :user, text: "Start the next design")

    for _ <- 1..29,
        do:
          assert(
            %{isError: false, content: [%{text: "Posted."}]} =
              Tools.call("post_note", args, p.id, actor)
          )

    Chat.append(p, :assistant, text: "Still working.")
    Chat.append(p, :tool, name: "look", note: "decision")
    Chat.append(p, :pad_item, pictures: [])
    Chat.append(p, :pad_item, note: %{"unexpected" => true}, pictures: [])

    assert %{isError: false, content: [%{text: "Posted."}]} =
             Tools.call("post_note", args, p.id, actor)

    before = Chat.history(p, 400)

    assert %{
             isError: false,
             content: [%{text: "Not posted: this turn already has 30 notes. Keep working."}]
           } =
             Tools.call("post_note", args, p.id, actor)

    assert Chat.history(p, 400) == before
    Chat.append(p, :user, text: "Change the wall")

    assert %{isError: false, content: [%{text: "Posted."}]} =
             Tools.call("post_note", args, p.id, actor)
  end

  @tag spec: "clay.drafting_notes.bounded"
  test "note counts use each project's latest user row", %{project: p} do
    {:ok, other} = Projects.create("Other workpad")
    kinds = ~w(measurement decision assumption problem)

    Chat.append(p, :user, text: "Start this project")
    Chat.insert(p, for(_ <- 1..30, do: {:pad_item, [note: "decision", pictures: []]}))
    Chat.append(other, :user, text: "Start the other project")
    Chat.insert(other, for(_ <- 1..5, do: {:pad_item, [note: "decision", pictures: []]}))

    assert Chat.note_count(p, kinds) == 30
    assert Chat.note_count(other, kinds) == 5
  end

  @tag spec: "clay.drafting_notes.bounded"
  test "the cap counts notes before more than 400 other rows", %{project: p, actor: actor} do
    Chat.append(p, :user, text: "Start")
    Chat.insert(p, for(_ <- 1..30, do: {:pad_item, [note: "decision", pictures: []]}))
    Chat.insert(p, for(_ <- 1..400, do: {:tool, [name: "look", summary: ""]}))

    assert %{
             isError: false,
             content: [%{text: "Not posted: this turn already has 30 notes. Keep working."}]
           } =
             Tools.call(
               "post_note",
               %{"kind" => "decision", "text" => "The lid opens flat."},
               p.id,
               actor
             )
  end

  @tag spec: "clay.drafting_notes.bounded"
  test "parallel note calls cannot exceed the cap", %{project: p, actor: actor} do
    Chat.insert(p, for(_ <- 1..29, do: {:pad_item, [note: "decision", pictures: []]}))
    supervisor = start_supervised!({Task.Supervisor, []})
    caller = self()
    go = make_ref()

    tasks =
      for _ <- 1..32 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(caller, {:ready_to_post, self()})

          receive do
            ^go -> :ok
          end

          Tools.call(
            "post_note",
            %{"kind" => "decision", "text" => "The lid opens flat."},
            p.id,
            actor
          )
        end)
      end

    for _ <- tasks, do: assert_receive({:ready_to_post, _})
    for task <- tasks, do: send(task.pid, go)

    responses =
      tasks
      |> Task.await_many(:infinity)
      |> Enum.map(fn response ->
        assert %{isError: false, content: [%{text: text}]} = response
        text
      end)

    assert Enum.frequencies(responses) == %{
             "Posted." => 1,
             "Not posted: this turn already has 30 notes. Keep working." => 31
           }

    assert length(Chat.history(p)) == 30
  end

  @tag spec: "clay.drafting_pictures.outlives_looks"
  test "retention includes copied JPEG and WebP pictures and ignores unrelated files", %{
    project: p,
    actor: actor
  } do
    directory = Path.join(p.dir, ".clay/workpad")
    File.mkdir_p!(directory)
    for n <- 1..1000, do: File.write!(Path.join(directory, "1000_#{n}_0.webp"), "old")
    File.write!(Path.join(directory, "999_1_0.jpeg"), "old jpeg")
    File.write!(Path.join(directory, "foo.png"), "unrelated")
    File.write!(Path.join(p.dir, "photo.JPG"), "jpeg")

    assert %{isError: false} =
             Tools.call(
               "post_note",
               %{"kind" => "measurement", "text" => "Width: 17 mm", "image" => "photo.JPG"},
               p.id,
               actor
             )

    assert [%{"pictures" => [rel]}] = Chat.history(p)
    assert Path.extname(rel) == ".jpg"
    assert File.read!(Path.join(p.dir, rel)) == "jpeg"
    refute File.exists?(Path.join(directory, "999_1_0.jpeg"))
    refute File.exists?(Path.join(directory, "1000_1_0.webp"))
    assert length(Path.wildcard(Path.join(directory, "1000_*.webp"))) == 999
    assert File.read!(Path.join(directory, "foo.png")) == "unrelated"
  end

  @tag spec: "clay.drafting_pictures.never_costs_result"
  test "a new project's first check-only row records without a cleanup warning", %{
    project: p,
    actor: actor
  } do
    result = %{
      isError: false,
      content: [%{type: "text", text: "Checked."}],
      check: %{"tone" => "pass", "label" => "All clear"}
    }

    refute File.exists?(Path.join(p.dir, ".clay/workpad"))

    assert capture_warning(fn ->
             assert Workpad.took(result, "check_assembly", %{}, p, actor) ==
                      Map.delete(result, :check)
           end) == ""

    assert [%{"pictures" => [], "check" => %{"tone" => "pass"}}] = Chat.history(p)
  end

  @tag :openscad
  @tag timeout: 180_000
  @tag spec: "clay.drafting_pictures.recorded_on_take"
  test "project-token checks record real pictures and structured badges before the response", %{
    project: p
  } do
    File.write!(
      Path.join(p.dir, "holder.scad"),
      "include <.clay/clay.scad>\nclay_anchor(\"pocket\", [0,0,3]);\ndifference(){translate([-30,-20,0])cube([60,40,30]);clay_negative(\"tape\");}\ntranslate([0,0,28])linear_extrude(2)difference(){square([60,40],center=true);square([37,17],center=true);}\n"
    )

    scene = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "holder",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "holder.scad"}
        },
        %{
          "id" => "tape",
          "role" => "fixture",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 20]},
          "parent" => "holder",
          "anchor" => "pocket",
          "clearance" => 0.5,
          "motion" => %{"path" => [%{"translate" => [0, 0, 100]}]}
        }
      ]
    }

    File.write!(Project.path(p, "scene.json"), Jason.encode!(scene))
    Chat.subscribe(Project.key(p))
    port = ClayWeb.Endpoint.config(:http)[:port]

    for {name, args} <- [
          {"look", %{}},
          {"check_fit", %{}},
          {"check_assembly", %{"sequence" => false}},
          {"printability", %{"id" => "tape"}}
        ] do
      response =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> Auth.token!(p))
        |> register_before_send(fn conn ->
          assert_received {:chat, %{"kind" => "pad_item", "source" => ^name} = entry}
          assert Chat.pad_item(p, entry["id"]) == entry
          assign(conn, :recorded_before_response, entry)
        end)
        |> post("http://127.0.0.1:#{port}/mcp/#{p.id}", %{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{name: name, arguments: args}
        })

      entry = response.assigns.recorded_before_response
      assert %{"result" => %{"isError" => false} = result} = json_response(response, 200)
      refute Map.has_key?(result, "check")
      images = Enum.filter(result["content"], &(&1["type"] == "image"))
      if name in ["look", "check_fit"], do: assert(images != [])
      assert length(images) == length(entry["pictures"])

      for {image, rel} <- Enum.zip(images, entry["pictures"]) do
        assert File.read!(Path.join(p.dir, rel)) == Base.decode64!(image["data"])
      end

      case name do
        "look" ->
          refute Map.has_key?(entry, "check")
          [early] = entry["pictures"]
          bytes = File.read!(Path.join(p.dir, early))
          # Seed an old name for the recorded look, without relying on clock order.
          [source] = Path.wildcard(Project.path(p, "out/looks/*.png"))
          oldest = Project.path(p, "out/looks/0000.png")
          File.rename!(source, oldest)
          for n <- 1..40, do: File.write!(Project.path(p, "out/looks/1000_#{n}.png"), "old")
          assert File.regular?(oldest)
          assert %{isError: false} = Tools.call("look", %{}, p.id, Projects.local_scope())
          assert length(Path.wildcard(Project.path(p, "out/looks/*.png"))) == 40
          refute File.exists?(oldest)
          assert File.read!(Path.join(p.dir, early)) == bytes

        "check_fit" ->
          assert entry["check"] == %{"tone" => "fail", "label" => "1 collision"}

        "check_assembly" ->
          assert %{"tone" => "pass", "label" => "All clear", "replay_url" => replay_url} =
                   entry["check"]

          assert replay_url =~ "/files/#{p.id}/.clay/out/checks/"

          assert %{"kind" => "assembly", "version" => 1} =
                   build_conn()
                   |> log_in_user(Clay.Accounts.local_owner!())
                   |> get(replay_url)
                   |> response(200)
                   |> Jason.decode!()

        "printability" ->
          assert entry["check"] == %{"tone" => "pass", "label" => "Prints as it is"}
      end
    end

    assert length(Chat.history(p)) == 5
  end

  defp capture_warning(fun) do
    # Inspect this test's owned warning before the app's primary filter redacts it.
    filters = :logger.get_primary_config().filters
    :logger.remove_primary_filter(Clay.Observability.Redactor)

    try do
      capture_log(fun)
    after
      :logger.set_primary_config(:filters, filters)
    end
  end
end
