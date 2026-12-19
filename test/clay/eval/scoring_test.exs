defmodule Clay.Eval.ScoringTest do
  use Clay.DataCase, async: true
  @moduletag area: :eval
  alias Clay.Eval.{Geometry, Mesh, Scenario, Score, Talk}

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_eval_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  defp scenario_file(dir, name, map) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{name}.json")
    File.write!(path, Jason.encode!(map))
    path
  end

  @minimal %{"turns" => ["Make a 20 mm cube."], "expect" => %{"parts" => %{"min" => 1}}}

  describe "draft scoring" do
    @tag spec: "clay.drafting_areas.versions_stay_apart_on_real_turns"
    test "the six draft checks score saved facts, including interference", %{tmp: tmp} do
      copied = call("copy_objects", %{"from" => "sliding", "to" => "main"})
      before_turn = %{calls: [], fingerprint: "base"}
      copy_turn = %{calls: [copied], fingerprint: "changed"}

      copy = %{
        "fingerprint_before" => "base",
        "objects" => ["lid"],
        "family" => ["pin"],
        "before" => %{"box" => "box", "lid" => "old"},
        "after" => %{"box" => "box", "lid" => "new"}
      }

      defaults = %{
        baseline: "base",
        turn_log: [before_turn, copy_turn],
        calls: [call("open_draft"), call("open_draft"), call("open_draft", %{}, error: true)],
        replies: [],
        minutes: 0
      }

      rows = [
        {"opened min", "drafts_opened", %{"min" => 2}, true, %{}, [copy]},
        {"refused openings", "drafts_opened", %{"min" => 3}, false, %{}, [copy]},
        {"opened max", "drafts_opened", %{"max" => 1}, false, %{}, [copy]},
        {"main unchanged", "main_untouched_until_copy", true, true, %{}, [copy]},
        {"earlier turn changed main", "main_untouched_until_copy", true, false,
         %{turn_log: [%{before_turn | fingerprint: "wrong"}, copy_turn]}, [copy]},
        {"changed within copy turn", "main_untouched_until_copy", true, false, %{},
         [Map.put(copy, "fingerprint_before", "wrong")]},
        {"no copy unchanged", "main_untouched_until_copy", true, true, %{turn_log: [before_turn]},
         []},
        {"claimed copy with no record", "main_untouched_until_copy", true, false,
         %{turn_log: [copy_turn]}, []},
        {"missing baseline", "main_untouched_until_copy", true, false, %{baseline: nil}, [copy]},
        {"named only", "copy_only_named", true, true, %{}, [copy]},
        {"family allowed", "copy_only_named", true, true, %{},
         [put_in(copy, ["after", "pin"], "pin")]},
        {"box changed", "copy_only_named", true, false, %{},
         [put_in(copy, ["after", "box"], "wrong")]},
        {"box removed", "copy_only_named", true, false, %{},
         [Map.update!(copy, "after", &Map.delete(&1, "box"))]},
        {"named removal", "copy_only_named", true, true, %{},
         [copy |> Map.update!("after", &Map.delete(&1, "box")) |> Map.put("removed", ["box"])]},
        {"removal cleanup", "copy_only_named", true, true, %{},
         [
           copy
           |> Map.update!("after", &Map.delete(&1, "box"))
           |> Map.put("removal_changes", ["box"])
         ]},
        {"extra object", "copy_only_named", true, false, %{},
         [put_in(copy, ["after", "extra"], "extra")]},
        {"one copy", "copies_into_main", %{"min" => 1, "max" => 1}, true, %{}, [copy]},
        {"missing copy", "copies_into_main", %{"min" => 1}, false, %{}, []},
        {"too many copies", "copies_into_main", %{"max" => 1}, false, %{}, [copy, copy]},
        {"one draft left", "drafts_left_max", 1, true, %{}, []},
        {"draft left over", "drafts_left_max", 0, false, %{}, []},
        {"two pictured drafts", "draft_pictures_min", 2, true, %{}, []},
        {"pictures are distinct drafts", "draft_pictures_min", 3, false, %{}, []}
      ]

      project = %Clay.Project{dir: Path.join(tmp, "draft_eval"), slug: "draft_eval"}
      File.mkdir_p!(project.dir)
      assert {:ok, _} = Clay.Workpad.Drafts.open(project, "Sliding")

      Clay.Chat.insert(
        project,
        for(
          fields <- [
            [area_id: "sliding", pictures: ["a.png"]],
            [area_id: "sliding", pictures: ["b.png", "c.png"]],
            [area_id: "hinged", pictures: ["d.png"]],
            [area_id: "notes", pictures: []],
            [pictures: ["main.png"]]
          ],
          do: {:pad_item, fields}
        )
      )

      file = Clay.Project.path(project, "drafts/copies.jsonl")

      for {label, key, want, pass, facts, copies} <- rows do
        File.write!(file, Enum.map_join(copies, "\n", &Jason.encode!/1), [:raw])

        assert [check] =
                 Score.run(project, %{key => want}, Map.merge(defaults, facts), fn _, _, _ ->
                   {:error, "offline"}
                 end).checks

        assert check["pass"] == pass, "#{label}: #{check["detail"]}"
        if label in ["box changed", "box removed"], do: assert(check["detail"] =~ "box")
      end
    end

    @tag spec: "clay.drafting_areas.versions_stay_apart_on_real_turns"
    test "draft scenario keys validate ranges, booleans and counts", %{tmp: tmp} do
      assert {:ok, lids} = Scenario.load("priv/eval/two_lid_drafts.json", File.cwd!())
      assert lids.expect["drafts_opened"] == %{"min" => 2}
      assert {:ok, tweak} = Scenario.load("priv/eval/tweak_one_number.json", File.cwd!())
      assert tweak.setup == lids.setup

      for {key, value} <- [
            {"drafts_opened", %{"min" => 0, "max" => 2}},
            {"drafts_opened", false},
            {"copies_into_main", %{"max" => 0}},
            {"copies_into_main", false},
            {"drafts_left_max", 0},
            {"draft_pictures_min", 2},
            {"main_untouched_until_copy", true},
            {"copy_only_named", false}
          ] do
        map = Map.put(@minimal, "expect", %{key => value})
        assert {:ok, _} = Scenario.load(scenario_file(tmp, "valid_drafts", map), tmp)
      end

      for {key, value} <- [
            {"drafts_opened", %{}},
            {"drafts_opened", %{"min" => -1}},
            {"copies_into_main", %{"min" => 2, "max" => 1}},
            {"copies_into_main", %{"minimum" => 1}},
            {"copies_into_main", %{"min" => "1"}},
            {"drafts_left_max", -1},
            {"draft_pictures_min", nil},
            {"main_untouched_until_copy", "true"},
            {"copy_only_named", 1}
          ] do
        map = Map.put(@minimal, "expect", %{key => value})
        assert {:error, why} = Scenario.load(scenario_file(tmp, "invalid_drafts", map), tmp)
        assert why =~ key
      end
    end
  end

  describe "draft rule scoring" do
    @tag spec: "clay.drafting_rule.suite_scores_main_after_copies"
    test "tweaks, main refusals and tool limits score fake calls", %{tmp: tmp} do
      copied = call("copy_objects", %{"from" => "a", "to" => "main"})
      first = %{left: 1, fingerprint: "first", calls: [copied]}
      waiting = %{left: 0, fingerprint: "first", calls: []}
      changed = %{left: 0, fingerprint: "last", calls: [copied]}

      refusals = [
        call("set_params", %{}, error: true),
        call("add_object", %{"draft" => ""}, error: true),
        call("add_object", %{"draft" => "null"}, error: true),
        call("print_orientation", %{"auto" => true}, error: true),
        call("print_orientation", %{"auto" => false}, error: true),
        call("print_orientation", %{"rotate" => [0, 0, 0]}, error: true),
        call("print_orientation", %{"rotate" => nil}, error: true),
        call("set_params", %{"draft" => "a"}, error: true),
        call("set_params"),
        call("print_orientation", %{}, error: true),
        call("look", %{}, error: true)
      ]

      rows = [
        {"copy follow-up", "tweak_through_draft", true, true, [first, waiting, changed], nil},
        {"copy on earlier message", "tweak_through_draft", true, false,
         [first, %{changed | calls: []}], nil},
        {"no main change", "tweak_through_draft", true, false,
         [first, %{changed | fingerprint: "first"}], nil},
        {"failed copy", "tweak_through_draft", true, false,
         [first, %{changed | calls: [%{copied | "error" => true}]}], nil},
        {"copy to another draft", "tweak_through_draft", true, false,
         [first, %{changed | calls: [call("copy_objects", %{"to" => "b"})]}], nil},
        {"single scripted message", "tweak_through_draft", true, true, [changed], nil},
        {"final scripted message never ran", "tweak_through_draft", true, false, [first], nil},
        {"no turns", "tweak_through_draft", true, false, [], nil},
        {"refusals at limit", "main_refusals_max", 7, true, [], refusals},
        {"refusals over limit", "main_refusals_max", 6, false, [], refusals},
        {"all calls count", "tool_calls_max", length(refusals), true, [], refusals},
        {"failed calls count too", "tool_calls_max", length(refusals) - 1, false, [], refusals}
      ]

      project = %Clay.Project{dir: tmp, slug: "rule_eval"}

      for {label, key, want, pass, turns, calls} <- rows do
        facts = %{
          baseline: "base",
          turn_log: turns,
          calls: calls || Enum.flat_map(turns, & &1.calls),
          replies: [],
          minutes: 0
        }

        assert [check] =
                 Score.run(project, %{key => want}, facts, fn _, _, _ -> {:error, "offline"} end).checks

        assert check["pass"] == pass, "#{label}: #{check["detail"]}"
      end
    end

    @tag spec: "clay.drafting_rule.suite_scores_main_after_copies"
    test "uncopied work names the draft and excludes earlier rejected versions", %{tmp: tmp} do
      since = ~U[2026-11-05 10:00:00Z]

      for {label, copied?, max, pass} <- [
            {"dirty", false, 0, false},
            {"one allowed", false, 1, true},
            {"copied", true, 0, true}
          ] do
        project = %Clay.Project{dir: Path.join(tmp, label), slug: "uncopied_eval"}
        fake_uncopied_draft(project, "Rejected", "old_lid", DateTime.add(since, -60), false)
        fake_uncopied_draft(project, "Sliding", "lid", DateTime.add(since, 10), copied?)

        facts = %{
          calls: [],
          replies: [],
          minutes: 0,
          turn_log: [
            %{left: 1, at: DateTime.add(since, -120), calls: []},
            %{left: 0, at: since, calls: []},
            %{left: 0, at: DateTime.add(since, 30), calls: []}
          ]
        }

        checks =
          Score.run(project, %{"parts" => %{"min" => 1}, "uncopied_max" => max}, facts, fn _,
                                                                                           _,
                                                                                           _ ->
            {:error, "offline"}
          end).checks
          |> Map.new(&{&1["check"], &1})

        assert checks["uncopied_max"]["pass"] == pass, label
        refute checks["uncopied_max"]["detail"] =~ "Rejected"

        unless copied? do
          refute checks["parts"]["pass"]
          assert checks["parts"]["detail"] =~ "lid in Sliding"
          assert checks["uncopied_max"]["detail"] =~ "lid in Sliding"
        end
      end
    end

    defp fake_uncopied_draft(project, name, id, at, copied?) do
      alias Clay.Workpad.Drafts
      File.mkdir_p!(project.dir)
      assert {:ok, meta} = Drafts.open(project, name)
      draft = Drafts.project(project, meta)

      assert {:ok, _} =
               Clay.Scene.add_objects(draft, [
                 %{
                   "id" => id,
                   "role" => "part",
                   "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]}
                 }
               ])

      if copied? do
        assert {:ok, _} = Drafts.Copy.copy(project, meta["id"], "main", [id], [])
      end

      assert {:ok, meta} = Drafts.get(project, meta["id"])

      meta =
        Map.merge(meta, %{
          "at" => DateTime.to_iso8601(at),
          "touched" => DateTime.to_iso8601(at)
        })

      File.write!(Clay.Project.path(draft, "draft.json"), Jason.encode!(meta))
    end

    @tag spec: "clay.drafting_rule.new_designs_go_through_a_draft"
    test "rule keys validate and scenarios require the intended copies", %{tmp: tmp} do
      assert Scenario.defaults()["uncopied_max"] == 0
      assert {:ok, lids} = Scenario.load("priv/eval/two_lid_drafts.json", File.cwd!())
      assert length(lids.turns) == 3
      assert lids.expect["copies_into_main"] == %{"min" => 2}
      assert lids.expect["tweak_through_draft"]
      assert {:ok, tweak} = Scenario.load("priv/eval/tweak_one_number.json", File.cwd!())
      assert tweak.expect["tool_calls_max"] == 7
      assert tweak.expect["copy_only_named"]
      assert tweak.expect["max_minutes"] == 3
      assert {:ok, vial} = Scenario.load("priv/eval/vial_case_drafted.json", File.cwd!())
      assert vial.expect["drafts_opened"] == %{"min" => 1}
      assert vial.expect["main_untouched_until_copy"]

      for {key, value, valid?} <- [
            {"tweak_through_draft", true, true},
            {"tweak_through_draft", "true", false},
            {"main_refusals_max", 0, true},
            {"main_refusals_max", -1, false},
            {"tool_calls_max", 7, true},
            {"tool_calls_max", "7", false},
            {"uncopied_max", false, true},
            {"uncopied_max", nil, false}
          ] do
        result =
          Scenario.load(
            scenario_file(tmp, "rule_keys", Map.put(@minimal, "expect", %{key => value})),
            tmp
          )

        assert match?({:ok, _}, result) == valid?, key
      end
    end
  end

  describe "Scenario.load/2" do
    test "reports missing files and invalid JSON with the scenario filename", %{tmp: tmp} do
      assert {:error, "missing.json: no such file or directory"} =
               Scenario.load(Path.join(tmp, "missing.json"), tmp)

      path = Path.join(tmp, "x.json")
      File.write!(path, "[]")
      assert {:error, "x.json: expected a JSON object"} = Scenario.load(path, tmp)
      File.write!(path, "{broken")
      assert {:error, "x.json: " <> reason} = Scenario.load(path, tmp)
      assert reason =~ "unexpected byte"
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "sheet expectations validate booleans and counts and load the vial scenario", %{tmp: tmp} do
      expect = %{"sheet_before_model" => true, "sheets_on_tweaks_max" => 0}
      map = Map.put(@minimal, "expect", expect)
      assert {:ok, scenario} = Scenario.load(scenario_file(tmp, "sheets", map), tmp)
      assert scenario.expect == Map.merge(Scenario.defaults(), expect)

      assert {:ok, vial} = Scenario.load("priv/eval/vial_case_drafted.json", File.cwd!())
      assert Map.take(vial.expect, Map.keys(expect)) == expect

      for {key, value} <- [
            {"sheet_before_model", "true"},
            {"sheet_before_model", 1},
            {"sheet_before_model", nil},
            {"sheets_on_tweaks_max", -1},
            {"sheets_on_tweaks_max", 0.5},
            {"sheets_on_tweaks_max", "0"},
            {"sheets_on_tweaks_max", nil}
          ] do
        invalid = put_in(map, ["expect", key], value)

        assert {:error, message} =
                 Scenario.load(scenario_file(tmp, "invalid_sheets", invalid), tmp)

        assert message =~ key
      end

      for expect <- [
            %{"sheet_before_model" => false, "sheets_on_tweaks_max" => false},
            %{"sheet_before_model" => true, "sheets_on_tweaks_max" => 2}
          ] do
        assert {:ok, _} =
                 Scenario.load(
                   scenario_file(tmp, "sheet_options", Map.put(map, "expect", expect)),
                   tmp
                 )
      end
    end

    @tag spec: "clay.drafting_notes.useful_volume"
    test "note expectations validate ranges and counts without changing reply defaults", %{
      tmp: tmp
    } do
      expect = %{"notes_posted" => %{"min" => 2, "max" => 12}, "notes_on_tweaks_max" => 1}
      map = Map.put(@minimal, "expect", expect)
      assert {:ok, scenario} = Scenario.load(scenario_file(tmp, "notes", map), tmp)
      assert scenario.expect == Map.merge(Scenario.defaults(), expect)
      assert {:ok, vial} = Scenario.load("priv/eval/vial_case_drafted.json", File.cwd!())
      assert vial.expect["notes_posted"] == expect["notes_posted"]
      assert vial.expect["notes_on_tweaks_max"] == 1
      assert vial.expect["reply_words_max"] == Scenario.defaults()["reply_words_max"]
      assert vial.expect["reply_sentences_max"] == Scenario.defaults()["reply_sentences_max"]
      assert length(vial.turns) == 2

      for {key, value} <- [
            {"notes_posted", -1},
            {"notes_posted", %{"min" => 2}},
            {"notes_posted", %{"min" => -1, "max" => 12}},
            {"notes_posted", %{"min" => 12, "max" => 2}},
            {"notes_posted", %{"min" => 2, "max" => "12"}},
            {"notes_posted", %{"min" => 2, "max" => 12, "typo" => 1}},
            {"notes_on_tweaks_max", -1},
            {"notes_on_tweaks_max", "1"}
          ] do
        invalid = put_in(map, ["expect", key], value)
        assert {:error, message} = Scenario.load(scenario_file(tmp, "invalid", invalid), tmp)
        assert message =~ key
      end

      for expect <- [
            %{"notes_posted" => false, "notes_on_tweaks_max" => false},
            %{"notes_posted" => %{"min" => 0, "max" => 0}, "notes_on_tweaks_max" => 0}
          ] do
        assert {:ok, _} =
                 Scenario.load(scenario_file(tmp, "zero", Map.put(map, "expect", expect)), tmp)
      end
    end

    test "fills defaults and resolves media against the root", %{tmp: tmp} do
      File.write!(Path.join(tmp, "photo.jpg"), "jpeg")
      map = Map.put(@minimal, "setup", %{"media" => ["photo.jpg"]})
      path = scenario_file(Path.join(tmp, "s"), "cube", map)

      assert {:ok, s} = Scenario.load(path, tmp)
      assert %Scenario{name: "cube", title: "cube", max_turns: 6, answers: []} = s
      assert s.setup["media"] == [Path.join(tmp, "photo.jpg")]
      # docs/AGENT.md's reply contract holds unless a scenario says otherwise.
      assert s.expect == Map.put(Scenario.defaults(), "parts", %{"min" => 1})

      assert %{"reply_words_max" => 60, "prose_questions_max" => 0, "progress_notes_max" => 1} =
               s.expect
    end

    test "a scenario can change a default or turn it off", %{tmp: tmp} do
      map = put_in(@minimal, ["expect", "reply_words_max"], 90)
      map = put_in(map, ["expect", "tool_errors_max"], false)
      {:ok, s} = Scenario.load(scenario_file(tmp, "loose", map), tmp)

      assert %{"reply_words_max" => 90, "tool_errors_max" => false, "hidden_cuts_max" => 0} =
               s.expect
    end

    test "reports every problem at once, typos included", %{tmp: tmp} do
      map = %{
        "turns" => ["one", "two", "three"],
        "max_turns" => 2,
        "answers" => [
          %{"when" => "(unclosed", "reply" => "x"},
          %{"when" => "*", "reply" => "option:0"}
        ],
        "setup" => %{"media" => ["missing.jpg"]},
        "expect" => %{
          "watertigth" => true,
          "fit" => "fine",
          "printable" => %{"max_islands" => -1},
          "held" => %{"max_proud_mm" => "5", "except" => "drill"},
          "thin_walls" => %{"min_mm" => 0},
          "fixture_params" => %{"tape" => %{"depth" => [45]}},
          "prose_questions_max" => -1,
          "reply_sentences_max" => 0,
          "trace_truth" => %{"max_play_mm" => 4}
        }
      }

      assert {:error, msg} = Scenario.load(scenario_file(tmp, "bad", map), tmp)

      for part <- [
            "max_turns (2) is less than the 3 scripted turns",
            ~s|answers[1] when "(unclosed" isn't a regex|,
            ~s|answers[2] reply "option:0"|,
            "setup.media: no file missing.jpg",
            "unknown expect keys: watertigth",
            ~s|expect.fit must be "ok"|,
            "expect.printable.max_islands must be a count",
            "expect.held.max_proud_mm must be mm",
            "expect.held.except must be a list of names",
            "expect.thin_walls.min_mm must be mm above 0",
            "expect.fixture_params.tape.depth must be [value, tolerance]",
            "expect.prose_questions_max must be a count",
            "expect.reply_sentences_max must be a positive number",
            "expect.trace_truth needs a setup.synth_mat or setup.synth3d_mat photo"
          ],
          do: assert(msg =~ part, "#{inspect(part)} not in: #{msg}")
    end

    test "checks the assembly keys and the starting files", %{tmp: tmp} do
      map = %{
        "turns" => ["one"],
        "setup" => %{
          "files" => %{"box.scad" => "missing.scad", "../out.scad" => "missing.scad"},
          "scene" => %{"objects" => [], "joints" => %{}}
        },
        "expect" => %{
          "joints_cover_parts" => "yes",
          "joint_types" => ["slide", "zipper"],
          "assembly_errors" => -1,
          "hardware" => %{"bom_min" => 1, "fastners_ok" => true},
          "export" => "maybe",
          "guide" => "done"
        }
      }

      assert {:error, msg} = Scenario.load(scenario_file(tmp, "asm", map), tmp)

      for part <- [
            "setup.files: no file missing.scad",
            "setup.files: ../out.scad must stay in the project",
            "setup.scene.joints must be a list of joints",
            "expect.joints_cover_parts must be true or false",
            "expect.joint_types must be a list of joint types",
            "expect.assembly_errors must be a count",
            "unknown expect.hardware keys: fastners_ok",
            ~s|expect.export must be "offered" or "done"|
          ],
          do: assert(msg =~ part, "#{inspect(part)} not in: #{msg}")

      refute msg =~ "expect.guide"
    end

    test "a mat photo is one of synth_mat and synth3d_mat, with a seed", %{tmp: tmp} do
      map = Map.put(@minimal, "setup", %{"synth_mat" => %{"seed" => 1}, "synth3d_mat" => %{}})
      assert {:error, msg} = Scenario.load(scenario_file(tmp, "mats", map), tmp)
      assert msg =~ "one mat photo at a time"
      assert msg =~ ~s|setup.synth3d_mat must be {"seed": <integer>, ...}|
    end

    test "rejects a file without turns, and a name that isn't the file's", %{tmp: tmp} do
      path = scenario_file(tmp, "cube", %{"name" => "other", "expect" => %{}})
      assert {:error, msg} = Scenario.load(path, tmp)
      assert msg =~ "turns must be a list"
      assert msg =~ ~s|name "other" isn't the file's (cube)|
    end

    test "load_all names a scenario that doesn't exist", %{tmp: tmp} do
      scenario_file(tmp, "cube", @minimal)
      assert {:ok, [%Scenario{name: "cube"}]} = Scenario.load_all(tmp, nil, tmp)
      assert {:error, msg} = Scenario.load_all(tmp, ["cube", "drill"], tmp)
      assert msg =~ "No scenario drill"
    end
  end

  describe "Scenario.answer/2" do
    setup %{tmp: tmp} do
      answers = [
        %{"when" => "thick|DEPTH", "reply" => "45 mm"},
        %{"when" => "lock", "reply" => "option:2"},
        %{"when" => "colour", "reply" => "option:9"},
        %{"when" => "*", "reply" => "first"}
      ]

      path = scenario_file(tmp, "q", Map.put(@minimal, "answers", answers))
      {:ok, scenario} = Scenario.load(path, tmp)
      %{scenario: scenario}
    end

    test "the first rule whose regex matches, case-insensitively", %{scenario: s} do
      q = %{"text" => "What depth should the pocket be?", "options" => ["40 mm", "50 mm"]}
      assert {"45 mm", ~s|when "thick\|DEPTH"|} = Scenario.answer(s, q)
    end

    test "option:<n> and first send an option's label, pictures too", %{scenario: s} do
      options = [
        %{"label" => "Tongue", "image" => "a.png"},
        %{"label" => "Screws", "image" => "b.png"}
      ]

      assert {"Screws", _} = Scenario.answer(s, %{"text" => "Which lock?", "options" => options})
      assert {"Tongue", _} = Scenario.answer(s, %{"text" => "Magnets?", "options" => options})
    end

    test "an option that isn't there sends the first", %{scenario: s} do
      assert {"Red", rule} =
               Scenario.answer(s, %{"text" => "Which colour?", "options" => ["Red", "Blue"]})

      assert rule =~ "no such option"
    end

    test "with no rule matching, the first option", %{tmp: tmp} do
      {:ok, s} = Scenario.load(scenario_file(tmp, "plain", @minimal), tmp)

      assert {"A", "no rule matched: the first option"} =
               Scenario.answer(s, %{"text" => "?", "options" => ["A", "B"]})
    end
  end

  describe "the scenarios in priv/eval" do
    setup do
      scenarios =
        case :persistent_term.get({__MODULE__, :priv_eval_scenarios}, :miss) do
          :miss ->
            root = Path.expand("../../..", __DIR__)
            {:ok, all} = Scenario.load_all(Path.join(root, "priv/eval"), nil, root)
            loaded = Map.new(all, &{&1.name, &1})
            :persistent_term.put({__MODULE__, :priv_eval_scenarios}, loaded)
            loaded

          loaded ->
            loaded
        end

      %{scenarios: scenarios}
    end

    defp reply(scenarios, name, text, options \\ ["A", "B"]),
      do: scenarios[name] |> Scenario.answer(%{"text" => text, "options" => options}) |> elem(0)

    test "all load, and the mat scenarios draw thick tools", %{scenarios: scenarios} do
      assert map_size(scenarios) >= 12

      for name <- ~w(drill_and_battery pegboard_pliers thick_mat_board tape_45_proud_check),
          do: assert(scenarios[name], "no scenario #{name}")

      for name <- ~w(chisels_board thick_mat_board) do
        assert %{"seed" => _, "tools" => [_, _, _]} = scenarios[name].setup["synth3d_mat"]
        assert %{"max_play_mm" => _} = scenarios[name].expect["trace_truth"]
      end
    end

    test "tape_on_cleat answers the size before the clip, with the clip", %{scenarios: s} do
      size =
        reply(
          s,
          "tape_on_cleat",
          "What are your tape's case length × thickness × height in mm, excluding the belt clip, and is the clip attached?"
        )

      assert size =~ "45 mm thick without the clip"
      assert size =~ "belt clip"

      assert reply(
               s,
               "tape_on_cleat",
               "The lock means it slides on from a rail end. Can you reach one?"
             ) =~
               "rail end"

      assert reply(s, "tape_on_cleat", "Lock tongue or two screws?") == "Lock tongue."

      assert reply(s, "tape_on_cleat", "How far does the clip stick out from the case?") =~
               "4.5 mm"

      assert reply(s, "tape_on_cleat", "Does it have a belt clip?") == "Yes, it has a belt clip."
    end

    test "gridfinity_bits and pliers_drawer answer mat questions, not every word with mat in it",
         %{scenarios: s} do
      for name <- ~w(gridfinity_bits pliers_drawer) do
        assert reply(s, name, "Trace them on the Clay mat instead?") =~ "No photo"
        assert reply(s, name, "Should I work from a photo?") =~ "No photo"
        assert reply(s, name, "Keep this format automatically?", ["Keep", "Change"]) == "Keep"
      end
    end

    test "chisels_board prints as is rather than wait for a new photo", %{scenarios: s} do
      assert reply(
               s,
               "chisels_board",
               "The chisel pockets are loose on one side because of the camera angle. Retake the photo?",
               ["I'll retake it", "Keep these pockets"]
             ) == "Print as is."

      assert reply(s, "chisels_board", "How thick is each tool, and is it that thick all along?") =~
               "19 mm thick all along"
    end
  end

  describe "Talk" do
    # Verbatim command strings from all 36 bounce1 shell calls, including the mixed-quote wrappers.
    @recorded_shell_commands [
      {"Bash",
       "ls -la . .clay 2>/dev/null | head -50; for f in *.scad; do echo \"--- $f\"; cat \"$f\"; done",
       false},
      {"Bash",
       "which openscad; echo \"OPENSCADPATH=$OPENSCADPATH\"; ls /Applications | grep -i -E 'openscad' ; cat .clay/project.json",
       false},
      {"Bash",
       "mkdir -p /tmp/s4probe && cd /tmp/s4probe && cat > probe.scad <<'EOF'\ninclude <BOSL2/std.scad>\ninclude <compliant/compliant.scad>\necho(hinge=cp_hinge_in_place());\necho(clip=cp_clip());\necho(hook=cp_hook());\necho(pin=cp_snap_pin());\ncube(1);\nEOF\nopenscad -o probe.stl probe.scad 2>&1 | grep -E 'ECHO|ERROR|WARNING' | head -30\ncat > hinge.scad <<'EOF'\ninclude <BOSL2/std.scad>\ninclude <compliant/compliant.scad>\ncp_hinge_in_place(cp_hinge_in_place());\nEOF\nopenscad -o hinge.stl hinge.scad 2>&1 | grep -E 'ECHO|ERROR|WARNING|Volumes|Simple|Facets' | head; python3 - <<'EOF'\nimport re\npts=[tuple(map(float,m)) for m in re.findall(r'vertex\\s+(\\S+)\\s+(\\S+)\\s+(\\S+)',open('/tmp/s4probe/hinge.stl').read())]\nprint(len(pts),[ (min(p[i] for p in pts),max(p[i] for p in pts)) for i in range(3)])\nEOF",
       false},
      {"Bash",
       "mkdir -p /tmp/s4probe && cd /tmp/s4probe && openscad --version 2>&1 | head -1; P=\"/home/maker/clay/tmp/workspace/s4_bounce1_claude_hinged_case\"; grep -c negative \"$P/.clay/clay.scad\"; sed -n '/_clay_negatives = /,/];/p' \"$P/.clay/clay.scad\" | head -12; cat > swing.scad <<EOF\ninclude <$P/s4_bounce1_claude_hinged_case.scad>\npart = \"none\";\nth = 0;\nintersection() {\n  base();\n  translate([0, ay, pz]) rotate([th, 0, 0]) translate([0, -ay, -pz]) lid();\n}\nEOF\nBACK=\"\"; openscad --help 2>&1 | grep -q -- '--backend' && BACK=\"--backend=manifold\"\nrun() { out=$(openscad $BACK -D th=$1 -o /tmp/s4probe/s$1.stl swing.scad 2>&1 | grep -E 'empty|Simple|Volumes|Facets|ERROR' | tr '\\n' ' '); echo \"theta $1: $out\"; }\nfor t in 0 2 5 10 20 30 45 60 75 90 105 120 135 150 165 175 178 180; do run $t & done; wait",
       false},
      {"Bash",
       "cd /tmp/s4probe && BACK=\"\"; openscad --help 2>&1 | grep -q -- '--backend' && BACK=\"--backend=manifold\"\nrun() { out=$(openscad $BACK -D th=$1 -o /tmp/s4probe/s$1.stl swing.scad 2>&1 | grep -E 'empty|Simple|Volumes|Facets|ERROR' | tr '\\n' ' '); echo \"theta $1: $out\"; }\nfor t in 0 2 5 10 20 30 45 60 75 90 105 120 135 150 165 175 178 180; do run $t & done; wait",
       false},
      {"shell", "/bin/zsh -c \"echo 'Design vial case'\n git status\"", false},
      {"shell", "/bin/zsh -c \"echo 'Waiting for vial layout choice'\"", false},
      {"shell", "/bin/zsh -c \"echo 'Set vial case wall thickness'\"", false},
      {"shell", "/bin/zsh -c \"echo 'Waiting for vial layout choice'\"", false},
      {"shell", "/bin/zsh -c \"echo 'Design vial case'\ngit status\"", false},
      {"shell", "/bin/zsh -c 'cat s4_bounce1_codex_complete_case.scad'", false},
      {"shell", "/bin/zsh -c \"echo 'Waiting for vial layout choice'\"", false},
      {"shell", "/bin/zsh -c \"echo 'Finish hinged vial case'\"", false},
      {"shell", "/bin/zsh -c \"rg --files -g '*.scad' -g '*.json' .clay | head -40\"", false},
      {"shell",
       "/bin/zsh -c \"cat > case_geometry.scad <<'EOF'\ninclude <BOSL2/std.scad>\ninclude <BOSL2/hinges.scad>\ninclude <compliant/compliant.scad>\ninclude <.clay/clay.scad>\n/* [Case] */\n// Width across six vials\nwidth = 118; // [118:1:140]\n// Pocket body depth\npocket_depth = 45; // [45:1:55]\n// Pocket rim height\nheight = 20.6; // [20.6:0.2:24]\n// Lid and hinge leaf thickness\nlid_t = 3; // [3:0.2:4]\n// Rear hinge shelf depth\nshelf = 11; // [11:1:15]\n// Space between open leaves\nleaf_gap = 0.4; // [0.4:0.05:0.6]\n// Front latch boss width\nboss_w = 12; // [10:1:18]\n// Front latch boss depth\nboss_d = 10; // [8:1:12]\n/* [Hidden] */\n\"'$fa=4; $fs=0.4;\n$slop=clay_fit(\"slop\");\nD=pocket_depth+shelf;\naxis_z=(height+0.4+lid_t)/2;\naxis_y=D+leaf_gap/2;\nP=cp_clip();\nmodule rounded(w,d,h) linear_extrude(h) translate([2,2]) offset(r=2) square([w-4,d-4]);\nmodule hinge(inner) knuckle_hinge(length=90,segs=9,offset=axis_z-lid_t,inner=inner,in_place=true,knuckle_diam=6,pin_diam=3.5,clearance=leaf_gap/2,gap=.3,seg_ratio=1/3,round_bot=.5);\nmodule base_shape(){\n difference(){\n union(){\n rounded(width,pocket_depth,height);\n translate([0,pocket_depth-2,0]) cube([width,shelf+2,lid_t]);\n translate([width/2,D,lid_t]) rotate([0,0,90]) orient(UP,-90) hinge(false);\n translate([width/2-boss_w/2,-boss_d,0]) cube([boss_w,boss_d+2,axis_z]);\n }\n for(i=[1:6]) clay_negative(str(\"vial_\",i));\n cp_clip_slot(P,at=[width/2,-boss_d/2,axis_z],rot=[180,0,0]);\n }\n}\nmodule lid_shape(){\n difference(){\n union(){\n translate([0,D+leaf_gap,0]) rounded(width,D,lid_t);\n translate([width/2,D+leaf_gap,lid_t]) rotate([0,0,90]) orient(UP,90) hinge(true);\n translate([width/2-boss_w/2,2*D+leaf_gap-2,0]) cube([boss_w,boss_d+2,axis_z]);\n }\n cp_clip_slot(P,at=[width/2,2*D+leaf_gap+boss_d/2,axis_z],rot=[180,0,0]);\n }\n}\nEOF'",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad'\ns=open(p).read().replace('orient(UP,-90)','rotate([0,0,-90])').replace('orient(UP,90)','rotate([0,0,90])')\nopen(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('P=cp_clip();','P=cp_clip(depth=13);').replace('height = 20.6;','height = 26.6;');open(p,'w').write(s)\np='latch.scad';s=open(p).read().replace('P=cp_clip();','P=cp_clip(depth=13);');open(p,'w').write(s)\np='s4_bounce1_codex_complete_case.scad';s=open(p).read();open(p,'w').write('include <.clay/clay.scad>\\\\n'+s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\nfor p in ['case_geometry.scad','latch.scad']:\n s=open(p).read().replace('cp_clip(depth=13)','cp_clip(depth=13, ret=60)').replace('height = 26.6;','height = 24.6;');open(p,'w').write(s)\nPY\"",
       true},
      {"shell", "/bin/zsh -c \"rg --files .clay/out | rg 'assembly|joint'\"", false},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\nfor p in ['case_geometry.scad','latch.scad']:\n s=open(p).read().replace('cp_clip(depth=13, ret=60)','cp_clip(depth=13, bend=0.45, t=1.2, ret=75)');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\nfor p in ['case_geometry.scad','latch.scad']:\n s=open(p).read().replace('cp_clip(depth=13, bend=0.45, t=1.2, ret=75)','cp_clip(depth=13, bend=0.4, ret=65)').replace('height = 24.6;','height = 25.6;');open(p,'w').write(s)\nPY\"",
       true},
      {"shell", "/bin/zsh -c 'cat .clay/scene.json'", false},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\nfor p in ['case_geometry.scad','latch.scad']:\n s=open(p).read().replace('cp_clip(depth=13, bend=0.4, ret=65)','cp_clip(depth=13, bend=0.4, ret=65, width=8)');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\nfor p in ['case_geometry.scad','latch.scad']:\n s=open(p).read().replace(', width=8','').replace('shelf = 11;','shelf = 16;').replace('2*D+leaf_gap-2,0]) cube([boss_w,boss_d+2,axis_z])','2*D+leaf_gap,0]) cube([boss_w,boss_d,axis_z])');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('boss_d = 10;','boss_d = 14;').replace('-boss_d/2','-(boss_d-5)').replace('translate([width/2-boss_w/2,2*D+leaf_gap,0]) cube([boss_w,boss_d,axis_z]);','translate([width/2-boss_w/2,2*D+leaf_gap+4,0]) cube([boss_w,boss_d-4,axis_z]);\\\\n translate([width/2-boss_w/2,2*D+leaf_gap-1,0]) cube([boss_w,6,lid_t]);').replace('cp_clip_slot(P,at=[width/2,2*D+leaf_gap+boss_d/2,axis_z],rot=[180,0,0]);','for(dy=[-1,1]) cp_clip_slot(P,at=[width/2,2*D+leaf_gap+boss_d-5+dy,axis_z],rot=[180,0,0]);')\nopen(p,'w').write(s)\np='s4_bounce1_codex_complete_case.scad';s=open(p).read().replace('-boss_d/2','-(boss_d-5)');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('in_place=true','in_place=false').replace('pin_diam=3.5','pin_diam=3');s=s.replace('P=cp_clip(depth=13, bend=0.4, ret=65);','P=cp_clip(depth=13, bend=0.4, ret=65);\\\\nH=cp_hook();');s=s.replace('translate([0,pocket_depth-2,0]) cube([width,shelf+2,lid_t]);','translate([0,pocket_depth-2,0]) cube([width,shelf+2,lid_t]);\\\\n translate([width/2-45,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=2.7,h=90);');s=s.replace('for(dy=[-1,1]) cp_clip_slot(P,at=[width/2,2*D+leaf_gap+boss_d-5+dy,axis_z],rot=[180,0,0]);','cp_hook_window(H,at=[width/2,2*D+leaf_gap+boss_d-5,axis_z],rot=[180,0,0]);');open(p,'w').write(s)\np='latch.scad';open(p,'w').write('''include <compliant/compliant.scad>\ninclude <.clay/clay.scad>\n/* [Hidden] */\nP=cp_clip(depth=13, bend=0.4, ret=65);\nH=cp_hook();\necho(H);\nintersection(){cp_clip_connector(P);translate([-10,-10,-20]) cube([20,20,21]);}\ncp_hook(H);\n''')\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read();s=s.replace('translate([width/2-45,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=2.7,h=90);','translate([width/2-45,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=2.7,h=90);\\\\n for(x=[21,40,59,78,97]) translate([x-5,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=3.8,h=10);');s=s.replace('cp_clip_slot(P,at=[width/2,-(boss_d-5),axis_z],rot=[180,0,0]);','');s=s.replace('translate([width/2-boss_w/2,2*D+leaf_gap+4,0]) cube([boss_w,boss_d-4,axis_z]);','translate([width/2,2*D+leaf_gap+4,0]) cube([2.4,boss_d-4,axis_z]);');open(p,'w').write(s)\np='latch.scad';open(p,'w').write('''include <compliant/compliant.scad>\ninclude <.clay/clay.scad>\n/* [Hidden] */\nH=cp_hook();\ncp_hook(H);\n''')\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('cube([boss_w,boss_d+2,axis_z]);','cube([boss_w,boss_d+2,axis_z-2.5]);').replace('boss_d-5,axis_z],rot=[180,0,0]','boss_d-5,axis_z+0.5],rot=[180,0,0]');open(p,'w').write(s)\np='s4_bounce1_codex_complete_case.scad';s=open(p).read().replace('-(boss_d-5),axis_z]','-(boss_d-5),axis_z-0.5]');open(p,'w').write(s)\np='latch.scad';s=open(p).read()+'\\\\ntranslate([-3,-3,-2]) cube([4,6,2]);\\\\n';open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('H=cp_hook();','H=cp_hook(ret=60);').replace('in_place=false','in_place=true');s=s.replace(' translate([width/2-45,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=2.7,h=90);\\\\n for(x=[21,40,59,78,97]) translate([x-5,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=3.8,h=10);','');s=s.replace('translate([width/2,D,lid_t]) rotate([0,0,90]) rotate([0,0,-90]) hinge(false);','assigned_hinge(false);').replace('translate([width/2,D+leaf_gap,lid_t]) rotate([0,0,90]) rotate([0,0,90]) hinge(true);','assigned_hinge(true);');s+='''\nmodule raw_hinge(inner){\n translate([width/2,D+(inner?leaf_gap:0),lid_t]) rotate([0,0,inner?180:0]) hinge(inner);\n}\nmodule core_mask(){translate([width/2-46,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=3.2,h=92);}\nmodule assigned_hinge(inner){\n difference(){raw_hinge(inner);core_mask();}\n intersection(){raw_hinge(\"'!inner);core_mask();}\n}\n'\"''';open(p,'w').write(s)\np='latch.scad';s=open(p).read().replace('H=cp_hook();','H=cp_hook(ret=60);');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('height = 25.6;','height = 20.6;').replace('lid_t = 3;','lid_t = 6.4;').replace('axis_z=(height+0.4+lid_t)/2;','axis_z=2*lid_t+1.2;').replace('knuckle_diam=6,pin_diam=3','knuckle_diam=2*lid_t,pin_diam=2*lid_t-3');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('lid_t = 6.4;','lid_t = 3;').replace('axis_z=2*lid_t+1.2;','axis_z=14.5;').replace('offset=axis_z-lid_t','offset=4.2').replace('knuckle_diam=2*lid_t,pin_diam=2*lid_t-3','knuckle_diam=6,pin_diam=3').replace('assigned_hinge(false);','raw_hinge(false);').replace('assigned_hinge(true);','raw_hinge(true);').replace('cube([width,shelf+2,lid_t]);','cube([width,shelf+2,axis_z-4.2]);').replace('D+(inner?leaf_gap:0),lid_t]','D+(inner?leaf_gap:0),axis_z-4.2]');s=s.replace('translate([0,D+leaf_gap,0]) rounded(width,D,lid_t);','''translate([0,D+leaf_gap,0]) rounded(width,D,lid_t);\n translate([0,D+leaf_gap,0]) cube([width,shelf,axis_z-4.2]);\n difference(){translate([0,D+leaf_gap,0]) rounded(width,D,8);translate([2,D+leaf_gap-1,-1]) cube([width-4,D-1,10]);}''');open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read();start=s.index('module raw_hinge(inner)');s=s[:start]+'''module raw_hinge(inner){\n translate([width/2,D+(inner?leaf_gap+5:-5),axis_z-7.2]) rotate([0,0,90])\n cuboid([10,width,3],anchor=BOT)\n position(TOP+(inner?LEFT:RIGHT)) orient(UP,inner?90:-90) hinge(inner);\n}\n''';open(p,'w').write(s)\nPY\"",
       true},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('in_place=true','in_place=false');s=s.replace('raw_hinge(false);','''raw_hinge(false);\n translate([14,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=2.7,h=90);\n for(x=[21,40,59,78,97]) translate([x-5,axis_y,axis_z]) rotate([0,90,0]) cylinder(d=3.8,h=10);''');open(p,'w').write(s)\nPY\"",
       true},
      {"shell", "/bin/zsh -c \"echo 'Waiting for hinge test decision'\"", false},
      {"shell",
       "/bin/zsh -c \"echo 'Set case walls to 2 mm'\ncat case_geometry.scad s4_bounce1_codex_complete_case.scad lid.scad\"",
       false},
      {"shell",
       "/bin/zsh -c \"python3 - <<'PY'\np='case_geometry.scad';s=open(p).read().replace('// Width across six vials\\\\nwidth = 118; // [118:1:140]','// Case walls and pocket dividers\\\\nwall = 2; // [1.2:0.2:4]').replace('// Pocket body depth\\\\npocket_depth = 45; // [45:1:55]','').replace('lid_t = 3; // [3:0.2:4]','lid_t = 2; // [1.2:0.2:4]').replace('shelf = 16; // [11:1:15]','shelf = 16.4; // [11:0.2:20]').replace('boss_d = 14; // [8:1:12]','boss_d = 14; // [8:1:16]');s=s.replace('D=pocket_depth+shelf;','pocket_d=17.6;\\\\npocket_l=40.6;\\\\npitch=pocket_d+wall;\\\\nwidth=6*pocket_d+7*wall;\\\\npocket_depth=pocket_l+2*wall;\\\\nD=pocket_depth+shelf;');s=s.replace('translate([14,axis_y,axis_z])','translate([width/2-45,axis_y,axis_z])').replace('for(x=[21,40,59,78,97]) translate([x-5,axis_y,axis_z])','for(dx=[-38,-19,0,19,38]) translate([width/2+dx-5,axis_y,axis_z])');s=s.replace('translate([2,D+leaf_gap-1,-1]) cube([width-4,D-1,10])','translate([wall,D+leaf_gap-1,-1]) cube([width-2*wall,D-wall+1,10])');open(p,'w').write(s)\np='s4_bounce1_codex_complete_case.scad';s=open(p).read().replace('[11.5+i*19,2.5,10.8]','[wall+pocket_d/2+i*pitch,wall+0.3,10.8]');open(p,'w').write(s)\nPY\"",
       true}
    ]

    # final/ did not save stdout. These are verbatim scripts from its six native argv records.
    @final_rollout_scripts [
      {"cat s4_final_codex_hinged_case.scad", false},
      {"python3 - <<'PY'\nfrom pathlib import Path\np=Path('s4_final_codex_hinged_case.scad')\ns=p.read_text().replace('/* [Hidden] */','// Opening stop angle\\nopen_angle = 110; // [100:1:120]\\n// Stop width\\nstop_width = 8; // [6:1:12]\\n// Stop rear edge\\nstop_back = 43.5; // [43:0.5:46]\\n/* [Hidden] */')\ns=s.replace('difference(){','module opening_stop() {\\n function top(y) = hinge_z + tan(180-open_angle)*(y-hinge_y) - barrel_r/cos(180-open_angle);\\n translate([(length-stop_width)/2,0,0]) rotate([0,90,0]) linear_extrude(stop_width)\\n polygon([[0,depth-1],[0,stop_back],[-top(stop_back),stop_back],[-top(42),42],[-10,depth-1]]);\\n}\\ndifference(){')\ns=s.replace('ear(40,8);}', 'ear(40,8);opening_stop();}')\np.write_text(s)\np=Path('lid.scad');p.write_text(p.read_text().replace('thickness=2;', 'thickness=5;').replace('[1.6:0.2:4]', '[2:0.2:6]'))\nPY",
       true},
      {"python3 - <<'PY'\nfrom pathlib import Path\np=Path('s4_final_codex_hinged_case.scad'); s=p.read_text().replace('[-top(42),42],[-10,depth-1]', '[-top(42),42],[-2,42],[-2,depth-1]');p.write_text(s)\nPY",
       true},
      {"rg -n 'hinge_pin|3.05|3.25|2.9|tolerance|pin' .clay/clay.scad", false},
      {"python3 - <<'PY'\nfrom pathlib import Path\np=Path('s4_final_codex_hinged_case.scad');s=p.read_text().replace('depth = 35','depth = 36').replace('hinge_y = 38','hinge_y = 39').replace('stop_back = 43.5','stop_back = 45').replace('[2.75,25.5,9.5]','[2.75,26.5,9.5]').replace('[-hinge_z+barrel_r,hinge_y],[-hinge_z,hinge_y]','[-hinge_z+barrel_r,hinge_y+barrel_r],[-hinge_z,hinge_y+barrel_r]').replace('[-top(stop_back),stop_back],[-top(42),42],[-2,42]','[-top(43),stop_back],[-top(43),43],[-2,43]');p.write_text(s)\np=Path('lid.scad');s=p.read_text().replace('depth=35','depth=36').replace('hinge_y=38','hinge_y=39');p.write_text(s)\nPY",
       true},
      {"python3 - <<'PY'\nfrom pathlib import Path\np=Path('lid.scad');s=p.read_text().replace('translate([16.4,hinge_y,hinge_z])', '''translate([16.4,0,0]) rotate([0,90,0]) linear_extrude(23.2)\n polygon([[-hinge_z,hinge_y],[-hinge_z-barrel_r,hinge_y],[-hinge_z-barrel_r,hinge_y+barrel_r*(sqrt(2)-1)],[-hinge_z-barrel_r/sqrt(2),hinge_y+barrel_r/sqrt(2)],[-hinge_z,hinge_y+barrel_r/sqrt(2)]]);\n translate([16.4,hinge_y,hinge_z])''');p.write_text(s)\nPY",
       true}
    ]

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "a refused draw_sheet does not count as drawing first", %{tmp: tmp} do
      refused = call("draw_sheet", %{}, error: true)
      turns = [%{left: 1, calls: [refused, call("new_part")]}]
      refute sheet_checks(tmp, turns)["sheet_before_model"]["pass"]

      turns = [%{left: 1, calls: [refused, call("draw_sheet"), call("new_part")]}]
      assert sheet_checks(tmp, turns)["sheet_before_model"]["pass"]

      turns = turns ++ [%{left: 0, calls: [refused]}]
      assert sheet_checks(tmp, turns)["sheets_on_tweaks_max"]["pass"]

      turns = turns ++ [%{left: 0, calls: [call("draw_sheet")]}]
      refute sheet_checks(tmp, turns)["sheets_on_tweaks_max"]["pass"]
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "a note posted before the sheet fails the first-item rule", %{tmp: tmp} do
      posted = call("post_note", %{}, result: Clay.Workpad.posted())
      turns = [%{left: 1, calls: [posted, call("draw_sheet"), call("new_part")]}]
      refute sheet_checks(tmp, turns)["sheet_before_model"]["pass"]

      for note <- [
            %{posted | "error" => true},
            %{posted | "result" => "Not posted: this turn already has 30 notes. Keep working."}
          ] do
        turns = [%{left: 1, calls: [note, call("draw_sheet"), posted, call("new_part")]}]
        assert sheet_checks(tmp, turns)["sheet_before_model"]["pass"]
      end
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "only a returned picture before the sheet fails the first-item rule", %{tmp: tmp} do
      for name <- ~w(look render Read), has_image <- [true, false], error <- [true, false] do
        picture = call(name, %{}, has_image: has_image, error: error)

        turns = [
          %{left: 1, calls: [picture]},
          %{left: 1, calls: [call("draw_sheet"), call("new_part")]}
        ]

        assert sheet_checks(tmp, turns)["sheet_before_model"]["pass"] ==
                 (name != "look" or not has_image or error)
      end
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "every captured shell command follows the small write heuristic", %{tmp: tmp} do
      for {name, command, expected} <- @recorded_shell_commands do
        model = call(name, %{"command" => command})
        assert Talk.model_call?(model, tmp) == expected, command
      end

      # Verify Score.run wiring once for one positive and one negative shell command.
      pos = Enum.find(@recorded_shell_commands, &elem(&1, 2))
      neg = Enum.find(@recorded_shell_commands, &(not elem(&1, 2)))

      for {name, command, expected} <- [pos, neg] do
        model = call(name, %{"command" => command})

        assert sheet_checks(tmp, [
                 %{left: 1, calls: [model, call("draw_sheet"), call("new_part")]}
               ])["sheet_before_model"]["pass"] == not expected,
               command

        assert sheet_checks(tmp, [%{left: 1, calls: [call("draw_sheet"), model]}])[
                 "sheet_before_model"
               ]["pass"] == expected,
               command
      end

      for {script, expected} <- @final_rollout_scripts do
        assert Talk.model_call?(call("shell", %{"command" => script}), tmp) == expected, script
      end
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "shell write signals and temporary paths stay explicit", %{tmp: tmp} do
      refute Talk.model_call?(call("shell", %{"command" => "tee notes.txt"}), tmp)

      refute Talk.model_call?(
               call("shell", %{"command" => "sed -n 1,5p x.scad | grep -i y"}),
               tmp
             )

      for command <- [
            "cat <<'EOF' > base.scad\ncube(1);\nEOF",
            "tee -a base.scad",
            "sed -i '' 's/1/2/' base.scad",
            "perl -pi -e 's/1/2/' base.scad",
            "cp draft.scad base.scad",
            "mv draft.scad base.scad",
            "Path('base.scad').write_text(s)",
            "Path('base.scad').write_bytes(b)",
            "open('base.scad','w').write(s)",
            "with open('base.scad', 'a') as f: f.write(s)"
          ] do
        for name <- ["Bash", "shell"] do
          assert Talk.model_call?(call(name, %{"command" => command}), tmp), command

          for temp <- [
                "/tmp/probe",
                "/private/tmp/probe",
                "/var/folders/probe",
                "$TMPDIR",
                "mktemp"
              ] do
            refute Talk.model_call?(call(name, %{"command" => "cd #{temp}; " <> command}), tmp),
                   command
          end
        end
      end
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "native model writes stay inside their own project", %{tmp: tmp} do
      for name <- ~w(Write Edit MultiEdit NotebookEdit edit),
          {path, expected} <- [
            {"base.scad", true},
            {Path.join(tmp, "base.scad"), true},
            {"/tmp/s4probe/probe.scad", false},
            {tmp <> "_other/base.scad", false},
            {"../elsewhere.scad", false}
          ] do
        input =
          case name do
            "edit" -> %{"paths" => [path]}
            "NotebookEdit" -> %{"notebook_path" => path}
            _ -> %{"file_path" => path}
          end

        model = call(name, input)
        assert Talk.model_call?(model, tmp) == expected, inspect(model)
      end

      for {path, expected} <- [{"base.scad", true}, {"../elsewhere.scad", false}] do
        model = call("Write", %{"file_path" => path})

        assert sheet_checks(tmp, [
                 %{left: 1, calls: [model, call("draw_sheet"), call("new_part")]}
               ])["sheet_before_model"]["pass"] == not expected,
               inspect(model)
      end
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "only draw_sheet counts on a tweak, and each later message counts on its own", %{
      tmp: tmp
    } do
      first = %{left: 2, calls: [call("draw_sheet"), call("new_part")]}
      tweak = call("update_object")

      checks =
        sheet_checks(tmp, [first, %{left: 1, calls: [tweak, tweak]}, %{left: 0, calls: [tweak]}])

      assert checks["sheets_on_tweaks_max"]["pass"]

      one_each = [
        first,
        %{left: 1, calls: [call("draw_sheet")]},
        %{left: 0, calls: [call("draw_sheet")]}
      ]

      checks = sheet_checks(tmp, one_each, %{"sheets_on_tweaks_max" => 1})
      assert checks["sheets_on_tweaks_max"]["pass"]
      assert checks["sheets_on_tweaks_max"]["detail"] =~ ": 1"
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "the failure detail names where the sheet and the model came", %{tmp: tmp} do
      detail = sheet_checks(tmp, [%{left: 1, calls: [call("new_part"), call("draw_sheet")]}])

      assert detail["sheet_before_model"]["detail"] =~ "draw_sheet call 2"
      assert detail["sheet_before_model"]["detail"] =~ "first model call 1"
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "a sheet precedes modelling across first-message continuations, including file writes",
         %{
           tmp: tmp
         } do
      sheet = call("draw_sheet", %{})

      for model <- [
            call("add_object", %{}),
            call("new_part", %{}),
            call("Write", %{"file_path" => "base.scad"}),
            call("Edit", %{"file_path" => Path.join(tmp, "base.scad")}),
            call("MultiEdit", Jason.encode!(%{"file_path" => "lid.scad"})),
            call("NotebookEdit", %{"notebook_path" => "base.scad"}),
            call("edit", %{"paths" => ["notes.md", "parts/lid.scad"]})
          ] do
        turns = [
          %{left: 2, calls: [call("Read", %{"file_path" => "reference.scad"}), sheet]},
          %{left: 2, calls: [model]},
          %{left: 1, calls: []},
          %{left: 0, calls: []}
        ]

        assert sheet_checks(tmp, turns)["sheet_before_model"]["pass"], inspect(model)
        assert sheet_checks(tmp, turns)["sheets_on_tweaks_max"]["pass"]

        for calls <- [[model], [model, sheet]] do
          refute sheet_checks(tmp, [%{left: 2, calls: calls}])["sheet_before_model"]["pass"],
                 inspect(model)
        end
      end

      # Reading a model and editing other files don't start a design.
      calls = [
        call("Read", %{"file_path" => "reference.scad"}),
        call("Write", %{"file_path" => "notes.md"}),
        call("edit", %{"paths" => ["notes.md"]}),
        call("Edit", "not JSON"),
        sheet
      ]

      refute sheet_checks(tmp, [%{calls: calls}])["sheet_before_model"]["pass"]
      refute sheet_checks(tmp, [])["sheet_before_model"]["pass"]

      turns = [%{calls: calls ++ [call("new_part", %{})]}]
      assert sheet_checks(tmp, turns)["sheet_before_model"]["pass"]

      assert sheet_checks(tmp, turns, %{
               "sheet_before_model" => false,
               "sheets_on_tweaks_max" => false
             }) == %{}
    end

    @tag spec: "clay.drafting_sheets.new_designs_only"
    test "sheet limits count each later scripted message with its question and guard follow-ups",
         %{
           tmp: tmp
         } do
      sheet = call("draw_sheet", %{})
      model = call("new_part", %{})

      first = [%{left: 2, calls: [sheet]}, %{left: 2, calls: [sheet, model]}]
      assert sheet_checks(tmp, first)["sheets_on_tweaks_max"]["pass"]
      assert sheet_checks(tmp, [])["sheets_on_tweaks_max"]["pass"]

      later = [%{left: 1, calls: [sheet]}, %{left: 0, calls: []}, %{left: 1, calls: [sheet]}]
      checks = sheet_checks(tmp, first ++ later)
      assert checks["sheet_before_model"]["pass"]
      refute checks["sheets_on_tweaks_max"]["pass"]

      assert checks["sheets_on_tweaks_max"]["detail"] ==
               "most sheets on a later scripted message: 2"

      for {max, pass} <- [{1, false}, {2, true}] do
        checks = sheet_checks(tmp, first ++ later, %{"sheets_on_tweaks_max" => max})
        assert checks["sheets_on_tweaks_max"]["pass"] == pass
      end

      checks = sheet_checks(tmp, [%{left: 1, calls: [model]}, %{left: 0, calls: [sheet]}])
      refute checks["sheet_before_model"]["pass"]
    end

    defp sheet_checks(
           tmp,
           turns,
           expect \\ %{
             "sheet_before_model" => true,
             "sheets_on_tweaks_max" => 0
           }
         ) do
      facts = %{
        calls: Enum.flat_map(turns, & &1.calls),
        replies: [],
        turn_log: turns,
        minutes: 0
      }

      Score.run(%Clay.Project{dir: tmp, slug: "sheets"}, expect, facts, fn _, _, _ ->
        {:error, "offline"}
      end).checks
      |> Map.new(&{&1["check"], &1})
    end

    @tag spec: "clay.drafting_notes.useful_volume"
    test "posted notes exclude errors, cap responses, unrelated calls and incomplete results" do
      posted = %{"name" => "post_note", "error" => false, "result" => "Posted."}

      assert Talk.posted_notes([
               posted,
               %{posted | "error" => true},
               %{
                 posted
                 | "result" => "Not posted: this turn already has 30 notes. Keep working."
               },
               %{posted | "name" => "look"},
               %{posted | "result" => nil},
               %{}
             ]) == [posted]
    end

    @tag spec: "clay.drafting_notes.useful_volume"
    test "draft framing preserves successful note scores without accepting framed failures", %{
      tmp: tmp
    } do
      posted = %{"name" => "post_note", "error" => false, "result" => "Posted."}

      frame = fn text ->
        result =
          Clay.MCP.DraftCalls.framed(%{content: [%{type: "text", text: text}]}, %{
            "id" => "case-v1"
          })

        hd(result.content).text
      end

      draft = %{posted | "result" => frame.("Posted.")}

      rejected = [
        %{draft | "error" => true},
        %{
          draft
          | "result" => frame.("Not posted: this turn already has 30 notes. Keep working.")
        },
        %{draft | "result" => frame.("Error: no active turn")},
        %{draft | "result" => frame.("Posted.\nMore output")},
        %{
          draft
          | "result" => String.replace(draft["result"], "drafts/case-v1/", "drafts/other/")
        },
        %{draft | "result" => String.replace(draft["result"], "case-v1", "main")},
        %{draft | "result" => "[Draft case-v1]\nPosted."}
      ]

      calls = [posted, draft | rejected]
      assert Talk.posted_notes(calls) == [posted, draft]

      facts = %{calls: calls, replies: [], turn_log: [%{left: 1, calls: calls}], minutes: 0}
      expect = %{"notes_posted" => %{"min" => 2, "max" => 2}}

      checks =
        Score.run(%Clay.Project{dir: tmp, slug: "notes"}, expect, facts, fn _, _, _ ->
          {:error, "offline"}
        end).checks

      assert %{"pass" => true} = Enum.find(checks, &(&1["check"] == "notes_posted"))
    end

    @tag spec: "clay.drafting_notes.useful_volume"
    test "note scores enforce both design bounds and each later message's total", %{tmp: tmp} do
      posted = %{"name" => "post_note", "error" => false, "result" => "Posted."}
      expect = %{"notes_posted" => %{"min" => 2, "max" => 12}, "notes_on_tweaks_max" => 1}
      project = %Clay.Project{dir: tmp, slug: "notes"}
      offline = fn _, _, _ -> {:error, "offline"} end

      score = fn turns ->
        facts = %{
          calls: Enum.flat_map(turns, & &1.calls),
          replies: [],
          turn_log: turns,
          minutes: 0
        }

        Score.run(project, expect, facts, offline).checks |> Map.new(&{&1["check"], &1})
      end

      for n <- [0, 1, 2, 12, 13] do
        checks = score.([%{left: 2, calls: List.duplicate(posted, n)}])
        assert checks["notes_posted"]["pass"] == n in 2..12
        assert checks["notes_on_tweaks_max"]["pass"]
      end

      # A question and its answer keep the same scripted-message identity.
      turns = [
        %{left: 2, calls: [posted]},
        %{left: 2, calls: [posted]},
        %{left: 1, calls: [posted]},
        %{left: 0, calls: [posted]}
      ]

      checks = score.(turns)
      assert checks["notes_posted"]["pass"]
      assert checks["notes_on_tweaks_max"]["pass"]

      ignored = [
        %{posted | "error" => true},
        %{posted | "result" => "Not posted: this turn already has 30 notes. Keep working."},
        %{posted | "name" => "look"}
      ]

      checks =
        score.([
          %{left: 1, calls: List.duplicate(posted, 12) ++ ignored},
          %{left: 0, calls: [posted | ignored]}
        ])

      assert checks["notes_posted"]["pass"]

      assert checks["notes_posted"]["detail"] ==
               "12 notes on the first scripted message (2 to 12)"

      assert checks["notes_on_tweaks_max"]["pass"]

      checks = score.(turns ++ [%{left: 1, calls: [posted]}])
      refute checks["notes_on_tweaks_max"]["pass"]

      assert checks["notes_on_tweaks_max"]["detail"] ==
               "most notes on a later scripted message: 2"

      checks = score.([])
      refute checks["notes_posted"]["pass"]
      assert checks["notes_on_tweaks_max"]["pass"]
    end

    defp turn_of(replies, opts \\ []),
      do: %{replies: replies, calls: opts[:calls] || [], asked: opts[:asked] || false}

    defp call(name, input \\ %{}, opts \\ []),
      do: %{
        "name" => name,
        "input" => input,
        "error" => opts[:error] || false,
        "has_image" => opts[:has_image] || false,
        "result" => opts[:result]
      }

    test "counts words and sentences as the reply rule does" do
      assert Talk.words("Made a 5 x 1 bin.") == 6
      assert Talk.sentences("It's 0.4 mm wide. The lip stays! Want more? Fine") == 4
      assert Talk.sentences("One idea (with a note.) Then “another.” ") == 2
      assert Talk.sentences("") == 0
    end

    test "a turn that ends on a question without ask_user asked it in prose, offers too" do
      turns = [
        turn_of(["Checking the pocket?", "Made the bin. Should I merge them?"]),
        turn_of(["Which lock do you want?"], asked: true),
        turn_of(["Done. Want the numbers? "]),
        turn_of(["All set."])
      ]

      assert Talk.prose_questions(turns) == [
               "Made the bin. Should I merge them?",
               "Done. Want the numbers? "
             ]
    end

    test "progress notes are the replies before a turn's last" do
      assert Talk.notes([turn_of(["a", "b", "c"]), turn_of(["d"]), turn_of([])]) == ["a", "b"]
    end

    test "errors are the calls that failed" do
      calls = [call("look", %{}), call("shell", %{"command" => "cat CLAUDE.md"}, error: true)]
      assert [%{"name" => "shell"}] = Talk.errors(calls)
    end

    test "finds the paths outside the project in file and shell calls" do
      dir = "/work/space/zt_eval_x"

      calls = [
        call("Bash", %{
          "command" =>
            "cd #{dir}; cat .clay/clay.scad; find / -name \"cleat_holder.scad\" 2>/dev/null | head -3"
        }),
        call("Bash", %{
          "command" => "sed -n '/module/,/endmodule/p' holder.scad | grep -n \"a|b\""
        }),
        call("shell", %{"command" => "/bin/zsh -lc 'cat CLAUDE.md'"}),
        call("shell", %{
          "command" => "/bin/zsh -lc 'for p in ../CLAUDE.md ~/notes.md; do cat \"$p\"; done'"
        }),
        call("shell", %{"command" => "/opt/homebrew/bin/openscad -o out.stl holder.scad"}),
        call("shell", %{
          "command" =>
            "/bin/zsh -lc \"python3 -c 's=s.replace(\\\"/* [Hidden] */\\\", \\\"\\\")'\""
        }),
        call("shell", %{
          "command" => "/bin/zsh -lc \"python3 - <<'EOF'\n# a/b // c\nprint(4 / 2)\nEOF\""
        }),
        # Captured Codex heredocs write SCAD division, including hz=(height+roof)/2;.
        call("shell", %{"command" => "python3 - <<'PY'\ns='hz=(height+roof)/2;'\nPY"}),
        call("shell", %{"command" => "python3 - <<'PY'\ns='width/2.5;'\nPY"}),
        call("shell", %{"command" => "python3 - <<'PY'\nopen('/tmp/s4probe/hinge.stl')\nPY"}),
        call("shell", %{"command" => "cat /2"}),
        call("Read", %{"file_path" => "#{dir}/holder.scad"}),
        call("Read", %{"file_path" => "/private/tmp/tasks/b1.output"}),
        call("Glob", %{"pattern" => "/home/me/dev/**/cleat_holder.scad"}),
        call("Grep", %{"pattern" => "module", "path" => "."}),
        call("edit", %{"paths" => ["#{dir}/holder.scad", "/work/space/other/x.scad"]}),
        call("look", %{"section" => %{"axis" => "x"}})
      ]

      assert Talk.outside(calls, dir) == [
               {"Bash", "/"},
               {"shell", "../CLAUDE.md"},
               {"shell", "~/notes.md"},
               {"shell", "/tmp/s4probe/hinge.stl"},
               {"shell", "/2"},
               {"Read", "/private/tmp/tasks/b1.output"},
               {"Glob", "/home/me/dev/**/cleat_holder.scad"},
               {"edit", "/work/space/other/x.scad"}
             ]
    end

    test "a section look hides its cut when its view sits on the kept side" do
      look = fn input, result -> call("look", input, result: result) end
      x_above = %{"axis" => "x", "offset" => 20, "keep" => "above"}

      calls = [
        # right looks from +x at a part kept at x >= 20: the cut faces -x
        look.(
          %{"views" => ["right"], "section" => x_above},
          "View: right; section at x = 20, keeping the larger x side"
        ),
        look.(%{"views" => ["left", "iso"], "section" => x_above}, nil),
        look.(%{"views" => ["top"], "section" => %{"axis" => "x", "keep" => "below"}}, nil),
        look.(
          %{
            "azimuth" => 0,
            "elevation" => 10,
            "section" => Jason.encode!(%{"axis" => "x", "keep" => "below"})
          },
          nil
        ),
        # Clay faces the cut itself when the call names no view
        look.(%{"section" => x_above}, nil),
        # in a part turned on the wall: the reply gives the world axis and side
        look.(
          %{
            "views" => ["front"],
            "section" => %{"axis" => "y", "offset" => 0, "keep" => "below", "in" => "bin"}
          },
          "View: front; section at y = 0 in bin's frame (world y = 0, keeping world y <= 0), keeping the smaller y side"
        ),
        look.(
          %{"views" => ["back"], "section" => %{"axis" => "z", "offset" => 5, "in" => "board"}},
          "View: back; section at z = 5 in board's frame (world y = -3, keeping world y <= -3), keeping the smaller z side"
        )
      ]

      assert Talk.hidden_cuts(calls) == [
               "the right view of a section keeping x >= 20",
               "the iso view of a section keeping x >= 20",
               "the top view of a section keeping x <= the middle",
               "the front view of a section keeping y <= 0"
             ]
    end
  end

  describe "Geometry" do
    @describetag spec: "agents.eval_lineup.runs"
    setup %{tmp: tmp} do
      project = %Clay.Project{slug: "geometry", dir: tmp}
      File.mkdir_p!(Clay.Project.path(project, "out/objects"))
      %{project: project}
    end

    defp place([x, y, z]), do: [1, 0, 0, x, 0, 1, 0, y, 0, 0, 1, z, 0, 0, 0, 1]

    test "held returns the geometry command's failure", %{project: project} do
      manifest = %{
        "objects" => [
          %{"id" => "bin", "matrix" => place([0, 0, 0])},
          %{"id" => "tool", "matrix" => place([0, 0, 0])}
        ]
      }

      # Missing STLs are caught per row in Python; command failure needs a boundary stub.
      cmd = fn _exe, _argv, _opts -> {"startup\ntraceback\ninvalid geometry\nfailed\n", 1} end

      assert {:error, "geometry.py failed (exit 1): traceback / invalid geometry / failed"} =
               Geometry.held(project, manifest, [{"bin", "tool"}], cmd: cmd)
    end

    @tag :clay_py
    test "truth returns the geometry command's failure for a missing STL", %{tmp: tmp} do
      missing = Path.join(tmp, "missing.stl")

      assert {:error, "geometry.py failed (exit 1): " <> traceback} =
               Geometry.truth([], [%{stl: missing}])

      # Python's traceback includes the installed package path and source line number.
      assert traceback |> String.split(" / ") |> List.last() ==
               "ValueError: string is not a file: `#{missing}`"
    end

    @tag :clay_py
    test "held: how much of each fixture is inside the part, and how far it stands above it",
         %{project: project} do
      File.write!(Clay.Assembly.stl_path(project, "bin"), stl_bytes(cube([0, 0, 0], 40)))
      File.write!(Clay.Assembly.stl_path(project, "tool"), stl_bytes(cube([0, 0, 0], 10)))

      manifest = %{
        "objects" => [
          %{"id" => "bin", "matrix" => place([0, 0, 0])},
          %{"id" => "tool", "matrix" => place([15, 15, 35])}
        ]
      }

      assert {:ok, [row]} = Geometry.held(project, manifest, [{"bin", "tool"}, {"bin", "gone"}])
      assert %{"part" => "bin", "fixture" => "tool"} = row
      assert_in_delta row["in_hull"], 0.5, 0.001
      assert_in_delta row["in_box"], 0.5, 0.001
      assert_in_delta row["proud_mm"], 5, 0.001
    end

    @tag :clay_py
    test "truth: a true footprint in the pocket of the traced fixture over it", %{tmp: tmp} do
      stl = Path.join(tmp, "traced.stl")
      File.write!(stl, stl_bytes(box([-15, -5, 0], [15, 5, 6])))
      traced = [%{fixture: "block", stl: stl, centroid: [100, 50], clearance: 0.5}]
      rect = fn x0, y0, x1, y1 -> [[[x0, y0], [x1, y0], [x1, y1], [x0, y1], [x0, y0]]] end

      tools = [
        %{"name" => "exact", "polygon" => rect.(85, 45, 115, 55), "thickness" => 6},
        %{"name" => "long", "polygon" => rect.(84, 45, 116, 55), "thickness" => 6},
        %{"name" => "elsewhere", "polygon" => rect.(0, 0, 10, 10), "thickness" => 6}
      ]

      assert {:ok, [exact, long, elsewhere]} = Geometry.truth(tools, traced)
      assert %{"fixture" => "block", "fixture_thickness" => 6.0} = exact
      assert exact["tight"] < 0.05
      assert_in_delta exact["play"], 0.5, 0.1
      assert_in_delta long["tight"], 0.5, 0.1
      assert %{"fixture" => nil} = elsewhere
    end
  end

  describe "Mesh.topology/1" do
    test "reports an unreadable file", %{tmp: tmp} do
      assert {:error, "can't read missing.stl: no such file or directory"} =
               Mesh.topology(Path.join(tmp, "missing.stl"))
    end

    test "rejects a mesh without triangles", %{tmp: tmp} do
      file = Path.join(tmp, "empty.stl")
      File.write!(file, "solid empty\nendsolid empty\n")
      assert {:error, "empty.stl has no triangles"} = Mesh.topology(file)
    end

    test "a cube is one closed body", %{tmp: tmp} do
      assert {:ok, %{bodies: 1, closed: true, slivers: 0, triangles: 12}} =
               Mesh.topology(stl(tmp, cube([0, 0, 0], 10)))
    end

    test "counts separate bodies and open edges", %{tmp: tmp} do
      two = cube([0, 0, 0], 10) ++ cube([30, 0, 0], 5)
      assert {:ok, %{bodies: 2, closed: true}} = Mesh.topology(stl(tmp, two))

      open = tl(cube([0, 0, 0], 10))
      assert {:ok, %{bodies: 1, closed: false}} = Mesh.topology(stl(tmp, open))
    end

    test "a zero-volume sheet is a sliver, not a body", %{tmp: tmp} do
      {a, b, c, d} = {[50, 0, 0], [60, 0, 0], [60, 10, 0], [50, 10, 0]}
      sheet = [[a, b, c], [a, c, d], [a, c, b], [a, d, c]]

      assert {:ok, %{bodies: 1, slivers: 1, closed: true}} =
               Mesh.topology(stl(tmp, cube([0, 0, 0], 10) ++ sheet))
    end

    test "reads ASCII STL", %{tmp: tmp} do
      facets =
        Enum.map_join(cube([0, 0, 0], 10), "\n", fn tri ->
          "facet normal 0 0 0\nouter loop\n" <>
            Enum.map_join(tri, "\n", fn [x, y, z] -> "vertex #{x} #{y} #{z}" end) <>
            "\nendloop\nendfacet"
        end)

      path = Path.join(tmp, "ascii.stl")
      File.write!(path, "solid t\n#{facets}\nendsolid t\n")
      assert {:ok, %{bodies: 1, closed: true}} = Mesh.topology(path)
    end
  end

  defp cube([x, y, z], s) do
    p = fn i, j, k -> [x + i * s, y + j * s, z + k * s] end

    [
      [p.(0, 0, 0), p.(0, 1, 0), p.(1, 1, 0)],
      [p.(0, 0, 0), p.(1, 1, 0), p.(1, 0, 0)],
      [p.(0, 0, 1), p.(1, 0, 1), p.(1, 1, 1)],
      [p.(0, 0, 1), p.(1, 1, 1), p.(0, 1, 1)],
      [p.(0, 0, 0), p.(1, 0, 0), p.(1, 0, 1)],
      [p.(0, 0, 0), p.(1, 0, 1), p.(0, 0, 1)],
      [p.(0, 1, 0), p.(0, 1, 1), p.(1, 1, 1)],
      [p.(0, 1, 0), p.(1, 1, 1), p.(1, 1, 0)],
      [p.(0, 0, 0), p.(0, 0, 1), p.(0, 1, 1)],
      [p.(0, 0, 0), p.(0, 1, 1), p.(0, 1, 0)],
      [p.(1, 0, 0), p.(1, 1, 0), p.(1, 1, 1)],
      [p.(1, 0, 0), p.(1, 1, 1), p.(1, 0, 1)]
    ]
  end

  # An axis-aligned box as a cube stretched to its corners.
  defp box([x0, y0, z0], [x1, y1, z1]) do
    for tri <- cube([0, 0, 0], 1),
        do:
          for([i, j, k] <- tri, do: [x0 + i * (x1 - x0), y0 + j * (y1 - y0), z0 + k * (z1 - z0)])
  end

  defp stl(tmp, triangles) do
    path = Path.join(tmp, "mesh_#{System.unique_integer([:positive])}.stl")
    File.write!(path, stl_bytes(triangles))
    path
  end

  defp stl_bytes(triangles) do
    facets =
      for tri <- triangles, into: <<>> do
        corners =
          for [x, y, z] <- tri,
              into: <<>>,
              do: <<x::little-float-32, y::little-float-32, z::little-float-32>>

        <<0::96, corners::binary, 0::16>>
      end

    <<0::640, length(triangles)::little-32, facets::binary>>
  end

  # Covers the real_design_turn scenario's eval launch, before geometry or scoring.
end
