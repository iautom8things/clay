defmodule Clay.SignaturesContractTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  alias Clay.{Assembly, Mechanics, Projects, Scene}
  alias Clay.Accounts.Scope
  import Phoenix.LiveViewTest

  @moduletag :tmp_dir

  @tag spec: ["clay.studio_sheets.check_replay", "clay.studio_sheets.facet_mask"]
  test "Checks exposes measured replay with its project and feed while preserving advice" do
    url = "/files/project/.clay/out/checks/#{String.duplicate("a", 64)}.json"
    report = %{"replay_url" => url, "issues" => []}

    html =
      render_component(&ClayWeb.Project.Checks.panel/1,
        tab: "checks",
        guide: %{report: report},
        guide_step: 1,
        project: %{id: "project"},
        jobs: [],
        area: nil,
        objects: [],
        manifest: %{"objects" => []},
        fit: nil,
        fit_basis: nil,
        printability: %{"part" => {:ok, report}},
        export: nil
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(html, "#checks-panel") |> LazyHTML.text() =~
             "Checks advise. You can print with warnings."

    for selector <- ["#checks-mechanics-replay", "#checks-report-part-replay"] do
      [payload] = html |> LazyHTML.query(selector) |> LazyHTML.attribute("data-check-replay")
      assert %{"project" => "project", "feed" => "main", "url" => ^url} = Jason.decode!(payload)
      assert LazyHTML.query(html, selector <> "[disabled]") |> Enum.empty?()
    end
  end

  @tag spec: [
         "clay.studio_sheets.arrival",
         "clay.studio_sheets.check_replay",
         "clay.studio_sheets.facet_mask",
         "clay.studio_sheets.motion_limits",
         "clay.stage.no_idle_frames",
         "clay.studio_director.reduced_motion"
       ]
  test "production signatures obey measured poses, facet identity, clocks and reduced motion" do
    {output, rc} =
      System.cmd(
        "node",
        [
          "--input-type=module",
          "-e",
          ~S"""
          import {readFileSync} from 'node:fs';
          const run = eval('(' + readFileSync('signatures-check.js', 'utf8') + ')');
          await run(null);
          """
        ],
        cd: "assets/viewer-test",
        stderr_to_stdout: true
      )

    assert rc == 0, output
    assert output =~ "G3 production signatures passed"
  end

  @tag :openscad
  @tag :clay_py
  @tag timeout: 180_000
  @tag spec: ["clay.studio_sheets.check_replay", "clay.studio_sheets.facet_mask"]
  test "the walkthrough uses real failing, corrected, assembly and rotated print checks", %{
    tmp_dir: tmp
  } do
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Clay.History.settle()
      Application.put_env(:clay, :workspace, workspace)
    end)

    scope = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(scope, "Signature checks")
    base = box("base", [20, 20, 20])

    mover =
      box("tool", [10, 10, 10])
      |> Map.merge(%{
        "role" => "fixture",
        "transform" => %{"translate" => [30, 0, 0]},
        "motion" => %{"path" => [%{"translate" => [-25, 0, 0]}]}
      })

    assert :ok = Scene.save(project, Scene.from_map(%{"objects" => [base, mover]}))
    assert {:ok, fail} = Assembly.check_fit(project)
    assert [%{"status" => "interferes"}] = fail["pairs"]
    export(project, "fail", fail)

    assert {:ok, _} =
             Scene.update_object(project, "tool", %{
               "transform" => %{"translate" => [100, 0, 0]}
             })

    assert {:ok, clean} = Assembly.check_fit(project)
    assert [%{"status" => "ok"}] = clean["pairs"]
    export(project, "clean", clean)

    block = Map.put(box("block", [10, 10, 10]), "transform", %{"translate" => [0, 0, 10]})

    scene =
      Scene.from_map(%{
        "objects" => [box("base", [40, 40, 10]), block],
        "joints" => [
          %{
            "id" => "sits",
            "type" => "rests",
            "a" => "block",
            "b" => "base",
            "purpose" => "The block rests on the base."
          }
        ]
      })

    assert :ok = Scene.save(project, scene)
    assert {:ok, assembly} = Mechanics.check(project)
    assert assembly["sequence"]["ok"]
    export(project, "assembly", assembly)

    assert {:ok, mask} = Assembly.printability(project, "base", [31, -17, 23])
    assert mask["facet_mask"]

    saved = Assembly.printability_results(project)["base"] |> elem(1)

    [target] =
      render_component(&ClayWeb.Project.Checks.finding/1,
        id: "saved-mask",
        report: saved,
        project: project,
        feed: "main",
        object: "base"
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#saved-mask-replay")
      |> LazyHTML.attribute("data-check-replay")

    assert %{"object" => "base", "h" => hash, "print_transform" => transform} =
             Jason.decode!(target)

    assert hash == mask["facet_mask"]["h"]
    assert transform == mask["facet_mask"]["print_transform"]

    inputs = %{
      "objects" => [%{"id" => "base", "h" => mask["facet_mask"]["mesh_h"]}],
      "facet_mask" => Jason.decode!(File.read!(mask["facet_mask"]["path"]))
    }

    url = Assembly.publish_check(project, "printability", inputs)
    export(project, "mask", %{"replay_url" => url})
  end

  defp box(id, size),
    do: %{
      "id" => id,
      "name" => String.capitalize(id),
      "role" => "part",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => size}
    }

  defp export(project, phase, report) do
    url = report["replay_url"]

    data =
      url
      |> URI.parse()
      |> Map.fetch!(:path)
      |> String.replace_prefix("/files/#{project.id}/", "")
      |> then(&File.read!(Path.join(project.dir, &1)))
      |> Jason.decode!()

    assert :ok = Assembly.validate_check(project, data)

    if dir = System.get_env("CLAY_SIGNATURE_FIXTURES") do
      File.mkdir_p!(dir)
      index = Path.join(dir, "g3.json")
      bundle = if File.exists?(index), do: Jason.decode!(File.read!(index)), else: %{}
      manifest = Assembly.manifest(project)

      urls =
        [url] ++
          Enum.map(manifest["objects"], & &1["url"]) ++
          Enum.flat_map(data["pairs"] || [], fn pair ->
            if pair["collision"], do: [pair["collision"]["url"]], else: []
          end)

      assets =
        urls
        |> Enum.uniq()
        |> Enum.with_index()
        |> Map.new(fn {asset_url, i} ->
          rel = URI.parse(asset_url).path |> String.replace_prefix("/files/#{project.id}/", "")
          name = "g3-#{phase}-#{i}#{Path.extname(rel)}"
          File.cp!(Path.join(project.dir, rel), Path.join(dir, name))
          {asset_url, name}
        end)

      File.write!(
        index,
        Jason.encode!(
          Map.put(bundle, phase, %{
            project: project.id,
            manifest: manifest,
            url: url,
            data: data,
            assets: assets
          })
        )
      )
    end
  end
end
