defmodule ClayWeb.AgentNameTest do
  # Copy that names the agent says Clay hosted and Claude locally
  # (ClayWeb.ChatOnly.agent_name/0). Each test runs both ways, except for
  # copy that hosted never shows.
  # shared: application config bundled_plugins_dir, upload_s3 is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Clay.Test.Hosted
  import Phoenix.LiveViewTest

  alias Clay.{Chat, Projects, Scene}
  alias ClayWeb.Chat.Composer
  alias ClayWeb.SceneComponents

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp, hosted: hosted} do
    # Any render fails at once: these pages only need their copy.
    openscad = Path.join(tmp, "openscad")
    File.write!(openscad, "#!/bin/sh\nexit 1\n")
    File.chmod!(openscad, 0o755)

    for {key, value} <- [
          workspace: Path.join(tmp, "workspace"),
          hosted: hosted,
          openscad: openscad
        ],
        do: put_env(key, value)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)
    if hosted, do: allowance(scope)

    {:ok, project} = Projects.create(scope, "Box")

    write(
      project,
      ".clay/out/scene.json",
      Jason.encode!(%{"version" => 1, "objects" => [], "negatives" => [], "collisions" => []})
    )

    %{conn: log_in_user(conn, user), project: project}
  end

  for {mode, hosted, agent} <- [{"hosted", true, "Clay"}, {"local", false, "Claude"}] do
    describe mode do
      @describetag hosted: hosted, agent: agent

      test "an empty project's Objects and Tune, and the plugin sheet",
           %{conn: conn, project: project, agent: agent} do
        scene(project, [])

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=objects")
        assert has_element?(view, "#objects-empty", "Or describe it to #{agent}.")
        assert has_element?(view, "#objects-ask", "Ask #{agent}")

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=tune")
        assert has_element?(view, "#tune-empty", "Ask #{agent} for one")

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?sheet=plugins")
        render_async(view, 5_000)
        assert has_element?(view, "#plugins-available", "#{agent} picks the plugin")
      end

      test "an assembly's Tune, fixture and guide", %{conn: conn, project: project, agent: agent} do
        write(project, project.main, "cube([60, 30, 20]);\n")
        write(project, "lid.scad", "cube([60, 30, 3]);\n")

        scene(project, [
          %{"id" => "holder", "role" => "part", "source" => scad(project.main)},
          %{"id" => "lid", "role" => "part", "source" => scad("lid.scad")},
          %{
            "id" => "caliper",
            "role" => "fixture",
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [150, 16, 8]}
          }
        ])

        {:ok, scene} = Scene.read(project)
        hash = Clay.Mechanics.Spec.input_hash(project, scene, Scene.cached_anchors(project), [])

        write(
          project,
          ".clay/out/mechanics/report.json",
          Jason.encode!(%{
            "input_hash" => hash,
            "issues" => [%{"severity" => "error", "message" => "The lid can't close"}]
          })
        )

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=tune")
        assert has_element?(view, "#tune-empty", "Ask #{agent} to expose the sizes")

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=caliper")
        assert has_element?(view, "#panel-caliper", "ask #{agent} how it comes out")

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=assemble")
        assert has_element?(view, "#assembly-status button", "Ask #{agent} to fix these")
      end

      test "a broken scene", %{conn: conn, project: project, agent: agent} do
        write(project, ".clay/scene.json", "{broken")
        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=objects")
        assert has_element?(view, "#scene-fix", "Ask #{agent} to fix it")
      end

      test "the texture panel's rules", %{conn: conn, project: project, agent: agent} do
        # Hosted reads only bundled plugins: the test catalog's texture stands in for its own.
        put_env(:bundled_plugins_dir, Application.fetch_env!(:clay, :plugins_dir))
        run = "20261010-120000-texture-abcd"

        write(
          project,
          ".clay/plugins/runs/#{run}/run.json",
          Jason.encode!(%{
            "id" => run,
            "plugin" => "texture",
            "args" => %{"params" => %{"region" => %{"include" => [%{"z" => [0, 10]}]}}}
          })
        )

        scene(project, [
          %{
            "id" => "knob",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => "knob.stl"},
            "derived" => %{"from" => "knob_src", "plugin" => "texture", "run" => run}
          },
          %{
            "id" => "knob_src",
            "role" => "source",
            "parent" => "knob",
            "source" => scad(project.main)
          }
        ])

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
        view |> element("#tab-objects") |> render_click()
        view |> element("#row-knob [phx-click=select]") |> render_click()
        view |> element("#texture-knob") |> render_click()

        assert has_element?(
                 view,
                 "#texture-rules",
                 "#{agent} set where it goes: only a height band"
               )
      end

      test "the composer while the agent works, and the media switch",
           %{conn: conn, project: project, agent: agent} do
        put_env(:upload_s3, %{
          bucket: "clay-upload-test",
          region: "us-east-1",
          access_key_id: "test-access",
          secret_access_key: "test-secret",
          session_token: "test-session-token"
        })

        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
        send(view.pid, {:agent, :running})

        assert has_element?(
                 view,
                 "#composer-form .kc-queued",
                 "Sends when this turn ends."
               )

        view |> element("#tab-objects") |> render_click()
        view |> element("#tab-media") |> render_click()

        {:ok, _} =
          view
          |> file_input("#media-upload", :media, [
            %{name: "photo.png", content: :binary.copy(<<0>>, 1024), type: "image/png"}
          ])
          |> preflight_upload()

        assert has_element?(view, "#media-upload", "Let #{agent} start when it's ready")
      end

      test "a template offer and what declining it answers",
           %{conn: conn, project: project, agent: agent} do
        # Hosted never offers a template (TemplateRouter.route?/2), so the offer is seeded.
        Chat.append(project, :user, text: "A 2x1 gridfinity bin")

        %{"id" => id} =
          Chat.append(project, :template,
            template: "gridfinity_bin",
            title: "Gridfinity bin",
            description: "A standard gridfinity bin.",
            prompt: "A 2x1 gridfinity bin"
          )

        for {reason, words} <- [
              busy: "#{agent} is still on your last message",
              unavailable: "#{agent} couldn't start just now",
              read_only: "Read-only: downloads still work",
              insufficient_credits: "Add an allowance for another change"
            ] do
          start_supervised!(
            {Clay.AgentProbe, slug: project.id, owner: self(), decline: {:error, reason}},
            id: project.id
          )

          {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
          assert has_element?(view, "#offer-decline-#{id}", "Ask #{agent} instead")

          view |> element("#offer-decline-#{id}") |> render_click()
          assert has_element?(view, "#flash-error", words)
          stop_supervised!(project.id)
        end
      end

      test "a failed render", %{conn: conn, project: project, agent: agent} do
        {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
        send(view.pid, {:render_error, "ERROR: Parser error in file box.scad, line 3"})
        assert has_element?(view, "#render-error-card", "Ask #{agent} to fix it")
      end
    end
  end

  describe "local only" do
    # Hosted takes no views of the model and checks no fit, and
    # project_hosted_test.exs reads its History detail.
    @describetag hosted: false

    test "a view's note, a fit that interferes, and a version the agent saved",
         %{conn: conn, project: project} do
      html =
        render_component(&Composer.composer/1,
          form: Phoenix.Component.to_form(%{"text" => ""}),
          project: project,
          placeholder: "Ask",
          snapshots: [%{path: ".clay/snapshots/view.png"}]
        )

      assert text(html, ".kc-footnote") =~ "Claude gets this view"

      html =
        render_component(&SceneComponents.fit_card/1,
          fit: %{"pairs" => [%{"other" => "bolt", "part" => "seat", "status" => "interferes"}]},
          objects: []
        )

      assert text(html, "#fit-card button") =~ "Ask Claude to fix it"

      dir = Path.join(project.dir, ".clay/history/0001")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, project.main), "cube(1);\n")

      meta = %{
        "n" => 1,
        "files" => [project.main],
        "label" => "Made 1.",
        "at" => DateTime.to_iso8601(DateTime.utc_now()),
        "source" => "agent"
      }

      File.write!(Path.join(dir, "meta.json"), Jason.encode!(meta))

      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?sheet=history")
      render_async(view, 5_000)
      view |> element("#revision-1 [phx-click=history_pick]") |> render_click()
      assert has_element?(view, "#revision-detail-1", "Saved by Claude")
    end
  end

  defp text(html, selector),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text()

  defp scad(file), do: %{"type" => "scad", "file" => file}

  defp scene(project, objects),
    do: write(project, ".clay/scene.json", Jason.encode!(%{"version" => 1, "objects" => objects}))

  defp write(project, rel, body) do
    path = Path.join(project.dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end
end
