defmodule ClayWeb.SignalThemeTest do
  # shared: application config plugins_dir is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Phoenix.LiveViewTest
  alias Clay.{Export, Project, Scene}
  alias Clay.Scene.Object

  @tag spec: ["clay.studio_shell.palette"]
  test "the root layout retains Signal browser chrome" do
    document =
      render_component(&ClayWeb.Layouts.root/1, inner_content: Phoenix.HTML.raw(""))
      |> LazyHTML.from_document()

    assert LazyHTML.query(
             document,
             "meta[name=theme-color][media='(prefers-color-scheme: light)']"
           )
           |> Enum.any?()

    assert LazyHTML.query(
             document,
             "meta[name=theme-color][media='(prefers-color-scheme: dark)']"
           )
           |> Enum.any?()
  end

  @tag spec: ["clay.studio_shell.palette"]
  test "Signal role defaults change presentation while explicit colors and paint survive save and export" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-signal-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    project = %Project{slug: "signal", dir: dir, main: "part.scad", title: "Signal"}

    on_exit(fn ->
      Clay.History.settle()
      File.rm_rf!(dir)
    end)

    paint = [
      %{"color" => "#f59e0b", "material" => "pla", "region" => %{"include" => [%{"z" => [0, 5]}]}}
    ]

    object =
      Object.from_map(%{
        "id" => "part",
        "role" => "part",
        "color" => "#BF5425",
        "source" => %{"type" => "scad", "file" => "part.scad"},
        "print" => %{"material" => "petg", "extras" => %{"print_extras" => %{"paint" => paint}}}
      })

    previous = Application.fetch_env!(:clay, :plugins_dir)
    plugins = Path.join(dir, "plugins")
    File.mkdir_p!(plugins)
    File.ln_s!(Path.expand("plugins/print_extras"), Path.join(plugins, "print_extras"))
    Application.put_env(:clay, :plugins_dir, plugins)
    Clay.Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous)
      Clay.Plugins.reload()
    end)

    scene = %Scene{objects: [object]}

    assert Object.shown_color(Object.from_map(%{"id" => "default", "role" => "part"})) ==
             "#61a6a6"

    assert Object.shown_color(object) == "#BF5425"
    assert :ok = Scene.save(project, scene)
    saved = Scene.load(project)
    assert [restored] = saved.objects
    assert restored.color == object.color
    assert restored.print == object.print
    assert Object.shown_color(restored) == object.color

    assert {:ok, printer} = Export.printer(project, "a1mini")
    spec = Export.planner_spec(project, saved, saved.objects, printer)
    assert [part] = spec["parts"]
    assert part["color"] == "#BF5425"
    assert part["material"] == "petg"
    assert [hook] = Enum.filter(spec["hooks"], &(&1["plugin"] == "print_extras"))
    assert get_in(hook, ["objects", "part", "paint"]) == paint
    assert Object.to_map(restored)["print"] == object.print
  end

  @tag spec: ["clay.studio_shell.palette"]
  test "object dots use live role tokens while actual filament swatches keep literal colors" do
    default =
      render_component(&ClayWeb.UI.Chip.object_dot/1, color: "#f59e0b", role: "part")
      |> LazyHTML.from_fragment()

    explicit =
      render_component(&ClayWeb.UI.Chip.object_dot/1, color: "#BF5425", role: "part")
      |> LazyHTML.from_fragment()

    filament =
      render_component(&ClayWeb.UI.Chip.object_dot/1, color: "#f59e0b")
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(default, "[style='--k-dot: var(--k-role-part)']") |> Enum.any?()
    assert LazyHTML.query(explicit, "[style='--k-dot: #BF5425']") |> Enum.any?()
    assert LazyHTML.query(filament, "[style='--k-dot: #f59e0b']") |> Enum.any?()
  end

  @tag spec: ["clay.studio_shell.palette"]
  test "only the working draft gets a marker inside the draft switcher's scoped chips" do
    document =
      render_component(&ClayWeb.Project.Areas.switcher/1,
        areas: [%{id: "working", name: "Working draft"}, %{id: "idle", name: "Idle draft"}],
        area_agent: "working"
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(document, ".shell-places #area-working.k-chip-filter .k-dot")
           |> Enum.count() == 1

    assert LazyHTML.query(document, ".shell-places #area-main[aria-pressed=true]")
           |> Enum.any?()

    refute LazyHTML.query(document, "#area-idle .k-dot, #area-main .k-dot") |> Enum.any?()
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 3)
  @tag spec: ["clay.studio_shell.palette"]
  unless Export.cli() && File.regular?(Export.cli()),
    do: @tag(skip: "Bambu Studio isn't installed")

  test "real facet paint retains its filament colors in the exported Bambu archive" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-signal-export-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "part.scad"), "cube([20, 20, 10]);")
    project = %Project{slug: "signal_export", dir: dir, main: "part.scad", title: "Signal export"}
    previous = Application.fetch_env!(:clay, :plugins_dir)
    plugins = Path.join(dir, "plugins")
    File.mkdir_p!(plugins)
    File.ln_s!(Path.expand("plugins/print_extras"), Path.join(plugins, "print_extras"))
    Application.put_env(:clay, :plugins_dir, plugins)
    Clay.Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous)
      Clay.Plugins.reload()
      Clay.History.settle()
      File.rm_rf!(dir)
    end)

    object =
      Object.from_map(%{
        "id" => "part",
        "role" => "part",
        "color" => "#BF5425",
        "source" => %{"type" => "scad", "file" => "part.scad"},
        "print" => %{"material" => "pla", "rotate" => [0, 0, 0]}
      })

    assert :ok = Scene.save(project, %Scene{objects: [object]})

    assert {:ok, %{"status" => "ok"}} =
             Clay.PluginFixtures.run_plugin(project, %{
               "plugin" => "print_extras",
               "inputs" => %{"object" => "part"},
               "params" => %{
                 "paint" => [
                   %{
                     "color" => "#f59e0b",
                     "material" => "pla",
                     "region" => %{"include" => [%{"side" => "top"}]}
                   }
                 ]
               }
             })

    saved = File.read!(Scene.path(project))
    [painted] = Scene.load(project).objects
    assert Object.shown_color(painted) == "#BF5425"
    assert [%{"color" => "#f59e0b"}] = get_in(painted.print, ["extras", "print_extras", "paint"])
    assert {:ok, report} = Export.run(project, printer: "a1mini", slice: false)
    assert Enum.sort(Enum.map(report["filaments"], & &1["color"])) == ["#bf5425", "#f59e0b"]
    assert File.read!(Scene.path(project)) == saved
    assert {:ok, entries} = :zip.extract(String.to_charlist(Export.file(project)), [:memory])
    files = Map.new(entries, fn {name, contents} -> {List.to_string(name), contents} end)
    settings = Jason.decode!(files["Metadata/project_settings.config"])
    assert Enum.sort(settings["filament_colour"]) == ["#BF5425", "#F59E0B"]
    assert files["3D/3dmodel.model"] =~ "paint_color="
  end
end
