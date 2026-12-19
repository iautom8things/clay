defmodule ClayWeb.Project.MediaPanel do
  @moduledoc """
  The Media tab (DESIGN.md 7.6): photos, video or a scan go in through one
  drop tile, upload with a ring each, and two switches say what happens next.
  Tracing tools on the Clay mat is a row that opens its sheet
  (`ClayWeb.TraceComponents`). A reference mesh shows its size and can be set
  to its real size; the photos sit in a grid.
  """
  use ClayWeb, :html

  alias Clay.Project
  alias ClayWeb.{ChatOnly, TraceComponents}

  attr :project, :any, required: true
  attr :upload, :any, required: true, doc: "the :media upload"
  attr :media, :list, required: true, doc: "project-relative photo and frame paths"
  attr :media_files, :list, default: [], doc: "project-relative scan, mesh, and video paths"
  attr :media_build, :boolean, default: true
  attr :media_agent, :boolean, default: true
  attr :allowance_estimate, :any, default: nil
  attr :ref_url, :any, default: nil
  attr :ref_bbox, :any, default: nil
  attr :trace, :map, default: nil
  attr :trace_job, :any, default: nil
  attr :trace_error, :string, default: nil
  attr :in_scene, :map, default: %{}

  def panel(assigns) do
    agent_name =
      if Clay.Hosted.enabled?() do
        ChatOnly.agent_name()
      else
        String.capitalize(assigns.project.agent_backend || "claude")
      end

    assigns =
      assign(assigns,
        hosted: Clay.Hosted.enabled?(),
        mac: Clay.Hosted.mac?(),
        agent_start: "Let #{agent_name} start when it's ready",
        analysis: Path.wildcard(Project.path(assigns.project, "analysis/*.png"))
      )

    ~H"""
    <div id="media-tab" class="k-on-surface flex-1 min-h-0 overflow-y-auto overscroll-contain">
      <div class="px-4 pt-2 pb-10 space-y-6">
        <ClayWeb.AllowanceComponents.estimate
          :if={@allowance_estimate}
          estimate={@allowance_estimate}
        />
        <.form
          for={%{}}
          id="media-upload"
          phx-submit="upload_media"
          phx-change="validate_media"
          class="space-y-4"
        >
          <label class="drop-tile" phx-drop-target={@upload.ref}>
            <span class="drop-tile-glyph"><.glyph name="hero-camera" class="size-7" /></span>
            <span class="text-headline">
              {if @hosted, do: "Photos or a scan", else: "Photos, videos, scans or files"}
            </span>
            <span id="media-upload-hint" class="text-footnote text-label-2 max-w-[32ch]">
              <%= cond do %>
                <% @hosted -> %>
                  Photos up to 25 MB, meshes up to 50 MB, STEP files up to 100 MB.
                <% @mac -> %>
                  Drop as many files as you want. 8 or more photos all around give a real 3D reference.
                <% true -> %>
                  Drop as many files as you want. Photos or videos give a rough 3D guess; USDZ scans need Clay on a Mac.
              <% end %>
            </span>
            <.live_file_input upload={@upload} class="sr-only" />
          </label>

          <.notice :for={err <- upload_errors(@upload)} tone="fail">
            {upload_error(err)}
          </.notice>

          <div :if={@upload.entries != []} class="space-y-4">
            <.group header={count(length(@upload.entries), "file")}>
              <.list_row
                :for={entry <- @upload.entries}
                title={entry.client_name}
                subtitle={entry_line(@upload, entry)}
              >
                <:leading>
                  <span class="media-entry">
                    <.glyph
                      :if={upload_errors(@upload, entry) != []}
                      name="hero-exclamation-circle"
                      class="size-5 text-fail-text"
                    />
                    <.live_img_preview
                      :if={
                        upload_errors(@upload, entry) == [] and
                          String.starts_with?(entry.client_type, "image/")
                      }
                      entry={entry}
                      class="media-entry-img"
                    />
                    <.glyph
                      :if={
                        upload_errors(@upload, entry) == [] and
                          !String.starts_with?(entry.client_type, "image/")
                      }
                      name={
                        if String.starts_with?(entry.client_type, "video/"),
                          do: "hero-video-camera",
                          else: "hero-cube-transparent"
                      }
                      class="size-5 text-label-2"
                    />
                    <span
                      :if={
                        upload_errors(@upload, entry) == [] and entry.progress > 0 and
                          entry.progress < 100
                      }
                      class="media-entry-ring"
                    >
                      <.ring value={entry.progress / 100} size="md" label="Uploading" />
                    </span>
                  </span>
                </:leading>
                <:trailing>
                  <.icon_button
                    icon="hero-x-mark-mini"
                    label={"Remove #{entry.client_name}"}
                    size="sm"
                    tooltip={false}
                    phx-click="cancel_upload"
                    phx-value-ref={entry.ref}
                    phx-value-name="media"
                  />
                </:trailing>
              </.list_row>
            </.group>
            <.group>
              <input type="hidden" name="media_form" value="1" />
              <.list_row
                as="label"
                title="Build a 3D reference"
                subtitle={if @hosted, do: "From an uploaded mesh", else: "From the photos or video"}
              >
                <:trailing>
                  <.switch name="build" checked={@media_build} label="Build a 3D reference" />
                </:trailing>
              </.list_row>
              <.list_row as="label" title={@agent_start}>
                <:trailing>
                  <.switch name="agent" checked={@media_agent} label={@agent_start} />
                </:trailing>
              </.list_row>
            </.group>
            <.button
              :if={!@allowance_estimate}
              type="submit"
              variant="filled"
              size="lg"
              block
              icon="hero-arrow-up-tray"
            >
              {upload_label(@upload.entries)}
            </.button>
          </div>
        </.form>

        <.group>
          <TraceComponents.trace_row
            trace={@trace}
            job={@trace_job}
            error={@trace_error}
            in_scene={@in_scene}
          />
        </.group>

        <.group :if={@ref_url} id="reference" header="Reference mesh">
          <.list_row :if={@ref_bbox} title="Size now">
            <:trailing>{Enum.map_join(@ref_bbox, " × ", &mm/1)} mm</:trailing>
          </.list_row>
          <ChatOnly.fieldset>
            <.form for={%{}} id="rescale-form" phx-submit="rescale">
              <.list_row title="Real size along">
                <:trailing>
                  <.picker
                    name="axis"
                    value="longest"
                    options={[{"Longest side", "longest"}, {"X", "x"}, {"Y", "y"}, {"Height", "z"}]}
                    label="Measure along"
                  />
                </:trailing>
              </.list_row>
              <.list_row title="Is">
                <:trailing>
                  <.number_field name="mm" step="0.1" min="0" unit="mm" label="Real size" required />
                  <.button type="submit" size="sm" variant="tinted">Set</.button>
                </:trailing>
              </.list_row>
            </.form>
          </ChatOnly.fieldset>
        </.group>
        <div :if={@analysis != []} class="grid grid-cols-2 gap-2">
          <a :for={img <- @analysis} href={Project.url(@project, img)} target="_blank">
            <.thumbnail src={Project.url(@project, img)} alt="Reference analysis" aspect="4:3" />
          </a>
        </div>

        <.group
          :if={@media_files != []}
          id="media-files"
          header={count(length(@media_files), "uploaded file")}
        >
          <div
            :for={f <- @media_files}
            id={"media-file-#{media_file_id(f)}"}
            class="k-row k-row-2 k-row-lead"
          >
            <span class="k-row-icon" data-tone="neutral">
              <.glyph name={file_icon(f)} class="size-4.5" />
            </span>
            <span class="k-row-main">
              <a
                href={Project.url(@project, Path.join(@project.dir, f))}
                target="_blank"
                rel="noopener noreferrer"
                title={f}
                class="k-row-title block k-trunc hover:text-tint"
              >
                {display_media_name(f)}
              </a>
              <span class="k-row-sub block">{file_meta(@project, f)}</span>
            </span>
            <span :if={!@hosted} class="k-row-trail">
              <.button
                id={"media-file-use-#{media_file_id(f)}"}
                size="sm"
                variant="tinted"
                phx-click="media_file_use"
                phx-value-path={f}
              >
                Use
              </.button>
              <.icon_button
                id={"media-file-remove-#{media_file_id(f)}"}
                icon="hero-trash"
                label={"Remove #{display_media_name(f)}"}
                size="sm"
                variant="plain"
                tooltip={false}
                phx-click="media_file_remove"
                phx-value-path={f}
              />
            </span>
          </div>
        </.group>

        <section :if={@media != []} id="media-photos" class="space-y-1.5">
          <h3 class="text-footnote text-label-2 font-medium px-4">
            {count(length(@media), "photo")}{if length(@media) > 40, do: ", the first 40 shown"}
          </h3>
          <div class="grid grid-cols-4 gap-1.5">
            <a
              :for={m <- Enum.take(@media, 40)}
              href={Project.url(@project, Path.join(@project.dir, m))}
              target="_blank"
              class="media-photo"
            >
              <img src={Project.url(@project, Path.join(@project.dir, m))} alt="" loading="lazy" />
            </a>
          </div>
        </section>
      </div>
    </div>
    """
  end

  defp entry_line(upload, entry) do
    case upload_errors(upload, entry) do
      [err | _] -> upload_error(err)
      [] when entry.progress == 0 -> "Ready to upload"
      [] when entry.progress < 100 -> "Uploading, #{entry.progress}%"
      [] -> "Uploaded"
    end
  end

  defp file_icon(path) do
    case String.downcase(Path.extname(path)) do
      ext when ext in ~w(.mp4 .mov .webm) -> "hero-video-camera"
      ".scad" -> "hero-code-bracket"
      ext when ext in ~w(.stl .3mf .obj .glb .gltf .usdz .step .stp) -> "hero-cube-transparent"
      _ -> "hero-document-text"
    end
  end

  defp file_meta(project, rel) do
    ext =
      case rel |> Path.extname() |> String.trim_leading(".") |> String.upcase() do
        "" -> "FILE"
        other -> other
      end

    case File.stat(Path.join(project.dir, rel)) do
      {:ok, %{size: bytes}} -> "#{ext} · #{format_bytes(bytes)}"
      _ -> ext
    end
  end

  defp format_bytes(bytes) when bytes >= 1_048_576,
    do: "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 1)} MB"

  defp format_bytes(bytes) when bytes >= 1_024,
    do: "#{:erlang.float_to_binary(bytes / 1_024, decimals: 1)} KB"

  defp format_bytes(bytes), do: "#{bytes} B"

  defp media_file_id(rel) do
    rel
    |> Path.basename()
    |> String.replace(~r/[^a-zA-Z0-9_-]/, "-")
  end

  def display_media_name(path) do
    base = Path.basename(path)

    case Regex.replace(~r/\A(?:\d{6,}_\d+_|[0-9a-f-]{8,}_)/i, base, "") do
      "" -> base
      clean -> clean
    end
  end

  defp upload_label([_]), do: "Upload 1 file"
  defp upload_label(entries), do: "Upload #{length(entries)} files"

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp mm(v) when is_number(v) and abs(v) >= 100, do: Integer.to_string(round(v))
  defp mm(v) when is_number(v), do: :erlang.float_to_binary(v * 1.0, decimals: 1)

  defp upload_error(:too_large), do: "Too large"
  defp upload_error(:not_accepted), do: "Clay can't read this kind of file"
  defp upload_error(:too_many_files), do: "Too many files at once"
  defp upload_error(err), do: "The upload failed (#{inspect(err)})"
end
