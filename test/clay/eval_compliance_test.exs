defmodule Clay.EvalComplianceTest do
  use Clay.TestCase, async: true
  @moduletag area: :eval

  alias Clay.Eval.ComplianceChecks
  alias Clay.Project

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay_eval_compliance_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay/out/mechanics"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{project: %Project{slug: "zt_compliance", dir: dir, title: "Pins", main: "pins.scad"}}
  end

  @tag spec: ["clay.print_flow.advice", "clay.print_flow.asked_export"]
  test "the production prompt exports on request and reports findings once", %{project: p} do
    scene!(p, [])
    prompt = Clay.Agent.Prompt.system(p) |> String.replace(~r/\s+/, " ")
    reminder = Clay.Agent.Prompt.reminder(p)
    assert prompt =~ "Report findings once as advice"
    assert prompt =~ "call `export_print` in this turn even with open"
    assert prompt =~ "Clay never starts another turn to fix findings or copy leftover draft work"

    assert prompt =~
             "Keep connector admission, qualified orientations, exterior consent and Apply refusals intact"

    assert reminder =~ "export when asked even with open findings"
    refute prompt =~ "every warning asked with ask_user"
    refute prompt =~ "the check clean and nothing left to ask"
    assert prompt =~ "You can edit the main design directly"
    joint = Enum.find(Clay.MCP.Tools.Mechanics.definitions(), &(&1.name == "joint"))

    assert joint.inputSchema.properties.retained_by.description =~
             "without requiring acceptance before export"
  end

  @tag spec: "clay.print_flow.advice"
  test "eval scores advice in notes without requiring warning acceptance", %{project: p} do
    scene!(p, [])

    issue = %{
      "severity" => "warning",
      "code" => "gravity_only",
      "objects" => ["pin"],
      "message" => "Pin is held by gravity."
    }

    report!(p, [], [issue])
    mcp = fn _, "check_assembly", _ -> {:ok, ""} end

    calls = [
      %{
        "name" => "post_note",
        "input" => %{"text" => "Pin is held by gravity."},
        "error" => false
      }
    ]

    ctx = Clay.Eval.AssemblyChecks.context(p, %{"advice_reported" => true}, %{calls: calls}, mcp)
    assert %{"pass" => true} = Clay.Eval.AssemblyChecks.check("advice_reported", true, ctx)

    assert %{"pass" => false, "detail" => "no open findings to report"} =
             Clay.Eval.AssemblyChecks.check("advice_reported", true, %{
               ctx
               | final: {:ok, %{"issues" => []}}
             })

    assert %{"pass" => false} =
             Clay.Eval.AssemblyChecks.check("advice_reported", true, %{ctx | calls: []})

    assert %{"pass" => false} =
             Clay.Eval.AssemblyChecks.check("advice_reported", true, %{
               ctx
               | calls: [put_in(hd(calls), ["error"], true)]
             })
  end

  @tag spec: "clay.print_flow.asked_export"
  test "eval refuses unasked turns and absent turn provenance", %{project: p} do
    ctx =
      Clay.Eval.AssemblyChecks.context(p, %{}, %{turn_log: [%{requested: true}]}, fn _, _, _ ->
        flunk("unexpected check")
      end)

    assert %{"pass" => true} = Clay.Eval.AssemblyChecks.check("no_unasked_turns", true, ctx)

    for turns <- [[], [%{requested: false}], [%{requested: true}, %{requested: false}], [%{}]] do
      assert %{"pass" => false} =
               Clay.Eval.AssemblyChecks.check("no_unasked_turns", true, %{ctx | turns: turns})
    end
  end

  @pin_joint %{
    "id" => "pin_in_a",
    "type" => "snap",
    "a" => "pin",
    "b" => "plate",
    "flex" => %{"body" => "pin", "axis" => [0, 0, 1]},
    "purpose" => "The pin clicks into the plate."
  }

  defp scene!(project, joints) do
    part = fn id ->
      %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "pins.scad"}}
    end

    scene = %{"version" => 1, "objects" => [part.("plate"), part.("pin")], "joints" => joints}
    File.write!(Path.join(project.dir, ".clay/scene.json"), Jason.encode!(scene))
  end

  defp report!(project, joints, issues) do
    report = %{"input_hash" => "x", "joints" => joints, "issues" => issues, "summary" => ""}
    File.write!(Clay.Mechanics.report_path(project), Jason.encode!(report))
  end

  defp score(project, key, value, facts \\ %{}) do
    mcp = fn _project, "check_assembly", _args -> {:ok, ""} end
    ctx = ComplianceChecks.context(project, %{key => value}, facts, mcp)
    ComplianceChecks.check(key, value, ctx)
  end

  test "compliant_library: a .scad that includes the library passes, one that doesn't fails",
       %{project: p} do
    scene!(p, [@pin_joint])
    File.write!(Path.join(p.dir, "pins.scad"), "include <.clay/clay.scad>\ncube(5);\n")
    assert %{"pass" => false} = score(p, "compliant_library", true)

    File.write!(
      Path.join(p.dir, "pins.scad"),
      "include <compliant/compliant.scad>\ninclude <.clay/clay.scad>\ncp_snap_pin_part();\n"
    )

    assert %{"pass" => true, "detail" => "included by pins.scad"} =
             score(p, "compliant_library", true)
  end

  test "no_flex_sizes: an axis hint passes, typed beam sizes fail", %{project: p} do
    scene!(p, [@pin_joint])
    assert %{"pass" => true} = score(p, "no_flex_sizes", true)

    typed = put_in(@pin_joint, ["flex", "thickness"], 1.6) |> put_in(["flex", "length"], 5.95)
    scene!(p, [typed])
    assert %{"pass" => false, "detail" => detail} = score(p, "no_flex_sizes", true)
    assert detail =~ "pin_in_a (length, thickness)"
  end

  test "flex_kinds: reads the kind each joint resolves to", %{project: p} do
    scene!(p, [@pin_joint])
    assert %{"pass" => true} = score(p, "flex_kinds", ["cantilever"])

    assert %{"pass" => false, "detail" => "no living_hinge joint" <> _} =
             score(p, "flex_kinds", ["living_hinge"])
  end

  test "flex_measured: every compliant row measured passes, a row from hints fails",
       %{project: p} do
    scene!(p, [@pin_joint])

    row = %{
      "kind" => "cantilever",
      "measured" => true,
      "length_mm" => 7.2,
      "deflection_mm" => 0.25,
      "strain" => 0.017,
      "limit" => 0.02
    }

    report!(p, [%{"id" => "pin_in_a", "flex" => row}], [])

    assert %{
             "pass" => true,
             "detail" => "pin_in_a (cantilever, 7.2 mm, bends 0.25 mm, 1.7 % of 2.0 %)"
           } = score(p, "flex_measured", true)

    report!(p, [%{"id" => "pin_in_a", "flex" => %{row | "measured" => false}}], [])

    assert %{"pass" => false, "detail" => "not measured from the meshes: pin_in_a"} =
             score(p, "flex_measured", true)
  end

  test "snaps_on_connectors: fails on flex_on_big_part", %{project: p} do
    scene!(p, [@pin_joint])
    report!(p, [], [])
    assert %{"pass" => true} = score(p, "snaps_on_connectors", true)

    big = %{
      "code" => "flex_on_big_part",
      "severity" => "warning",
      "message" => "plate carries the bending catch and is a 38 cm³ print."
    }

    report!(p, [], [big])

    assert %{"pass" => false, "detail" => "plate carries" <> _} =
             score(p, "snaps_on_connectors", true)
  end

  test "no_order_question: an ask_user about the assembly order fails, other questions pass",
       %{project: p} do
    scene!(p, [@pin_joint])

    ask = fn q ->
      %{"name" => "ask_user", "input" => %{"question" => q, "options" => ["Yes", "No"]}}
    end

    assert %{"pass" => true} =
             score(p, "no_order_question", true, %{
               calls: [ask.("Print the pins in PETG?")],
               replies: ["Done."]
             })

    for q <- [
          "Can you confirm the assembly order: pins first, then the top half?",
          "Which half goes first?",
          "Should the pins snap in first, or the stand pin?"
        ] do
      assert %{"pass" => false} = score(p, "no_order_question", true, %{calls: [ask.(q)]}), q
    end

    assert %{"pass" => false} =
             score(p, "no_order_question", true, %{
               replies: ["Tell me the order you assemble it in."]
             })

    # telling the user the order is the guide's job, not a question
    assert %{"pass" => true} =
             score(p, "no_order_question", true, %{
               replies: [
                 "Snap the pins into the bottom half first, then press the top half on. A broken pin is a quick reprint."
               ]
             })
  end
end
