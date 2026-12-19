defmodule ClayWeb.FeedbackComponentsTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  alias Clay.{Coloring, Project, Scene, Texture}
  alias Clay.Scene.Object

  alias ClayWeb.{
    ColorComponents,
    ExportComponents,
    GuideComponents,
    HistoryComponents,
    PluginComponents,
    PrintComponents,
    TextureComponents
  }

  alias ClayWeb.Chat.{Cards, Composer}
  alias ClayWeb.Project.{Areas, ChatPanel}

  defp project,
    do: %Project{
      id: "press-feedback",
      slug: "press-feedback",
      dir: "/tmp/press-feedback",
      title: "Feedback"
    }

  defp object, do: %Object{id: "part", name: "Part"}

  @tag spec: "clay.ui_feedback.pending_controls"
  test "Colors, Texture and assembly checks retain their busy feedback" do
    scene = %Scene{objects: [object()]}
    coloring = %{Coloring.session(scene, object()) | busy: true}

    colors =
      render_component(&ColorComponents.panel/1,
        coloring: coloring,
        object: object(),
        scene: scene
      )

    assert [_] = find(colors, "#colors-apply-peek[data-loading][aria-busy=true]")

    texture = %{
      object: "part",
      state: Texture.defaults(),
      catalog: [],
      category: "grip",
      busy: true,
      painting: false,
      tool: nil,
      rerun?: false,
      erase: false,
      brush: 3,
      fill_angle: 20,
      can_undo: false
    }

    textured =
      render_component(&TextureComponents.panel/1,
        texture: texture,
        object: object(),
        upload: %Phoenix.LiveView.UploadConfig{
          ref: "texture-upload",
          name: :texture_image,
          accept: ".png"
        },
        project: project()
      )

    assert [_] = find(textured, "#texture-apply[data-loading][aria-busy=true]")

    status = %{
      state: :unchecked,
      guide: nil,
      report: nil,
      parts: [],
      bom: [],
      tools: [],
      issues: [],
      files: %{pdf: nil, html: nil, pictures: []}
    }

    guide =
      render_component(&GuideComponents.assemble_tab/1,
        project: project(),
        status: status,
        jobs: [%{kind: "assembly check", status: :running}]
      )

    assert [_] = find(guide, "#assembly-status [data-loading][aria-busy=true]")
  end

  @tag spec: "clay.ui_feedback.selection_before_push"
  test "area chips and plate rows select in the browser before pushing" do
    areas = render_component(&Areas.switcher/1, areas: [%{id: "draft", name: "Draft"}])

    assert [
             ["dispatch", %{"event" => "k:select", "detail" => %{"attr" => "aria-pressed"}}],
             [
               "push",
               %{
                 "event" => "area_pick",
                 "loading" => "#area-switcher [data-server-selected], #place-trigger"
               }
             ],
             ["dispatch", %{"event" => "clay:place-picked"}]
           ] = attr_of(areas, "#area-draft", "phx-click") |> Jason.decode!()

    assert [_] = find(areas, "#area-main[data-server-selected=true]")

    layout = %{
      "plates" => [%{"n" => 1, "name" => "Part", "objects" => [], "fill" => 0.1}],
      "issues" => [],
      "custom" => false
    }

    plates =
      render_component(&PrintComponents.controls/1, layout: layout, printers: [], printer: "x1c")

    assert [
             ["dispatch", %{"event" => "k:select", "detail" => %{"attr" => "aria-pressed"}}],
             ["push", %{"event" => "plates_pick"}]
           ] = attr_of(plates, "#print-plate-1", "phx-click") |> Jason.decode!()
  end

  @tag spec: "clay.print_export.layout_before_export"
  test "Print and export render the layout stage without an export empty state" do
    job = %{status: :running, stage: "Rendering base", fraction: 0}

    plates =
      render_component(&PrintComponents.controls/1, job: job, printers: [], printer: "x1c")

    assert [_] = find(plates, "#plates-progress .k-row-sub")
    assert attr_of(plates, "#plates-progress", "id") == "plates-progress"

    export =
      render_component(&ExportComponents.render/1,
        id: "export-print",
        job: nil,
        report: nil,
        project: project(),
        laying_out: true,
        guide: false,
        names: %{},
        page: nil,
        refused: false,
        myself: %Phoenix.LiveComponent.CID{cid: 1}
      )

    assert [_] = find(export, "#print-files-next")
    assert [] = find(export, "#export-empty, #export-make")
  end

  @tag spec: ["clay.history.async_sheet", "clay.plugins.async_sheet"]
  test "loading sheets keep their skeleton and failed reads show a failure" do
    history =
      render_component(&HistoryComponents.history_sheet/1,
        show: true,
        loading: true,
        entries: [],
        now: DateTime.utc_now()
      )

    assert [_] = find(history, "#history-sheet[role=region] [role=status]")
    assert [] = find(history, "#history-empty")

    failed =
      render_component(&HistoryComponents.history_sheet/1,
        show: true,
        failed: true,
        entries: [],
        now: DateTime.utc_now()
      )

    assert [_] = find(failed, "#history-load-failed")
    assert [] = find(failed, "#history-empty")

    attrs = [
      show: true,
      project: project(),
      scene: %Scene{},
      runs: [],
      plugins: [],
      broken: [],
      stale: %{},
      revisions: MapSet.new(),
      now: DateTime.utc_now()
    ]

    plugins =
      render_component(&PluginComponents.plugins_sheet/1, Keyword.put(attrs, :loading, true))

    assert [_] = find(plugins, "#plugins-sheet .k-sheet-content:not(:has(*))")
    assert [] = find(plugins, "#plugins-available")

    failed =
      render_component(&PluginComponents.plugins_sheet/1, Keyword.put(attrs, :failed, true))

    assert [_] = find(failed, "#plugins-load-failed")
    assert [] = find(failed, "#plugins-available")
  end

  @tag spec: "clay.plugins.async_sheet"
  test "a plugin run remains inspectable after Undo removes its derived object" do
    run = %{
      "id" => "retained-mirror",
      "plugin" => "mirror",
      "title" => "Mirror",
      "status" => "ok",
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "before" => 1,
      "revision" => 2,
      "placed" => %{"mode" => "derive", "object" => "part"}
    }

    html =
      render_component(&PluginComponents.plugins_sheet/1,
        show: true,
        project: project(),
        scene: %Scene{objects: [object()]},
        runs: [run],
        plugins: [],
        broken: [],
        stale: %{},
        revisions: MapSet.new([1, 2]),
        pick: run["id"],
        now: DateTime.utc_now()
      )

    assert [_] = find(html, "#plugin-run-detail-retained-mirror")

    assert [_] =
             find(html, "#plugin-run-detail-retained-mirror [phx-click=undo][phx-value-n='1']")

    assert [] = find(html, "#plugin-run-detail-retained-mirror [phx-click=plugin_confirm]")
  end

  @tag spec: "clay.studio_shell.destinations"
  test "laser sheet and per-part attachments declare native downloads" do
    report = %{
      "sheets" => [
        %{
          "n" => 1,
          "file" => "export/laser/sheet.svg",
          "image" => "export/laser/sheet.png",
          "name" => "Basswood",
          "time_s" => 40,
          "size_mm" => [300, 300],
          "parts" => [%{"id" => "part"}],
          "material_title" => "Basswood",
          "thickness" => 3
        }
      ],
      "parts" => [%{"id" => "part", "file" => "export/laser/part.svg"}],
      "materials" => [%{"title" => "Basswood", "thickness" => 3}],
      "settings" => "export/laser/settings.md",
      "colors" => %{},
      "issues" => []
    }

    attrs = [
      project: project(),
      report: report,
      job: nil,
      refused: false,
      names: %{},
      myself: %Phoenix.LiveComponent.CID{cid: 1}
    ]

    overview = render_component(&ClayWeb.LaserComponents.render/1, attrs ++ [page: nil])
    assert [_] = find(overview, "#laser-download-1[download]")
    assert [_] = find(overview, "#laser-settings[download]")

    parts = render_component(&ClayWeb.LaserComponents.render/1, attrs ++ [page: "parts"])
    assert [_] = find(parts, "#laser-part-part[download]")
  end

  @tag spec: [
         "clay.agent_runtime.stopping_feedback",
         "clay.drafting_rule.send_survives_reconnect"
       ]
  test "a stopping composer preserves the queued message and Send control" do
    form = Phoenix.Component.to_form(%{"text" => "Next request"})

    composer =
      render_component(&Composer.composer/1,
        project: project(),
        form: form,
        running: true,
        stopping: true,
        placeholder: "Message"
      )

    assert [_] = find(composer, "#composer-form[data-agent-stopping]")
    assert [_] = find(composer, "#composer-stop[aria-label=Stopping][disabled]")
    assert [_] = find(composer, "#composer-form .kc-send[aria-label='Send after this turn']")
    assert find(composer, "#composer-stop-send") == []
    assert find(composer, "#composer") |> Enum.map(&LazyHTML.text/1) == ["Next request"]

    chat =
      render_component(&ChatPanel.panel/1,
        project: project(),
        chat: [],
        agent: :stopping,
        form: form,
        upload: nil
      )

    assert [_] = find(chat, "#chat-panel #composer-form[data-agent-stopping]")
    assert [_] = find(chat, "#composer-delivery[data-delivery-note][hidden]")
  end

  @tag spec: ["clay.agent_runtime.stopping_feedback", "clay.model_choice.project"]
  test "a stopping header preserves backend choices and puts their pending state on Menu" do
    header =
      render_component(&ClayWeb.Project.Header.header/1,
        project: project(),
        objects: [],
        agent: :stopping
      )

    assert [_] = find(header, "#shell-stopping")

    draft_header =
      render_component(&ClayWeb.Project.Header.header/1,
        project: project(),
        objects: [],
        agent: :stopping,
        area: %{id: "draft", name: "Draft"}
      )

    assert [_] = find(draft_header, "#shell-stopping")
    assert attr_of(header, "#menu-agent-codex", "phx-value-backend") == "codex"

    assert [["push", %{"event" => "backend", "loading" => "#project-menu-trigger"}]] =
             attr_of(header, "#menu-agent-codex", "phx-click") |> Jason.decode!()
  end

  @tag spec: "clay.plugins.async_sheet"
  test "a plugin card opens its details sheet before pushing" do
    card =
      render_component(&Cards.plugin_card/1,
        project: project(),
        entry: %{
          "status" => "ok",
          "run" => "example",
          "plugin" => "grow",
          "title" => "Grow",
          "params" => %{}
        }
      )

    [details] = find(card, "#plugin-card-example [phx-click]")

    assert [
             ["dispatch", %{"event" => "k:open", "to" => "#plugins-sheet"}],
             ["push", %{"event" => "plugin_details"}]
           ] = details |> LazyHTML.attribute("phx-click") |> List.first() |> Jason.decode!()
  end
end
