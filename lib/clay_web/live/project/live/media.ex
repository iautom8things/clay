defmodule ClayWeb.Project.Live.Media do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Assembly
  alias Clay.Chat
  alias Clay.Jobs
  alias Clay.Pipeline
  alias Clay.Studio
  alias Clay.Tracing
  alias ClayWeb.SceneActions
  alias ClayWeb.Chat.Composer
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.HeldRequest
  alias ClayWeb.Project.Live.ToolPanels
  alias ClayWeb.Project.Live.Shared
  alias ClayWeb.ProjectLive
  require Logger

  def init(socket) do
    socket
    |> assign(
      snapshots: [],
      mats: nil,
      trace: nil,
      trace_open: false,
      trace_picks: %{},
      trace_queue: [],
      trace_active: nil,
      media_files: [],
      media_build: true,
      media_agent: true
    )
    |> allow_upload(:media, upload_opts(max_entries: Clay.Uploads.max_entries(120)))
    |> allow_upload(
      :attach,
      upload_opts(
        max_entries: Composer.max_entries(),
        auto_upload: true,
        progress: &attach_progress/3
      )
    )
    |> allow_upload(
      :object_mesh,
      upload_opts(
        accept: SceneActions.import_accept(),
        max_entries: Clay.Uploads.max_entries(1),
        auto_upload: true
      )
    )
    # A photo of the Clay mat starts tracing as soon as it's up.
    |> allow_upload(
      :trace,
      Clay.Uploads.options(
        accept: ~w(image/* .jpg .jpeg .png .heic .heif),
        max_entries: Clay.Uploads.max_entries(1),
        max_file_size: Clay.Uploads.max_file_size(80_000_000),
        auto_upload: true,
        progress: &upload_progress/3
      )
    )
    # A photo of a printed part on the Clay mat opens a fit claim as soon as it's up.
    |> allow_upload(
      :fit_photo,
      Clay.Uploads.options(
        accept: ~w(image/* .jpg .jpeg .png .heic .heif),
        max_entries: Clay.Uploads.max_entries(1),
        max_file_size: Clay.Uploads.max_file_size(80_000_000),
        auto_upload: true,
        progress: &upload_progress/3
      )
    )
    # A photo or a pasted image for the Texture panel.
    |> allow_upload(
      :texture_image,
      Clay.Uploads.options(
        accept: ~w(image/* .jpg .jpeg .png .webp .heic .heif),
        max_entries: Clay.Uploads.max_entries(1),
        max_file_size: Clay.Uploads.max_file_size(60_000_000),
        auto_upload: true,
        progress: &upload_progress/3
      )
    )
  end

  def load(socket) do
    if connected?(socket) do
      socket
      |> assign(trace_error: trace_failure(socket.assigns.jobs))
      |> refresh()
      |> load_trace()
      # The mat PDFs are made once, the first time anyone asks.
      |> start_async(:mats, fn -> mat_urls() end)
    else
      project = socket.assigns.project

      assign(socket,
        trace_error: nil,
        media: [],
        ref_url:
          Clay.Project.reference?(project) &&
            Clay.Project.url(project, Clay.Project.reference_glb(project)),
        ref_bbox: nil
      )
    end
  end

  def refresh(socket) do
    project = socket.assigns.project

    socket
    |> assign(
      media: photos(project),
      media_files: non_image_files(project),
      ref_url:
        Clay.Project.reference?(project) &&
          Clay.Project.url(project, Clay.Project.reference_glb(project)),
      ref_bbox: ref_bbox(project)
    )
  end

  # A render during upload keeps the typed composer text, media switch choices,
  # and unblocks handed-off auto-sends if an invalid entry was rejected alongside valid files.
  def handle_project_event("validate_media", %{"text" => text}, socket) when is_binary(text) do
    {:noreply, socket |> assign(composer: to_form(%{"text" => text})) |> send_if_attached()}
  end

  def handle_project_event("validate_media", %{"_target" => target} = params, socket) do
    socket =
      if Enum.any?(target, &(&1 in ["build", "agent"])) or Map.has_key?(params, "media_form") do
        assign(socket,
          media_build: params["build"] in ["true", "on", true],
          media_agent: params["agent"] in ["true", "on", true]
        )
      else
        socket
      end

    {:noreply, send_if_attached(socket)}
  end

  def handle_project_event("validate_media", _, socket),
    do: {:noreply, send_if_attached(socket)}

  def handle_project_event("upload_media", params, socket) do
    if Clay.Hosted.enabled?() do
      {:noreply,
       consume_staged(socket, :media, %{"action" => "upload_media", "params" => params})}
    else
      upload_media_local(params, socket)
    end
  end

  def handle_project_event("rescale", %{"axis" => axis, "mm" => mm}, socket) do
    project = socket.assigns.project

    with {mm, _} when mm > 0 <- Float.parse(mm) do
      Jobs.start(project.id, "rescale", fn update ->
        update.(stage: "rescaling to #{mm} mm on #{axis}")

        case Studio.rescale_reference(project, axis, mm) do
          {:ok, _} -> {:ok, "rescaled"}
          error -> error
        end
      end)
    end

    {:noreply, assign(socket, jobs: Jobs.list(project.id))}
  end

  # Taking a file off a handed-off request leaves the sending to the user.
  def handle_project_event("cancel_upload", %{"ref" => ref, "name" => "attach"}, socket),
    do:
      {:noreply,
       socket
       |> cancel_upload(:attach, ref)
       |> assign(send_when_attached: nil)
       |> HeldRequest.put_state(:draft)}

  def handle_project_event("cancel_upload", %{"ref" => ref, "name" => name}, socket) do
    {:noreply, cancel_upload(socket, String.to_existing_atom(name), ref)}
  end

  # ---- tracing on the Clay mat ------------------------------------------------

  def handle_project_event("trace_show", _, socket),
    do: {:noreply, assign(socket, trace_open: true)}

  def handle_project_event("trace_pick_photo", %{"path" => path}, socket) when is_binary(path) do
    if path in socket.assigns.trace_queue do
      {:noreply, start_trace_photo(socket, path)}
    else
      {:noreply, socket}
    end
  end

  def handle_project_event("trace_remove_photo", %{"path" => path}, socket)
      when is_binary(path) do
    queue = Enum.reject(socket.assigns.trace_queue, &(&1 == path))

    active =
      if socket.assigns.trace_active == path,
        do: List.first(queue),
        else: socket.assigns.trace_active

    {:noreply, assign(socket, trace_queue: queue, trace_active: active)}
  end

  def handle_project_event("trace_picks", %{"picks" => picks}, socket) when is_map(picks) do
    {:noreply, update(socket, :trace_picks, &SceneActions.merge_picks(&1, picks))}
  end

  def handle_project_event("trace_picks", _, socket), do: {:noreply, socket}

  def handle_project_event("trace_add", _params, %{assigns: %{trace: nil}} = socket),
    do: {:noreply, socket}

  def handle_project_event("trace_add", params, socket) do
    %{project: project, trace: trace, objects: objects} = socket.assigns
    picks = SceneActions.merge_picks(socket.assigns.trace_picks, params["picks"] || %{})
    in_scene = SceneActions.traced_in_scene(trace.objects, objects)
    chosen = SceneActions.trace_chosen(trace.objects, picks, in_scene)

    case Tracing.add_objects(project, trace.outlines, chosen) do
      {:ok, added} ->
        noun = if length(added) == 1, do: "fixture", else: "fixtures"
        # Should one be deleted later, it comes back unpicked.
        picks = Enum.reduce(chosen, picks, &put_in(&2, [&1["id"], "on"], false))

        {:noreply,
         socket
         |> assign(trace_open: false, trace_picks: picks, tab: "objects")
         |> Editing.load_scene()
         |> Editing.load_params()
         |> Editing.start_render()
         |> Shared.show_toast("Added #{length(added)} traced #{noun}")}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_project_event("viewer:snapshot", %{"png" => png} = snapshot, socket) do
    %{project: project, objects: objects} = socket.assigns

    case SceneActions.store_snapshot(project, png) do
      {:ok, path} ->
        snap = %{path: path, note: SceneActions.view_note(path, snapshot, objects)}
        {:noreply, socket |> update(:snapshots, &(&1 ++ [snap])) |> Shared.set_tab("chat")}

      :error ->
        {:noreply, put_flash(socket, :error, "That view couldn't be saved.")}
    end
  end

  # A surface picked in the viewer's Select surface mode (docs/PLUGINS.md 4.13) is saved for a
  # plugin's region, and goes to the agent as a snapshot whose note names it.
  def handle_project_event(
        "viewer:selection",
        %{"object" => id, "triangles" => faces} = params,
        socket
      ) do
    %{project: project, objects: objects} = socket.assigns

    with {:ok, sel} <- Clay.Selections.save(project, id, faces),
         {:ok, path} <- SceneActions.store_snapshot(project, params["png"]) do
      note = SceneActions.view_note(path, params, objects) <> " [#{Clay.Selections.note(sel)}]"
      snap = %{path: path, note: note}

      {:reply, %{id: sel["id"]},
       socket |> update(:snapshots, &(&1 ++ [snap])) |> assign(tab: "chat")}
    else
      {:error, msg} ->
        {:reply, %{error: msg}, put_flash(socket, :error, "Couldn't keep that surface: #{msg}.")}

      :error ->
        {:reply, %{error: "no picture"},
         put_flash(socket, :error, "That view couldn't be saved.")}
    end
  end

  def handle_project_event("remove_snapshot", %{"path" => path}, socket) do
    {gone, keep} = Enum.split_with(socket.assigns.snapshots, &(&1.path == path))
    Enum.each(gone, &File.rm(Path.join(socket.assigns.project.dir, &1.path)))
    {:noreply, assign(socket, snapshots: keep)}
  end

  def handle_project_event("media_file_use", %{"path" => rel}, socket) when is_binary(rel) do
    project = socket.assigns.project

    case safe_media_path(project, rel) do
      {:ok, abs} ->
        name = display_media_name(rel)

        if Pipeline.kind(abs) in [:mesh, :video] do
          {:noreply,
           socket
           |> start_reference([abs], agent: false)
           |> Shared.show_toast("Using #{name} as reference")}
        else
          current = to_string(socket.assigns.composer[:text].value || "") |> String.trim()
          note = "Use #{rel} (#{name})"
          text = if current == "", do: "#{note}: ", else: "#{current}\n#{note}"

          {:noreply,
           socket
           |> assign(composer: to_form(%{"text" => text}))
           |> Shared.set_tab("chat")
           |> push_event("composer:focus", %{detent: "medium"})}
        end

      :error ->
        {:noreply, put_flash(socket, :error, "That file is no longer in project media.")}
    end
  end

  def handle_project_event("media_file_use", _, socket), do: {:noreply, socket}

  def handle_project_event("media_file_remove", %{"path" => rel}, socket) when is_binary(rel) do
    project = socket.assigns.project

    case safe_media_path(project, rel) do
      {:ok, abs} ->
        name = display_media_name(rel)
        File.rm(abs)

        {:noreply,
         socket
         |> assign(media: photos(project), media_files: non_image_files(project))
         |> Shared.show_toast("Removed #{name}")}

      :error ->
        {:noreply, assign(socket, media: photos(project), media_files: non_image_files(project))}
    end
  end

  def handle_project_event("media_file_remove", _, socket), do: {:noreply, socket}

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Media event #{inspect(event)}")
    {:noreply, socket}
  end

  def info({:trace, {:ok, trace}}, socket) do
    {:noreply,
     assign(socket,
       trace: trace,
       trace_picks: default_picks(trace.objects, socket.assigns.objects),
       trace_error: nil
     )}
  end

  def info({:trace, {:error, msg}}, socket),
    do: {:noreply, assign(socket, trace_error: to_string(msg))}

  def async(:mats, {:ok, mats}, socket), do: {:noreply, assign(socket, mats: mats)}

  def async(:mats, {:exit, _reason}, socket), do: {:noreply, assign(socket, mats: %{})}

  def mat_urls do
    for paper <- ~w(letter a4),
        {:ok, url} <- [Tracing.mat_path(paper)],
        into: %{},
        do: {paper, url}
  end

  # The newest trace, folded away, so a phone that reconnects after tracing can still add it.
  def load_trace(socket) do
    project = socket.assigns.project

    with rel when is_binary(rel) <- Tracing.latest(project),
         {:ok, json} <- File.read(Path.join(project.dir, rel)),
         {:ok, %{"objects" => objects} = traced} when is_list(objects) <- Jason.decode(json) do
      preview = Path.join(Path.dirname(rel), "preview.png")

      trace = %{
        outlines: rel,
        preview: preview,
        objects: objects,
        warnings: traced["warnings"] || []
      }

      assign(socket,
        trace: trace,
        trace_open: false,
        trace_picks: default_picks(objects, socket.assigns.objects)
      )
    else
      _ -> socket
    end
  end

  # Tools already in the scene start unpicked, so adding the rest never doubles them.
  defp default_picks(traced, objects),
    do: SceneActions.default_picks(traced, SceneActions.traced_in_scene(traced, objects))

  def upload_progress(name, entry, %{assigns: %{area: area}} = socket) when area != nil,
    do:
      {:noreply,
       socket |> cancel_upload(name, entry.ref) |> ProjectLive.refuse_area("upload_media")}

  def upload_progress(name, entry, socket) do
    with :ok <- Clay.Authz.authorize(socket.assigns.current_scope, :write, socket.assigns.project) do
      state = Clay.Allowance.snapshot(socket.assigns.current_scope)
      socket = assign(socket, allowance: state)

      if state.read_only? do
        {:noreply,
         socket
         |> cancel_upload(name, entry.ref)
         |> ToolPanels.close_texture()
         |> assign(tab: "chat")
         |> put_flash(:error, "Your projects are read-only. The upload wasn't added.")}
      else
        case name do
          :trace -> trace_uploaded(name, entry, socket)
          :texture_image -> ToolPanels.texture_uploaded(name, entry, socket)
          :fit_photo -> Checks.fit_photo_uploaded(entry, socket)
        end
      end
    else
      _ -> {:noreply, redirect(socket, to: "/")}
    end
  end

  def attach_progress(:attach, %{done?: true} = entry, socket),
    do: {:noreply, socket |> HeldRequest.progress() |> convert_heic(entry) |> send_if_attached()}

  def attach_progress(:attach, _entry, socket), do: {:noreply, HeldRequest.progress(socket)}

  # A HEIC or HEIF photo turns into a JPEG as soon as it's up, so its chip can show it
  # and the agent can read it. It then waits with the other stored photos
  # (compare_images) for the next message. Hosted converts on the worker instead.
  defp convert_heic(socket, entry) do
    if Pipeline.heic?(entry.client_name) and not Clay.Hosted.enabled?() do
      project = socket.assigns.project

      stored =
        consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
          {:ok, Pipeline.store_upload(project, tmp, entry.client_name)}
        end)

      case stored do
        {:error, message} ->
          put_flash(socket, :error, message)

        path ->
          update(socket, :compare_images, &(&1 ++ [Path.relative_to(path, project.dir)]))
      end
    else
      socket
    end
  end

  # The composer submits as if Send were tapped, so the message takes the usual path.
  # A rejected entry never stalls auto-submission of the remaining valid files. A photo
  # converted on arrival has left the entries and counts as stored.
  def send_if_attached(%{assigns: %{send_when_attached: count}} = socket)
      when is_integer(count) do
    upload = socket.assigns.uploads.attach
    stored = length(socket.assigns.compare_images)

    {valid, invalid} =
      Enum.split_with(upload.entries, fn entry ->
        entry.valid? and upload_errors(upload, entry) == []
      end)

    {done, in_progress} = Enum.split_with(valid, & &1.done?)

    cond do
      in_progress != [] ->
        socket

      length(done) + stored >= count or invalid != [] ->
        socket =
          socket
          |> cancel_invalid_entries(:attach, invalid)
          |> assign(send_when_attached: nil)

        if done != [] or stored > 0,
          do: socket |> HeldRequest.put_state(:draft) |> push_event("composer:send", %{}),
          else: HeldRequest.put_state(socket, :missing)

      true ->
        socket
    end
  end

  def send_if_attached(socket), do: socket

  defp cancel_invalid_entries(socket, _name, []), do: socket

  defp cancel_invalid_entries(socket, name, invalid) do
    upload = socket.assigns.uploads[name]

    reasons =
      Enum.map_join(invalid, "; ", fn entry ->
        err = upload_errors(upload, entry) |> List.first() |> format_upload_error()
        "#{entry.client_name}: #{err}"
      end)

    socket = Enum.reduce(invalid, socket, &cancel_upload(&2, name, &1.ref))
    put_flash(socket, :error, "Skipped invalid upload(s): #{reasons}")
  end

  defp format_upload_error(:too_large), do: "too large"
  defp format_upload_error(:not_accepted), do: "file type not accepted"
  defp format_upload_error(:too_many_files), do: "too many files"
  defp format_upload_error(%{reason: reason}) when is_binary(reason), do: reason
  defp format_upload_error(nil), do: "rejected"
  defp format_upload_error(other), do: inspect(other)

  defp trace_uploaded(:trace, entry, socket) do
    if Clay.Hosted.enabled?() do
      socket =
        if entry.done?, do: consume_staged(socket, :trace, %{"action" => "trace"}), else: socket

      {:noreply, socket}
    else
      trace_uploaded_local(entry, socket)
    end
  end

  defp trace_uploaded_local(entry, socket) do
    if entry.done? do
      project = socket.assigns.project

      path =
        consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
          {:ok, Pipeline.store_upload(project, tmp, entry.client_name)}
        end)

      photo = Path.relative_to(path, project.dir)
      queue = Enum.uniq(socket.assigns.trace_queue ++ [photo])
      running? = Enum.any?(socket.assigns.jobs, &(&1.kind == "trace" and &1.status == :running))

      socket = assign(socket, trace_queue: queue, media: photos(project))

      socket =
        if running? do
          socket
        else
          start_trace_photo(socket, photo)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  defp start_trace_photo(socket, photo) do
    project = socket.assigns.project
    # A new photo answers the last one's failure.
    for %{kind: "trace", status: :error, id: id} <- socket.assigns.jobs,
        do: Jobs.dismiss(project.id, id)

    Jobs.start(project.id, "trace", fn update ->
      update.(stage: "finding the mat's markers")

      result =
        Tracing.run(project, photo,
          on_event: &update.(stage: &1["stage"] || "tracing", fraction: &1["fraction"])
        )

      Chat.broadcast(project.id, {:trace, result})

      with {:ok, r} <- result, do: {:ok, "traced #{length(r.objects)} outlines"}
    end)

    assign(socket, trace_active: photo, trace_error: nil, jobs: Jobs.list(project.id))
  end

  # The trace card shows a failed trace in full, after a reload too.
  def trace_failure(jobs),
    do: Enum.find_value(jobs, &(&1.kind == "trace" and &1.status == :error and &1.message))

  defp upload_media_local(params, socket) do
    project = socket.assigns.project

    paths =
      consume_uploaded_entries(socket, :media, fn %{path: tmp}, entry ->
        {:ok, Pipeline.store_upload(project, tmp, entry.client_name)}
      end)

    socket =
      if params["build"] == "true" and paths != [] do
        start_reference(socket, paths, agent: params["agent"] == "true")
      else
        socket
      end

    {:noreply, assign(socket, media: photos(project), media_files: non_image_files(project))}
  end

  def add_mesh_local(form, socket) do
    project = socket.assigns.project
    upload = socket.assigns.uploads.object_mesh

    invalid =
      Enum.filter(upload.entries, fn entry ->
        not entry.valid? or upload_errors(upload, entry) != []
      end)

    socket = cancel_invalid_entries(socket, :object_mesh, invalid)

    staged =
      consume_uploaded_entries(socket, :object_mesh, fn %{path: tmp}, entry ->
        cond do
          SceneActions.mesh_file?(entry.client_name) ->
            {:ok, {:mesh, SceneActions.store_mesh_upload(project, tmp, entry.client_name)}}

          SceneActions.step_file?(entry.client_name) ->
            {:ok, {:step, Pipeline.store_upload(project, tmp, entry.client_name)}}

          true ->
            {:ok, {:reference, Pipeline.store_upload(project, tmp, entry.client_name)}}
        end
      end)

    {importable, references} =
      Enum.split_with(staged, fn {kind, _} -> kind in [:mesh, :step] end)

    ref_rels =
      Enum.map(references, fn {:reference, path} -> Path.relative_to(path, project.dir) end)

    if ref_rels != [] do
      noun = if length(ref_rels) == 1, do: "file", else: "files"

      Chat.append(project, :status,
        text:
          "Saved #{length(ref_rels)} #{noun} to project media: #{Enum.map_join(ref_rels, ", ", &Path.basename/1)}.",
        level: "info"
      )
    end

    if importable != [] do
      label =
        if length(importable) == 1,
          do: "import object",
          else: "import #{length(importable)} objects"

      batch_size = length(importable)

      Jobs.start(project.id, label, fn update ->
        {added, failures} =
          importable
          |> Enum.with_index(1)
          |> Enum.reduce({[], []}, fn {{kind, path}, idx}, {added, failures} ->
            item_form = batch_item_form(form, batch_size, idx)

            case import_staged_item(project, kind, path, item_form, update) do
              {:ok, summary} -> {added ++ [summary], failures}
              {:error, reason} -> {added, failures ++ ["#{Path.basename(path)}: #{reason}"]}
            end
          end)

        if added != [] do
          update.(stage: "rendering the scene")
          Assembly.render(project, views: false)
        end

        case {added, failures} do
          {[single], []} ->
            {:ok, "added #{single}"}

          {[_ | _], []} ->
            {:ok, "added #{length(added)} objects"}

          {[_ | _], [_ | _]} ->
            {:ok,
             "added #{length(added)} objects (#{length(failures)} failed: #{Enum.join(failures, "; ")})"}

          {[], [_ | _]} ->
            {:error, Enum.join(failures, "; ")}
        end
      end)
    end

    socket =
      socket
      |> assign(
        sheet: nil,
        tab: if(importable != [], do: "objects", else: "media"),
        media: photos(project),
        media_files: non_image_files(project),
        jobs: Jobs.list(project.id)
      )

    socket =
      if importable == [] and ref_rels != [] do
        noun = if length(ref_rels) == 1, do: "file", else: "files"
        Shared.show_toast(socket, "Saved #{length(ref_rels)} #{noun} to Media")
      else
        socket
      end

    {:noreply, socket}
  end

  defp batch_item_form(form, 1, _idx), do: form

  defp batch_item_form(form, _count, idx) do
    case String.trim(form["name"] || "") do
      "" -> form
      base -> Map.put(form, "name", "#{base} #{idx}")
    end
  end

  defp import_staged_item(project, :mesh, path, form, update) do
    update.(stage: "reading #{Path.basename(path)}")

    with {:ok, obj, done} <- SceneActions.import_mesh(project, [], path, form, update) do
      size = Enum.map_join(done["bbox_mm"] || [], " × ", &Shared.fmt/1)
      {:ok, "#{obj.name} (#{size} mm)"}
    end
  end

  defp import_staged_item(project, :step, path, form, update) do
    SceneActions.import_step(project, path, form, update)
  end

  # ---- helpers -------------------------------------------------------------

  @photo_exts ~w(.jpg .jpeg .png .webp)

  # Viewer snapshots are stored in media/ too, but they aren't photos of the object.
  def photos(project),
    do: project |> Studio.media() |> Enum.reject(&(Path.basename(&1) =~ ~r/^view_\d+\.png$/))

  def non_image_files(project) do
    Path.wildcard(Path.join(Clay.Project.clay_dir(project), "media/*"))
    |> Enum.filter(fn path ->
      base = Path.basename(path)

      File.regular?(path) and
        not String.starts_with?(base, ".") and
        String.downcase(Path.extname(path)) not in @photo_exts
    end)
    |> Enum.sort_by(&File.stat!(&1, time: :posix).mtime, :desc)
    |> Enum.map(&Path.relative_to(&1, project.dir))
  end

  defp safe_media_path(project, rel) do
    media_root = Path.expand(Clay.Project.media_dir(project))
    abs = Path.expand(rel, project.dir)

    if Path.dirname(abs) == media_root and File.regular?(abs) do
      {:ok, abs}
    else
      :error
    end
  end

  defp display_media_name(path), do: ClayWeb.Project.MediaPanel.display_media_name(path)

  def upload_opts(opts) do
    Keyword.merge(
      [
        accept: Composer.upload_accept(),
        max_file_size: Composer.max_file_size(),
        chunk_size: 1_000_000,
        chunk_timeout: 60_000
      ],
      opts
    )
    |> Clay.Uploads.options()
  end

  def consume_staged(socket, upload, purpose) do
    project = socket.assigns.project

    results =
      consume_uploaded_entries(socket, upload, fn metadata, entry ->
        {:ok, Clay.Uploads.record(project, metadata, entry, purpose)}
      end)

    case {results, Enum.find(results, &match?({:error, _}, &1))} do
      {[], _} -> socket
      {_, {:error, message}} -> put_flash(socket, :error, message)
      _ -> put_flash(socket, :info, "Waiting for file processing")
    end
  end

  # A STEP, SCAD or reference file goes to the agent by path (inert in .clay/media),
  # and so does a mesh sent with words: "fix this and split it" is about the file itself,
  # which the agent adds as a part. A mesh or video sent alone builds a reference, and
  # the agent starts when it's ready.
  def consume_attachments(socket, typed?) do
    if Clay.Hosted.enabled?() do
      {consume_staged(socket, :attach, %{"action" => "attach", "typed" => typed?}), [], []}
    else
      consume_local_attachments(socket, typed?)
    end
  end

  defp consume_local_attachments(socket, typed?) do
    project = socket.assigns.project

    stored =
      consume_uploaded_entries(socket, :attach, fn %{path: tmp}, entry ->
        {:ok, Pipeline.store_upload(project, tmp, entry.client_name)}
      end)

    {images, rest} = Enum.split_with(stored, &(Pipeline.kind(&1) == :image))

    {files, other} =
      Enum.split_with(rest, fn path ->
        kind = Pipeline.kind(path)

        kind in [:step, :scad, :unknown] or
          (typed? and kind == :mesh) or
          (socket.assigns.area != nil and kind in [:mesh, :video])
      end)

    socket =
      socket
      |> assign(media: photos(project), media_files: non_image_files(project))
      |> then(fn s -> if other != [], do: start_reference(s, other, agent: true), else: s end)

    rel = &Path.relative_to(&1, project.dir)
    {socket, Enum.map(images, rel), Enum.map(files, rel)}
  end

  defp start_reference(%{assigns: %{area: area}} = socket, _paths, _opts) when area != nil,
    do: ProjectLive.refuse_area(socket, "upload_media")

  defp start_reference(socket, paths, opts) do
    case Pipeline.build_reference(socket.assigns.project, paths, opts) do
      {:error, message} -> put_flash(socket, :error, message)
      _ -> socket
    end
  end

  def attached_note(path) do
    label =
      case Pipeline.kind(path) do
        :step -> "STEP"
        :scad -> "OpenSCAD"
        :mesh -> "mesh"
        :video -> "video"
        _ -> "file"
      end

    "Attached #{path} (#{label})."
  end

  def ref_bbox(project) do
    case Studio.reference_meta(project) do
      {:ok, %{"normalize" => %{"bbox_mm" => bbox}}} -> bbox
      _ -> nil
    end
  end
end
