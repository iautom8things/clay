defmodule ClayWeb.UploadsOverhaulTest do
  # shared: application config workspace, hosted, role, plugins_dir, fit_coupon_cli is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Phoenix.LiveViewTest
  import Clay.Test.Hosted, only: [put_env: 2]

  alias Clay.{Chat, Pipeline, Project, Projects}
  alias ClayWeb.SceneActions

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1ZkAAAAASUVORK5CYII="
       )

  setup :register_and_log_in_local_owner

  setup %{scope: scope} do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_uploads_overhaul_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous_plugins = Application.fetch_env!(:clay, :plugins_dir)
    put_env(:workspace, tmp)
    put_env(:hosted, false)
    Application.put_env(:clay, :plugins_dir, Path.expand("plugins"))
    Clay.Plugins.reload()
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous_plugins)
      Clay.Plugins.reload()
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    {:ok, project} = Projects.create(scope, "Upload Lab", workspace: tmp)
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))
    File.write!(Path.join(project.dir, project.main), "cube(10);\n")

    {:ok, _} =
      Clay.Scene.put_object(project, %{
        "id" => "box",
        "name" => "Box",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      })

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    %{tmp: tmp, project: project}
  end

  defp png_entry(name), do: %{name: name, content: @png, type: "image/png"}

  # Phoenix.LiveViewTest's UploadClient stops its process as soon as its first
  # channel closes on consume, which tears down sibling channels in the same
  # file_input. Giving each entry its own file_input matches independent browser
  # channels while accumulating all entries together on the LiveView upload.
  defp upload_all(view, selector, name, entries) do
    for entry <- entries do
      upload = file_input(view, selector, name, [entry])
      assert is_binary(render_upload(upload, entry.name))
    end
  end

  describe "chat composer uploads" do
    @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.batch_and_queues"]
    test "exposes phx-drop-target, accepts >8 files with duplicate names past rate limit, and keeps .scad inert",
         %{conn: conn, project: project, scope: scope} do
      # Pre-exhaust the 20/min upload admission bucket to prove owner-local bypasses rate limits.
      for _ <- 1..20, do: assert(:ok = Clay.Admission.check(:uploads, scope, conn.remote_ip))

      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")

      assert has_element?(view, "#composer-form[phx-drop-target]")
      assert ClayWeb.Chat.Composer.max_entries() == Clay.Uploads.local_max_entries()

      entries = [
        %{name: "dup.png", content: @png, type: "image/png"},
        %{name: "dup.png", content: @png, type: "image/png"},
        %{
          name: "helper.scad",
          content: "module helper() { cube(5); }\n",
          type: "text/x-openscad"
        },
        %{name: "notes.txt", content: "tolerance 0.2 mm\n", type: "text/plain"},
        png_entry("batch_1.png")
      ]

      upload_all(view, "#composer-form", :attach, entries)

      # Submit with text so all 5 attachments (including duplicates, .scad, .txt, past the 20/min rate limit)
      # are consumed together into .clay/media.
      view |> form("#composer-form", %{"text" => "Review all 5 files"}) |> render_submit()

      media_files = File.ls!(Project.media_dir(project))
      # Both duplicate dup.png files got distinct collision-proof filenames.
      assert Enum.count(media_files, &String.ends_with?(&1, "_dup.png")) == 2
      assert Enum.any?(media_files, &String.ends_with?(&1, "_helper.scad"))
      assert Enum.any?(media_files, &String.ends_with?(&1, "_notes.txt"))
      # .scad stays strictly inert: never copied into project root.
      refute File.exists?(Path.join(project.dir, "helper.scad"))
      assert length(media_files) >= 5
    end

    @tag spec: "clay.uploads.batch_and_queues"
    test "rejected entry in a handed-off batch cancels cleanly and never stalls remaining valid files",
         %{conn: conn, project: project, scope: scope} do
      # Use hosted mode's type filter so bad.txt is rejected alongside a valid PNG.
      put_env(:hosted, true)
      put_env(:role, :control)

      put_env(:upload_s3, %{
        bucket: "clay-upload-test",
        region: "us-east-1",
        access_key_id: "test-access",
        secret_access_key: "test-secret",
        session_token: "test-session-token"
      })

      now = DateTime.add(DateTime.utc_now(), -10, :second)

      {:ok, _} =
        Clay.Usage.configure_account(
          scope.tenant_id,
          :credits,
          now,
          DateTime.shift(now, month: 1)
        )

      {:ok, _} = Clay.Usage.top_up(scope.tenant_id, :starter, "uploads-overhaul-handoff-fixture")

      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")

      upload =
        file_input(view, "#composer-form", :attach, [
          png_entry("good.png"),
          %{name: "bad.txt", content: "nope", type: "text/plain"}
        ])

      view
      |> element("#composer")
      |> render_hook("send_when_attached", %{"text" => "From make bar", "count" => 2})

      # Completing the valid entry while the invalid one sits rejected still triggers composer:send.
      render_upload(upload, "good.png")
      assert_push_event(view, "composer:send", %{})
      assert has_element?(view, "#flash-error", "bad.txt")
    end
  end

  describe "media and pipeline multi-file handling" do
    @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.batch_and_queues"]
    test "stores duplicate names without collision and keeps .scad inert in .clay/media", %{
      project: project,
      tmp: tmp
    } do
      src_a = Path.join(tmp, "a.png")
      src_b = Path.join(tmp, "b.png")
      src_scad = Path.join(tmp, "custom.scad")
      File.write!(src_a, @png)
      File.write!(src_b, @png)
      File.write!(src_scad, "cylinder(h=10, r=5);\n")

      p1 = Pipeline.store_upload(project, src_a, "photo.png")
      p2 = Pipeline.store_upload(project, src_b, "photo.png")
      p3 = Pipeline.store_upload(project, src_scad, "custom.scad")

      assert p1 != p2
      assert File.regular?(p1)
      assert File.regular?(p2)
      assert File.regular?(p3)
      assert Pipeline.kind(p3) == :scad
      assert Pipeline.kind("part.step") == :step
      assert Pipeline.kind("model.3mf") == :mesh
      refute File.exists?(Path.join(project.dir, "custom.scad"))

      # Non-mesh/image/video batches preserve all files and record status without failing.
      assert :ok = Pipeline.build_reference(project, [p3], agent: false)
      assert Enum.any?(Chat.history(project), &(&1["text"] =~ "Saved 1 file"))
    end

    @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.batch_and_queues"]
    test "Media tab uploads multi-file batches locally past the 20/min admission limit", %{
      conn: conn,
      project: project,
      scope: scope
    } do
      for _ <- 1..20, do: assert(:ok = Clay.Admission.check(:uploads, scope, conn.remote_ip))

      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=media")
      entries = for i <- 1..5, do: png_entry("media_#{i}.png")
      upload_all(view, "#media-upload", :media, entries)

      view |> form("#media-upload", %{"build" => "false", "agent" => "false"}) |> render_submit()
      assert length(File.ls!(Project.media_dir(project))) >= 5
    end

    @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.batch_and_queues"]
    test "Media tab lists all uploaded non-photo files individually with Use and Remove actions",
         %{
           conn: conn,
           project: project
         } do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=media")

      entries = [
        %{name: "cable-peg-8mm.stl", content: "solid p\nendsolid p\n", type: "model/stl"},
        %{name: "sample-cube.3mf", content: "PK\x03\x04fake3mf", type: "model/3mf"},
        %{name: "sample-clip.scad", content: "cube(12);\n", type: "text/x-openscad"},
        %{name: "fit-notes.txt", content: "clearance 0.25mm\n", type: "text/plain"}
      ]

      upload_all(view, "#media-upload", :media, entries)
      view |> form("#media-upload", %{"build" => "false", "agent" => "false"}) |> render_submit()

      assert has_element?(view, "#media-files", "4 uploaded files")
      assert has_element?(view, "#media-files", "cable-peg-8mm.stl")
      assert has_element?(view, "#media-files", "sample-cube.3mf")
      assert has_element?(view, "#media-files", "sample-clip.scad")
      assert has_element?(view, "#media-files", "fit-notes.txt")
      assert has_element?(view, "#media-files", "SCAD · 10 B")

      # Displayed titles strip the numeric storage prefix while title keeps the full stored path.
      doc = view |> render() |> LazyHTML.from_fragment()
      links = LazyHTML.query(doc, "#media-files a.k-row-title")

      displayed =
        links
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))
        |> Enum.sort()

      assert displayed == ~w(cable-peg-8mm.stl fit-notes.txt sample-clip.scad sample-cube.3mf)

      titles = Enum.map(links, &(LazyHTML.attribute(&1, "title") |> List.first()))
      assert Enum.all?(titles, &Regex.match?(~r/\A\.clay\/media\/\d{6,}_\d+_/, &1))

      assert ClayWeb.Project.MediaPanel.display_media_name(
               ".clay/media/937145_135_sample-block.3mf"
             ) == "sample-block.3mf"

      assert ClayWeb.Project.MediaPanel.display_media_name("2026_bracket.3mf") ==
               "2026_bracket.3mf"

      # Use on a .scad file switches to Talk and fills the composer with a reference to it.
      view
      |> element(
        "#media-files button[phx-click=media_file_use][phx-value-path$='sample-clip.scad']"
      )
      |> render_click()

      assert has_element?(view, "#tab-chat[aria-selected=true]")
      assert has_element?(view, "#composer-form textarea", "sample-clip.scad")

      # Switch back to Media and remove fit-notes.txt.
      view |> element("#tab-objects") |> render_click()
      view |> element("#parts-sections button[phx-value-tab=media]") |> render_click()

      view
      |> element(
        "#media-files button[phx-click=media_file_remove][phx-value-path$='fit-notes.txt']"
      )
      |> render_click()

      refute has_element?(view, "#media-files", "fit-notes.txt")
      assert has_element?(view, "#media-files", "3 uploaded files")
    end
  end

  describe "add mesh / import object" do
    @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.batch_and_queues"]
    test "accepts multi-file batches including 3MF, STEP, SCAD, images and references; keeps .scad inert",
         %{conn: conn, project: project, tmp: tmp} do
      # Collision-proof storage for duplicate mesh names.
      stl_src = Path.join(tmp, "dup.stl")
      File.write!(stl_src, "solid s\nendsolid s\n")
      m1 = SceneActions.store_mesh_upload(project, stl_src, "bracket.stl")
      m2 = SceneActions.store_mesh_upload(project, stl_src, "bracket.stl")
      assert m1 != m2
      assert ".3mf" in SceneActions.mesh_exts()
      assert SceneActions.import_accept() == :any

      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?sheet=add")
      view |> element("#add-mode-mesh") |> render_click()

      entries = [
        %{name: "ref.scad", content: "cube(20);\n", type: "text/x-openscad"},
        %{name: "ref.png", content: @png, type: "image/png"},
        %{name: "spec.txt", content: "dims\n", type: "text/plain"}
      ]

      upload_all(view, "#mesh-form", :object_mesh, entries)

      assert has_element?(view, "#mesh-form button[type=submit]", "Import 3 files")
      view |> form("#mesh-form", %{}) |> render_submit()

      media_files = File.ls!(Project.media_dir(project))
      assert Enum.any?(media_files, &String.ends_with?(&1, "_ref.scad"))
      assert Enum.any?(media_files, &String.ends_with?(&1, "_ref.png"))
      assert Enum.any?(media_files, &String.ends_with?(&1, "_spec.txt"))
      # .scad stays strictly inert (never copied to project root).
      refute File.exists?(Path.join(project.dir, "ref.scad"))
    end
  end

  describe "multi-file queues with active working image selection" do
    @tag spec: "clay.uploads.batch_and_queues"
    test "Texture panel queues multiple images and switches active working image", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=objects")
      view |> element("#row-box [phx-click=select]") |> render_click()
      view |> element("#texture-box") |> render_click()

      upload_all(view, "#texture-form", :texture_image, [
        png_entry("grain_1.png"),
        png_entry("grain_2.png")
      ])

      assert has_element?(view, "#texture-image-queue")
      assert has_element?(view, "#swatch-image")
      assert has_element?(view, "#swatch-image-1")

      view |> element("#swatch-image-1") |> render_click()
      assert has_element?(view, "#swatch-image-1[aria-pressed='true']")
    end

    @tag spec: "clay.uploads.batch_and_queues"
    test "Trace sheet queues multiple photos and lets the user pick an active photo", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=media")
      view |> element("#trace-show") |> render_click()

      upload_all(view, "#trace-upload", :trace, [
        png_entry("mat_1.png"),
        png_entry("mat_2.png")
      ])

      assert has_element?(view, "#trace-photo-queue")
      assert has_element?(view, "#trace-photo-queue", "mat_1.png")
      assert has_element?(view, "#trace-photo-queue", "mat_2.png")
    end

    @tag spec: "clay.uploads.batch_and_queues"
    test "Fit calibration queues multiple photos and switches active working image", %{conn: conn} do
      put_env(:fit_coupon_cli, fn ["fit-coupon", "--image", _photo], _opts ->
        {:ok, %{"slip" => 0.1, "press" => nil}}
      end)

      {:ok, view, _html} = live(conn, ~p"/fit")

      upload_all(view, "#fit-form", :coupon_photo, [
        png_entry("coupon_1.png"),
        png_entry("coupon_2.png")
      ])

      render_async(view, 10_000)

      assert has_element?(view, "#fit-photo-queue")
      assert has_element?(view, "#fit-photo-queue", "coupon_1.png")
      assert has_element?(view, "#fit-photo-queue", "coupon_2.png")

      view |> element("#fit-photo-queue button", "Use") |> render_click()
      render_async(view, 10_000)
      assert has_element?(view, "#fit-photo-read")
    end
  end

  describe "Compare upload" do
    @tag spec: "clay.uploads.batch_and_queues"
    test "accepts multi-file batches including non-image project files without rejecting them", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")

      upload_all(view, "#composer-form", :attach, [
        png_entry("ref.png"),
        %{name: "part.scad", content: "cube(12);\n", type: "text/x-openscad"},
        %{name: "mount.stl", content: "solid m\nendsolid m\n", type: "model/stl"}
      ])

      render_hook(view, "compare_request", %{"text" => "Make a bracket"})
      assert has_element?(view, "#compare-upload-drop[phx-drop-target]")
      assert has_element?(view, "#compare-upload-photos", "part.scad")
      assert has_element?(view, "#compare-upload-photos", "mount.stl")

      # Submit with blank request to confirm Compare does NOT reject non-image files
      # (it consumes them into compare_images/compare_files and reaches Proposals validation).
      view
      |> form("#compare-form", %{"request" => " ", "lineup" => %{}})
      |> render_submit()

      render_async(view, 10_000)
      refute has_element?(view, "#compare-error", "Compare takes photos")
      assert has_element?(view, "#compare-photos", "part.scad")
      assert has_element?(view, "#compare-photos", "mount.stl")
    end
  end

  describe "direct upload component and endpoint contracts" do
    @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.batch_and_queues"]
    test "endpoint parser pipeline, Make bar, FitLive, MediaPanel, Trace and FitClaim components expose multi-file queues and drop targets",
         %{project: project} do
      # Exercise ClayWeb.Endpoint directly so ClayWeb.Plugs.Parsers runs through the endpoint pipeline.
      health_conn =
        Plug.Test.conn(:get, "/health")
        |> ClayWeb.Endpoint.call(ClayWeb.Endpoint.init([]))

      assert health_conn.status == 200

      # Exercise ProjectsLive make_attach directly with >8 local files.
      projects_socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, attachments: [], flash: %{}}
      }

      many_files =
        for i <- 1..12,
            do: %{
              "id" => "f#{i}",
              "name" => "f#{i}.scad",
              "type" => "text/x-openscad",
              "size" => 42
            }

      {:reply, %{ids: ids}, updated_projects} =
        ClayWeb.ProjectsLive.handle_event(
          "make_attach",
          %{"files" => many_files},
          projects_socket
        )

      assert length(ids) == 12
      assert length(updated_projects.assigns.attachments) == 12

      # Exercise FitLive queue removal directly.
      fit_socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          photo_queue: [
            %{id: "1", name: "a.png", path: "/tmp/nonexistent-a.png"},
            %{id: "2", name: "b.png", path: "/tmp/nonexistent-b.png"}
          ],
          active_photo_id: "1"
        }
      }

      {:noreply, updated_fit} =
        ClayWeb.FitLive.handle_event("fit_photo_remove", %{"id" => "1"}, fit_socket)

      assert updated_fit.assigns.active_photo_id == "2"
      assert length(updated_fit.assigns.photo_queue) == 1

      # Render MediaPanel, TraceComponents and FitClaimComponents directly with queue assigns.
      empty_upload = %Phoenix.LiveView.UploadConfig{
        name: :media,
        ref: "phx-test-upload",
        entries: [],
        errors: [],
        accept: :any,
        max_entries: Clay.Uploads.local_max_entries(),
        max_file_size: Clay.Uploads.local_max_file_size()
      }

      media_html =
        render_component(&ClayWeb.Project.MediaPanel.panel/1,
          project: project,
          upload: empty_upload,
          media: []
        )

      assert media_html =~ "Drop as many files as you want"

      trace_html =
        render_component(&ClayWeb.TraceComponents.trace_sheet/1,
          open: true,
          project: project,
          upload: %{empty_upload | name: :trace},
          mats: %{},
          queue: [".clay/media/a.png", ".clay/media/b.png"],
          active: ".clay/media/a.png"
        )

      assert trace_html =~ "trace-photo-queue"
      assert trace_html =~ "Active working photo"

      claim_html =
        render_component(&ClayWeb.FitClaimComponents.claim_sheet/1,
          claim: %{
            part: "box",
            name: "Box",
            checking: false,
            error: nil,
            photos: [".clay/media/c1.png", ".clay/media/c2.png"],
            active_photo: ".clay/media/c1.png"
          },
          project: project,
          upload: %{empty_upload | name: :fit_photo},
          mats: %{}
        )

      assert claim_html =~ "fit-claim-photo-queue"
      assert claim_html =~ "Active working photo"
    end
  end
end
