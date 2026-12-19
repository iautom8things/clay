defmodule ClayWeb.TraceComponents do
  @moduledoc """
  Tracing tools on the Clay mat (docs/TRACING.md), as a sheet the Media tab
  opens (DESIGN.md 7.7): the printable mat, a photo that starts a trace job,
  the traced picture and a pick list that adds the outlines as fixtures.
  Every event goes to `ClayWeb.ProjectLive`.
  """

  use ClayWeb, :html

  alias Clay.Project
  alias ClayWeb.ChatOnly
  alias ClayWeb.Project.SheetBar
  alias ClayWeb.SceneActions

  @doc "The Media tab's row that opens the sheet, with where tracing stands."
  attr :trace, :map, default: nil
  attr :job, :any, default: nil
  attr :error, :string, default: nil
  attr :in_scene, :map, default: %{}

  def trace_row(assigns) do
    ~H"""
    <.list_row
      id="trace-show"
      icon="hero-viewfinder-circle"
      icon_tone="tint"
      title="Trace tools on the Clay mat"
      subtitle={summary(@trace, @job, @error, @in_scene)}
      chevron
      phx-click={show_sheet("trace-sheet") |> JS.push("trace_show")}
    />
    """
  end

  defp summary(_trace, %{stage: stage}, _error, _in_scene), do: "Tracing: #{stage}"

  defp summary(_trace, _job, error, _in_scene) when is_binary(error),
    do: "That photo didn't trace"

  defp summary(%{objects: objects}, _job, _error, in_scene),
    do: "Last trace: #{count(objects, "outline")}, #{in_scene_note(objects, in_scene)}"

  defp summary(_trace, _job, _error, _in_scene), do: "Lay tools on the mat, take one photo"

  attr :open, :boolean, default: false
  attr :project, :any, required: true
  attr :upload, :any, required: true, doc: "the :trace upload"
  attr :mats, :map, default: nil, doc: "paper => PDF url; nil while they're made"
  attr :job, :any, default: nil, doc: "the running trace job"
  attr :error, :string, default: nil
  attr :trace, :map, default: nil, doc: "the trace to pick from; see ProjectLive"
  attr :picks, :map, default: %{}
  attr :queue, :list, default: [], doc: "uploaded trace photo paths to pick from"
  attr :active, :string, default: nil, doc: "currently active trace photo path"

  attr :in_scene, :map,
    default: %{},
    doc: "trace id => name of the scene object with that outline (SceneActions.traced_in_scene/2)"

  def trace_sheet(assigns) do
    assigns = assign(assigns, picking: assigns.trace != nil and is_nil(assigns.job))
    assigns = assign(assigns, footer: footer(assigns))

    ~H"""
    <.sheet
      id="trace-sheet"
      show={@open}
      title="Trace tools"
      detents={[:large]}
      on_close={SheetBar.on_close()}
    >
      <:header><SheetBar.sheet_bar sheet="trace-sheet" title="Trace tools" /></:header>
      <div :if={@open} id="trace-card" class="space-y-6 pt-1">
        <.trace_result
          :if={@picking}
          project={@project}
          trace={@trace}
          picks={@picks}
          in_scene={@in_scene}
        />

        <.group :if={@job} id="trace-running">
          <.list_row title="Tracing" subtitle={upcase_first(@job.stage || "")}>
            <:leading>
              <.ring value={@job.fraction} size="lg" label="Tracing" />
            </:leading>
          </.list_row>
        </.group>

        <.notice
          :if={@error && is_nil(@job)}
          id="trace-error"
          tone="fail"
          title="That photo didn't trace"
        >
          <%!-- clay-py's message names what went wrong and how to retake the photo. --%>
          <span class="whitespace-pre-wrap break-words">{@error}</span>
        </.notice>

        <.group
          header={if @trace, do: "Trace another photo", else: "How it works"}
          footer="Each outline comes out true to size, ready to hold."
        >
          <.list_row
            :if={!@trace}
            icon="hero-printer"
            title="Print the mat at 100%"
            subtitle="Letter or A4, no scaling"
          />
          <.list_row
            :if={!@trace}
            icon="hero-wrench-screwdriver"
            title="Lay the tools flat"
            subtitle="Inside the markers, not touching"
          />
          <.list_row
            :for={{paper, label} <- [{"letter", "Letter"}, {"a4", "A4"}]}
            :if={@mats && @mats[paper]}
            id={"mat-#{paper}"}
            icon="hero-arrow-down-tray"
            title={"Download the #{label} mat"}
            href={@mats[paper]}
            download
            chevron
          />
          <.list_row :if={is_nil(@mats)} title="Preparing the mat PDFs">
            <:leading><.ring size="md" label="Preparing the mat" /></:leading>
          </.list_row>
          <.list_row
            :if={@mats == %{}}
            icon="hero-exclamation-triangle"
            icon_tone="fail"
            title="The mat PDFs couldn't be made"
            subtitle="The log has why"
          />
        </.group>

        <.form for={%{}} id="trace-upload" phx-change="validate_media" phx-submit="validate_media">
          <label
            class="drop-tile"
            aria-disabled={@job && Clay.Hosted.enabled?() && "true"}
            phx-drop-target={@upload.ref}
          >
            <span class="drop-tile-glyph"><.glyph name="hero-camera" class="size-7" /></span>
            <span class="text-headline">
              {if @trace || @error, do: "Trace another photo", else: "Take a photo of the mat"}
            </span>
            <span class="text-footnote text-label-2">
              {if Clay.Hosted.enabled?(),
                do: "From straight above, the whole mat in view",
                else: "From straight above. Drop one or multiple photos to queue and pick from."}
            </span>
            <.live_file_input
              upload={@upload}
              class="sr-only"
              disabled={@job != nil and Clay.Hosted.enabled?()}
            />
          </label>
        </.form>
        <.group :if={@queue != []} id="trace-photo-queue" header="Uploaded photos">
          <.list_row
            :for={path <- @queue}
            title={Path.basename(path)}
            subtitle={if @active == path, do: "Active working photo", else: "Queued"}
          >
            <:leading>
              <img
                src={image_url(@project, path)}
                alt=""
                class="size-10 rounded object-cover"
              />
            </:leading>
            <:trailing>
              <.button
                :if={@active != path}
                size="sm"
                variant="tinted"
                phx-click="trace_pick_photo"
                phx-value-path={path}
              >
                Use
              </.button>
              <.badge :if={@active == path} tone="pass">Active</.badge>
              <.icon_button
                icon="hero-x-mark-mini"
                label={"Remove #{Path.basename(path)}"}
                size="sm"
                tooltip={false}
                phx-click="trace_remove_photo"
                phx-value-path={path}
              />
            </:trailing>
          </.list_row>
        </.group>
        <.group :if={@upload.entries != []}>
          <.list_row
            :for={entry <- @upload.entries}
            title={entry.client_name}
            subtitle={
              case upload_errors(@upload, entry) do
                [err | _] -> upload_error(err)
                [] -> "Uploading, #{entry.progress}%"
              end
            }
          >
            <:leading>
              <.ring
                :if={upload_errors(@upload, entry) == []}
                value={entry.progress / 100}
                size="md"
                label={"Uploading #{entry.client_name}"}
              />
              <.glyph
                :if={upload_errors(@upload, entry) != []}
                name="hero-exclamation-circle"
                class="size-5 text-fail-text"
              />
            </:leading>
            <:trailing>
              <.icon_button
                icon="hero-x-mark-mini"
                label={"Cancel #{entry.client_name}"}
                size="sm"
                tooltip={false}
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                phx-value-name="trace"
              />
            </:trailing>
          </.list_row>
        </.group>
        <.notice
          :for={
            err <-
              upload_errors(@upload) ++ Enum.flat_map(@upload.entries, &upload_errors(@upload, &1))
          }
          tone="fail"
        >
          {upload_error(err)}
        </.notice>
      </div>
      <:footer :if={@open && @picking && @trace.objects != []}>
        <.button
          id="trace-add"
          type="submit"
          form="trace-picks"
          variant="filled"
          size="lg"
          block
          icon={if @footer.all_in, do: "hero-check", else: "hero-plus"}
          disabled={@footer.chosen == 0}
        >
          {if @footer.all_in, do: "All in the scene", else: "Add #{count(@footer.chosen, "fixture")}"}
        </.button>
      </:footer>
    </.sheet>
    """
  end

  defp footer(%{trace: %{objects: objects}, picks: picks, in_scene: in_scene}) do
    %{
      chosen: length(SceneActions.trace_chosen(objects, picks, in_scene)),
      all_in: map_size(in_scene) == length(objects)
    }
  end

  defp footer(_assigns), do: %{chosen: 0, all_in: false}

  attr :project, :any, required: true
  attr :trace, :map, required: true
  attr :picks, :map, required: true
  attr :in_scene, :map, required: true

  defp trace_result(assigns) do
    %{trace: trace} = assigns
    ids = Enum.map(trace.objects, & &1["id"])

    assigns =
      assign(assigns,
        general: Enum.reject(trace.warnings, &(object_of(&1, ids) != nil)),
        own: Enum.group_by(trace.warnings, &object_of(&1, ids)),
        preview: image_url(assigns.project, assigns.trace.preview)
      )

    ~H"""
    <div id="trace-result" class="space-y-5">
      <a :if={@preview} href={@preview} target="_blank" class="block">
        <.thumbnail src={@preview} alt="The traced outlines on the mat" aspect="4:3" fit="cover" />
      </a>
      <.notice :if={@general != []} tone="warn">
        <span :for={w <- @general} class="block">{w}</span>
      </.notice>
      <.empty_state
        :if={@trace.objects == []}
        title="Nothing traced"
        icon="hero-viewfinder-circle"
      >
        Lay the tools inside the markers, on the white, not touching each other.
      </.empty_state>
      <ChatOnly.hint_notice :if={@trace.objects != []} id="trace-chat-only" />
      <ChatOnly.fieldset>
        <.form
          :if={@trace.objects != []}
          for={%{}}
          id="trace-picks"
          phx-change="trace_picks"
          phx-submit="trace_add"
        >
          <.group
            header={count(@trace.objects, "outline")}
            footer={
              map_size(@in_scene) < length(@trace.objects) &&
                "Thickness is how tall the tool lies; a photo can't see it. They keep their layout from the mat."
            }
          >
            <div :for={o <- @trace.objects} id={"trace-#{o["id"]}"} class="trace-pick">
              <%!-- Already added (from here, by the agent, or before a reload): adding it again
                 would put a second copy on top of the first. --%>
              <.list_row :if={@in_scene[o["id"]]} title={@in_scene[o["id"]]} subtitle={facts(o)}>
                <:leading><.status tone="pass" /></:leading>
                <:trailing>
                  <.badge tone="pass">In the scene</.badge>
                </:trailing>
              </.list_row>
              <div :if={!@in_scene[o["id"]]} class="trace-pick-edit">
                <.switch
                  name={"picks[#{o["id"]}][on]"}
                  checked={@picks[o["id"]]["on"]}
                  label={"Add #{o["id"]}"}
                />
                <.text_field
                  name={"picks[#{o["id"]}][name]"}
                  value={@picks[o["id"]]["name"]}
                  label={"Name of #{o["id"]}"}
                  autocomplete="off"
                  phx-debounce="300"
                />
                <.number_field
                  name={"picks[#{o["id"]}][thickness]"}
                  value={@picks[o["id"]]["thickness"]}
                  min="0.1"
                  unit="mm"
                  label={"Thickness of #{o["id"]}"}
                  phx-debounce="300"
                />
                <p class="trace-pick-facts">
                  {facts(o)}<span :if={o["touches_edge"] && !@own[o["id"]]} class="text-warn-text">
                  · Touches the edge, may be cut off
                </span>
                </p>
                <p :for={w <- @own[o["id"]] || []} class="trace-pick-facts text-warn-text">{w}</p>
              </div>
            </div>
          </.group>
        </.form>
      </ChatOnly.fieldset>
    </div>
    """
  end

  defp facts(o) do
    [size(o["bbox_mm"]), (o["holes"] || []) != [] && count(o["holes"], "hole")]
    |> Enum.filter(&(&1 && &1 != ""))
    |> Enum.join(" · ")
  end

  # clay-py starts an object's own warnings with its id: "t2: ..." or "t2 touches ...".
  defp object_of(warning, ids),
    do: Enum.find(ids, &String.starts_with?(warning, [&1 <> ":", &1 <> " "]))

  defp in_scene_note(objects, in_scene) do
    case {map_size(in_scene), length(objects)} do
      {0, _} -> "none added yet"
      {n, n} -> "all in the scene"
      {n, _} -> "#{n} in the scene"
    end
  end

  defp count(list, noun) when is_list(list), do: count(length(list), noun)
  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp size([w, h]) when is_number(w) and is_number(h), do: "#{round1(w)} × #{round1(h)} mm"
  defp size(_), do: ""

  defp round1(v),
    do:
      (v * 1.0)
      |> Float.round(1)
      |> :erlang.float_to_binary(decimals: 1)
      |> String.trim_trailing(".0")

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(s), do: s

  defp image_url(_project, nil), do: nil
  defp image_url(project, rel), do: Project.url(project, Path.expand(rel, project.dir))

  defp upload_error(:too_large), do: "That photo is too large."

  defp upload_error(:not_accepted),
    do: "That isn't a photo Clay can read. Use a JPEG, PNG or HEIC."

  defp upload_error(:too_many_files), do: "One photo at a time."
  defp upload_error(err), do: "The upload failed (#{inspect(err)})."
end
