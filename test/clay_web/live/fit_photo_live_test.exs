defmodule ClayWeb.FitPhotoLiveTest do
  # Not async: two tests change application config.
  # shared: application config fit_coupon_cli, hosted, py_project, role is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  import Clay.Test.Hosted, only: [put_env: 2]
  import Phoenix.LiveViewTest

  alias Clay.Settings

  setup :register_and_log_in_user

  # peg-in-010.jpg is a synthetic phone photo of the printed coupon on the
  # letter mat with the peg in the .10 hole, from
  # `clay_py.synth_coupon.photo(out, 11, slide=0.10, colour="orange", zoom=2,
  # tilt=4.0, sensor=(1512, 2016))`; its truth is beside it.
  @fixtures Path.expand("../../fixtures/fit_coupon", __DIR__)

  defp photo(path),
    do: %{name: Path.basename(path), content: File.read!(path), type: "image/jpeg"}

  setup context do
    if context[:canned] do
      test = self()
      recorded = File.read!(Path.join(@fixtures, "peg-in-010.jpg"))
      Process.put(:coupon_canned, true)

      put_env(:fit_coupon_cli, fn ["fit-coupon", "--image", photo], _opts ->
        bytes = File.read!(photo)
        send(test, {:coupon_read, self()})
        receive do: (:read -> :ok)

        if bytes == recorded,
          do: {:ok, %{"slip" => 0.1, "press" => nil}},
          else: {:ok, %{"refused" => "No Clay mat markers found. Photograph the whole mat."}}
      end)
    end

    :ok
  end

  # Returns once the read has started.
  defp start_read(view, path) do
    view
    |> file_input("#fit-form", :coupon_photo, [photo(path)])
    |> render_upload(Path.basename(path))

    if Process.get(:coupon_canned) do
      assert_receive {:coupon_read, reader}
      Process.put(:coupon_reader, reader)
    end
  end

  defp upload(view, path) do
    start_read(view, path)
    release_read()
    render_async(view, 60_000)
  end

  test "a photo of the coupon on the mat picks the holes, and saving it writes what the chips do",
       %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    assert has_element?(view, "#fit-photo-pick")

    upload(view, Path.join(@fixtures, "peg-in-010.jpg"))

    assert has_element?(view, "#fit-photo-read", "Slides into .10, press not tried")
    assert has_element?(view, "#slip-010 input[checked]")
    assert has_element?(view, "#press-none input[checked]")
    refute has_element?(view, "#fit-save[disabled]")

    view |> form("#fit-form", fit: %{printer: "x1c"}) |> render_submit()
    assert has_element?(view, "#fit-saved", "now slides at 0.10 mm")
    refute has_element?(view, "#fit-photo-read")

    # Another tenant, new to fits too, picks the same chips by hand.
    %{conn: by_hand, scope: other} = register_and_log_in_user(%{conn: build_conn()})
    {:ok, chips, _html} = live(by_hand, ~p"/fit")

    chips
    |> form("#fit-form", fit: %{printer: "x1c", material: "pla", slip: "0.10", press: ""})
    |> render_submit()

    from_photo = Settings.fit(scope, "x1c", "pla")
    assert %{"slip" => 0.1, "tried" => ["slip"]} = from_photo

    assert Map.delete(from_photo, "measured_at") ==
             Map.delete(Settings.fit(other, "x1c", "pla"), "measured_at")
  end

  test "a photo without the mat is refused with a retake on the mat", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    upload(view, Application.app_dir(:clay, "priv/static/gallery/fit-coupon/holes.png"))

    assert has_element?(view, "#fit-photo-error", "No Clay mat markers found")
    assert has_element?(view, "#fit-photo-error", "Photograph the whole mat")
    assert has_element?(view, "#fit-photo-pick", "Try another photo")
    refute has_element?(view, "#fit-photo-read")
    assert has_element?(view, "#fit-save[disabled]")
    assert Settings.fit(scope, "x1c", "pla")["source"] == "default"
  end

  @tag :capture_log
  test "a HEIC photo Clay fails to convert keeps the page and says to try again",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")

    view
    |> file_input("#fit-form", :coupon_photo, [
      %{name: "coupon.heic", content: "not a HEIC photo", type: "image/heic"}
    ])
    |> render_upload("coupon.heic")

    release_read()
    render_async(view, 60_000)
    assert has_element?(view, "#fit-photo-error", "Take another photo, or pick the holes below")
    assert has_element?(view, "#fit-photo-pick", "Try another photo")
  end

  @tag :capture_log
  @tag :tmp_dir
  test "clay-py failing, not refusing, says to try again rather than how it failed",
       %{conn: conn, tmp_dir: tmp} do
    put_env(:py_project, failing_clay_py(tmp))
    {:ok, view, _html} = live(conn, ~p"/fit")
    upload(view, Path.join(@fixtures, "peg-in-010.jpg"))

    # The fake ran and sent its error event, rather than uv failing to start
    # it, which would show the same copy. The log line that names the error
    # is redacted in tests.
    assert ["fit-coupon", "--image", _photo] =
             tmp |> Path.join("py/ran") |> File.read!() |> String.split("\n", trim: true)

    assert has_element?(view, "#fit-photo-error", "Take another photo, or pick the holes below")
    refute has_element?(view, "#fit-photo-error", "ValueError")
    assert has_element?(view, "#fit-photo-pick", "Try another photo")
  end

  test "a file Clay can't read as an image is refused by the name the user gave it",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")

    view
    |> file_input("#fit-form", :coupon_photo, [
      %{name: "coupon.jpg", content: "the .10 hole", type: "image/jpeg"}
    ])
    |> render_upload("coupon.jpg")

    release_read()
    render_async(view, 60_000)
    assert has_element?(view, "#fit-photo-error", "Can't read coupon.jpg as an image.")
  end

  test "a file that isn't a JPEG, PNG or HEIC photo leaves the row ready for another",
       %{conn: conn} do
    for {name, type} <- [
          {"notes.txt", "text/plain"},
          {"coupon.gif", "image/gif"},
          {"coupon.webp", "image/webp"},
          {"coupon.svg", "image/svg+xml"}
        ] do
      {:ok, view, _html} = live(conn, ~p"/fit")

      view
      |> file_input("#fit-form", :coupon_photo, [
        %{name: name, content: "the .10 hole", type: type}
      ])
      |> render_upload(name)

      assert has_element?(view, "#fit-photo", "Clay reads JPEG, PNG and HEIC photos."), name
      assert has_element?(view, "#fit-photo-pick", "Read the holes from a photo"), name
      refute has_element?(view, "#fit-photo-pick", "Uploading the photo"), name
    end
  end

  @tag canned: true
  test "picking other holes after a read drops the read notice", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    upload(view, Path.join(@fixtures, "peg-in-010.jpg"))
    assert has_element?(view, "#fit-photo-read")

    view |> form("#fit-form", fit: %{slip: "0.15"}) |> render_change()
    refute has_element?(view, "#fit-photo-read")
    assert has_element?(view, "#slip-015 input[checked]")
  end

  @tag canned: true
  test "holes picked while the photo is read stand when the read lands", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    start_read(view, Path.join(@fixtures, "peg-in-010.jpg"))
    assert has_element?(view, "#fit-photo-pick", "Reading the coupon")

    view |> form("#fit-form", fit: %{slip: "0.15"}) |> render_change()
    assert has_element?(view, "#fit-photo-pick", "Read the holes from a photo")

    release_read()
    render_async(view, 60_000)
    assert has_element?(view, "#slip-015 input[checked]")
    refute has_element?(view, "#slip-010 input[checked]")
    refute has_element?(view, "#fit-photo-read")
  end

  @tag canned: true
  test "a fit saved while the photo is read stays saved when the read lands",
       %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    start_read(view, Path.join(@fixtures, "peg-in-010.jpg"))

    view |> form("#fit-form", fit: %{printer: "x1c", slip: "0.15"}) |> render_submit()
    assert has_element?(view, "#fit-saved", "now slides at 0.15 mm")

    release_read()
    render_async(view, 60_000)
    assert has_element?(view, "#fit-saved", "now slides at 0.15 mm")
    refute has_element?(view, "#fit-photo-read")
    refute has_element?(view, "#slip-010 input[checked]")
    assert Settings.fit(scope, "x1c", "pla")["slip"] == 0.15
  end

  @tag canned: true
  test "a save refused while the photo is read drops the read all the same", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    start_read(view, Path.join(@fixtures, "peg-in-010.jpg"))

    view |> form("#fit-form", fit: %{printer: "x1c"}) |> render_submit()
    assert has_element?(view, "#fit-error", "Pick the tightest hole the peg slides into")

    release_read()
    render_async(view, 60_000)
    assert has_element?(view, "#fit-error")
    refute has_element?(view, "#fit-photo-read")
    refute has_element?(view, "#slip-010 input[checked]")
  end

  @tag canned: true
  test "another photo drops the holes the last one read", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    upload(view, Path.join(@fixtures, "peg-in-010.jpg"))
    assert has_element?(view, "#slip-010 input[checked]")

    upload(view, Application.app_dir(:clay, "priv/static/gallery/fit-coupon/holes.png"))
    assert has_element?(view, "#fit-photo-error", "No Clay mat markers found")
    refute has_element?(view, "#slip-010 input[checked]")
    assert has_element?(view, "#fit-save[disabled]")
  end

  @tag canned: true
  test "a tab closed while the photo is read leaves no copy of it", %{conn: conn} do
    # Plug.Upload keeps every process's files in one folder.
    folder = Path.dirname(Plug.Upload.random_file!("fit-photo-test"))
    copies = fn -> Path.wildcard(Path.join(folder, "clay-fit-photo-*")) end
    before = copies.()

    {:ok, view, _html} = live(conn, ~p"/fit")
    start_read(view, Path.join(@fixtures, "peg-in-010.jpg"))
    assert [copy] = copies.() -- before

    # A closed tab ends the page with the read still running.
    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    GenServer.stop(view.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :closed}}

    # Plug.Upload deletes a process's files once its server hears it ended,
    # which can come after the test's own messages to the server.
    upload = PartitionSupervisor.whereis_name({Plug.Upload, view.pid})
    assert deleted?(copy, upload)
  end

  defp deleted?(path, server, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    _ = :sys.get_state(server)

    cond do
      not File.exists?(path) -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> deleted?(path, server, deadline)
    end
  end

  defp release_read do
    if reader = Process.delete(:coupon_reader), do: send(reader, :read)
  end

  test "hosted Clay keeps to the ladders", %{conn: conn} do
    put_env(:hosted, true)
    put_env(:role, :control)

    {:ok, view, _html} = live(conn, ~p"/fit")
    assert has_element?(view, "#slip-010")
    refute has_element?(view, "#fit-photo")
  end

  # A clay-py whose fit-coupon fails as a tool does, not as a refusal: an
  # error event and exit 1. It writes its arguments to `ran` beside it.
  defp failing_clay_py(tmp) do
    project = Path.join(tmp, "py")
    File.mkdir_p!(project)

    File.write!(Path.join(project, "pyproject.toml"), """
    [project]
    name = "failing-clay-py"
    version = "0"
    requires-python = ">=3.8"

    [tool.uv]
    package = false
    """)

    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    {_, 0} = System.cmd(uv, ["venv", "--quiet", Path.join(project, ".venv")])
    bin = Path.join(project, ".venv/bin/clay-py")

    File.write!(bin, """
    #!/bin/sh
    printf '%s\\n' "$@" > '#{Path.join(project, "ran")}'
    echo '{"event": "error", "message": "ValueError: operands could not be broadcast"}'
    exit 1
    """)

    File.chmod!(bin, 0o755)
    project
  end
end
