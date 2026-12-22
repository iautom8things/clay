defmodule ClayWeb.MakeBarHandoffTest do
  # The workspace and hosted mode are app config, so these can't run alongside other tests.
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest
  import Clay.Test.Hosted, only: [put_env: 2]

  alias Clay.{Chat, Projects}
  alias ClayWeb.Chat.Composer

  @png <<0x89, "PNG", "\r\n", 0x1A, "\n">>
  # A 640x480 HEIC made with sips from a flat test card.
  @heic Path.expand("../../fixtures/uploads/photo.heic", __DIR__)

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_make_bar_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{tmp: tmp}
  end

  # What the .Make hook says about a file it holds.
  defp held(id, name, type, opts \\ []) do
    %{
      "id" => id,
      "name" => name,
      "type" => type,
      "size" => Keyword.get(opts, :size, 1_000),
      "preview" => Keyword.get(opts, :preview, "blob:http://localhost/#{id}")
    }
  end

  defp attach(view, files),
    do: view |> element("#make") |> render_hook("make_attach", %{"files" => files})

  describe "the make bar" do
    test "shows the files it holds as chips, a photo with its picture", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      attach(view, [held("a1", "rail.jpg", "image/jpeg"), held("b2", "spin.mov", "video/mp4")])

      assert_reply(view, %{ids: ["a1", "b2"]})
      assert has_element?(view, "#make-file-a1 img[src='blob:http://localhost/a1']")
      assert has_element?(view, "#make-file-b2", "spin.mov")
      refute has_element?(view, "#make-file-b2 img")
      assert has_element?(view, "#make-files[type=file][multiple]")
      refute has_element?(view, "#make-files[accept]")

      # The chips' remove buttons sit before Send, so they mustn't submit on Enter.
      [first | _] =
        view
        |> element("#make")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button:not([type=button]):not([type=reset]), input[type=submit]")
        |> Enum.to_list()

      assert LazyHTML.attribute(first, "id") == ["make-send"]

      view |> element("#make-tray [aria-label='Remove rail.jpg']") |> render_click()
      refute has_element?(view, "#make-file-a1")
      assert has_element?(view, "#make-file-b2")
    end

    @tag spec: "clay.uploads.local_unrestricted"
    test "local mode accepts 25+ files at once including .scad, .3mf, .step and reference files",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      files =
        [
          held("t1", "notes.txt", "text/plain"),
          held("s1", "holder.scad", "text/x-openscad"),
          held("m1", "tray.3mf", "model/3mf", size: 5_000_000_000),
          held("c1", "motor.step", "model/step")
        ] ++ for(i <- 1..25, do: held("p#{i}", "p#{i}.png", "image/png"))

      attach(view, files)
      assert_reply(view, %{ids: ids})
      assert length(ids) == 29
      assert "t1" in ids
      assert "s1" in ids
      assert "m1" in ids
      assert "c1" in ids

      attach(view, [held("bad\n", "rail.png", "image/png")])
      assert_reply(view, %{ids: ^ids})
    end

    @tag spec: "clay.uploads.hosted_limits"
    test "hosted mode keeps the 8-file cap and type/size filters", %{conn: conn, scope: scope} do
      put_env(:hosted, true)
      now = DateTime.add(DateTime.utc_now(), -10, :second)

      {:ok, _} =
        Clay.Usage.configure_account(
          scope.tenant_id,
          :credits,
          now,
          DateTime.shift(now, month: 1)
        )

      {:ok, _} = Clay.Usage.top_up(scope.tenant_id, :starter, "make-bar-hosted-fixture")

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#make-files[type=file][accept*='.jpg']")

      attach(view, [held("t1", "notes.txt", "text/plain")])
      assert_reply(view, %{ids: []})
      refute has_element?(view, "#make-tray")
      assert has_element?(view, "#flash-group", "notes.txt isn't a photo or a scan.")

      photos = for i <- 1..9, do: held("p#{i}", "p#{i}.png", "image/png")
      attach(view, photos)
      assert_reply(view, %{ids: ids})
      assert ids == for(i <- 1..8, do: "p#{i}")
      assert has_element?(view, "#flash-group", "Up to 8 files at a time.")
    end

    test "only shows a picture from the browser's own blob: URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      attach(view, [held("x1", "rail.png", "image/png", preview: "javascript:alert(1)")])

      assert has_element?(view, "#make-file-x1", "rail.png")
      refute has_element?(view, "#make-file-x1 img")
    end

    test "sent with files, it opens the project and hands the text and files to its composer",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      attach(view, [held("a1", "rail.jpg", "image/jpeg")])

      assert {:error, {:live_redirect, %{to: "/p/" <> id}}} =
               view |> form("#make", %{"text" => "A hook for this rail"}) |> render_submit()

      assert_push_event(view, "make:handoff", %{
        project: ^id,
        request: _,
        ids: ["a1"]
      })

      project = Projects.get!(id)
      assert project.title == "A hook for this rail"
      # The composer sends it, so the agent has nothing from here.
      assert Chat.history(project) == []
    end

    test "files alone start a project too", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      attach(view, [held("a1", "rail.jpg", "image/jpeg")])

      assert {:error, {:live_redirect, %{to: "/p/" <> id}}} =
               view |> form("#make", %{"text" => ""}) |> render_submit()

      assert %{"id" => request, "text" => ""} = Projects.held_request(Projects.get!(id))
      assert_push_event(view, "make:handoff", %{project: ^id, request: ^request, ids: ["a1"]})
      assert Projects.get!(id).title == "New project"
    end
  end

  describe "the project's composer" do
    setup %{tmp: tmp} do
      dir = Path.join(tmp, "zt_handoff")
      File.mkdir_p!(Path.join(dir, ".clay/out"))
      File.write!(Path.join(dir, "zt_handoff.scad"), "cube(10);\n")

      File.write!(
        Path.join(dir, ".clay/out/scene.json"),
        ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
      )

      %{project: Projects.get!("zt_handoff")}
    end

    defp png(name), do: %{name: name, content: @png, type: "image/png"}

    test "names its project, so the handoff finds the right one", %{conn: conn, project: project} do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
      assert has_element?(view, "#composer[data-project='#{project.id}']")
    end

    test "sends once every handed-off file is up", %{conn: conn, project: project} do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
      files = file_input(view, "#composer-form", :attach, [png("a.png"), png("b.png")])

      view
      |> element("#composer")
      |> render_hook("send_when_attached", %{"text" => "A knob like this", "count" => 2})

      render_upload(files, "a.png")
      refute_push_event(view, "composer:send", %{})
      # The field holds the text through the upload's renders.
      assert has_element?(view, "#composer", "A knob like this")

      render_upload(files, "b.png")
      assert_push_event(view, "composer:send", %{})
    end

    @tag :integration
    @tag skip: is_nil(System.find_executable("sips")) && "needs macOS sips"
    @tag spec: "clay.uploads.photos_heic"
    test "a HEIC turns into a JPEG on arrival, keeps its original and counts for the handoff",
         %{conn: conn, project: project} do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
      # macOS often hands the browser a HEIC with no type.
      heic = %{name: "IMG_0001.HEIC", content: File.read!(@heic), type: ""}
      files = file_input(view, "#composer-form", :attach, [heic, png("a.png")])

      view
      |> element("#composer")
      |> render_hook("send_when_attached", %{"text" => "A knob like this", "count" => 2})

      render_upload(files, "a.png")
      refute_push_event(view, "composer:send", %{})

      # The converted photo has left the entries and still counts as the second file.
      render_upload(files, "IMG_0001.HEIC")
      assert has_element?(view, "#composer-form .kc-attachments img[src*='_IMG_0001.jpg']")
      media = Clay.Project.media_dir(project)
      assert [_] = Path.wildcard(Path.join(media, "originals/*_IMG_0001.HEIC"))
      assert_push_event(view, "composer:send", %{})
    end

    test "sends at once when the files beat the handoff", %{conn: conn, project: project} do
      {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
      files = file_input(view, "#composer-form", :attach, [png("a.png")])
      render_upload(files, "a.png")

      view
      |> element("#composer")
      |> render_hook("send_when_attached", %{"text" => "", "count" => 1})

      assert_push_event(view, "composer:send", %{})
    end
  end

  describe "check_attachment/3" do
    @tag spec: "clay.uploads.local_unrestricted"
    test "local Clay accepts any non-empty file with no byte-size or type cap" do
      assert :ok = Composer.check_attachment("rail.jpg", "image/jpeg", 1_000)
      assert :ok = Composer.check_attachment("spin.mov", "video/quicktime", 1_000)
      assert :ok = Composer.check_attachment("Bracket.STL", "", 1_000)
      assert :ok = Composer.check_attachment("part.scad", "text/x-openscad", 1_000)
      assert :ok = Composer.check_attachment("notes.txt", "text/plain", 1_000)
      assert :ok = Composer.check_attachment("huge.mov", "video/quicktime", 5_000_000_000)
      assert {:error, :empty} = Composer.check_attachment("rail.jpg", "image/jpeg", 0)
    end

    @tag spec: "clay.uploads.photos_heic"
    test "a HEIC or HEIF photo passes by its extension when the browser gives no type" do
      assert ~w(.heic .heif) -- Composer.accept() == []
      assert :ok = Composer.check_attachment("IMG_0001.HEIC", "", 1_000)

      put_env(:hosted, true)
      assert :ok = Composer.check_attachment("IMG_0001.HEIC", "", 1_000)
      assert :ok = Composer.check_attachment("pear.heif", "image/heif", 1_000)
    end

    @tag spec: "clay.uploads.hosted_limits"
    test "hosted takes photos and scans, each kind within its own limit" do
      put_env(:hosted, true)

      assert :ok = Composer.check_attachment("rail.png", "image/png", 25_000_000)
      assert {:error, :size} = Composer.check_attachment("rail.png", "image/png", 25_000_001)
      assert {:error, :kind} = Composer.check_attachment("spin.mov", "video/quicktime", 1_000)
      assert {:error, :kind} = Composer.check_attachment("notes.txt", "text/plain", 1_000)
      assert :ok = Composer.check_attachment("bracket.step", "", 90_000_000)
    end
  end
end
