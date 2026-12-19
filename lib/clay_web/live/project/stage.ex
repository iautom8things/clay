defmodule ClayWeb.Project.Stage do
  @moduledoc """
  The project page's stage: the viewer, the live comparison's state and the header.

  ## How a contender's tile moves

  During a comparison the viewer draws a tile per contender beside Main
  (`assets/js/studio/multicam.js`). Two writers move a contender's tile.

    * The payload, `#multicam-state[data-round]`: `Compare.multicam/5` of
      `@comparison_stage`. It reads each contender's files when it is built,
      so it holds the disk as it was then. It is null while `paused?/2` holds
      and on a proposal's own page. LiveView builds it again only when one of
      its inputs changes: `comparison_stage`, `comparison_outcomes`,
      `comparison_main_moved`, `comparison_repick`, `comparison_undone`,
      `proposal_origin`, `area` or `print_view`.
      `ClayWeb.Project.Comparison.put_round/2` derives the first two, and
      every write to the round's assigns goes through it.
    * A cue page: `studio:cues` for a part or render a contender just
      finished, pushed by `ClayWeb.Project.Live.Cues` with snapshots from
      `Compare.cue_manifests/2`. It never changes the payload. The handler
      drops cues for a draft that is gone or being discarded.

  A tile shows its contender's working draft over its Main: the newest draft
  with something to show. A draft opened and not rendered yet has nothing, so
  the draft before it stays. A draft whose scene doesn't read shows Main.

  The browser holds:

    * `raw`: the last `data-round` it applied, `"null"` while paused.
    * `round`: that payload, parsed. A cue page moves a contender's `source`
      in it.
    * `sources`: per tile, the `[source, manifest, feeds]` of the last payload
      it drew. A payload redraws a tile only when that differs or is gone. A
      cue page that redraws a tile deletes it, so the next payload wins.
    * `draws`: per tile, the payload draw queued last. That payload read the
      disk after every page and payload queued before it, so those draw
      nothing when their turn comes. Such a page still advances `cursors`.
    * `manifests`: per tile, the rows it holds for each feed, `"main"` and
      `"draft:<id>"`.
    * `cursors`: per tile, turn and feed, the last cue it applied.
    * `viewOf`: the round whose view (Grid or Lead, focus, blink, Changes
      only) it holds, kept while the round is off the stage: a pause, Close
      or a finished pick.

  | Event | Payload after it | Browser after it |
  | --- | --- | --- |
  | First payload: a round starts or opens, or the page loads with one | Each tile shows its contender's working draft over its Main, else its Main | A new round: clears `sources`, `manifests`, `draws` and `cursors`, seeds each tile from Main, then draws each payload manifest |
  | A contender opens a draft | Unchanged. Nothing tells this page, and a rebuild passes over the draft until it renders | Unchanged until a cue page brings rows for that draft |
  | Draft cue page with a snapshot | Unchanged | Replaces that draft's rows, moves `source` to it, redraws the tile and repaints its Draft label, deletes its `sources` entry |
  | Draft cue page with a part row and no snapshot | Unchanged | Adds the row to that draft's rows, then as above |
  | Draft render cue with no snapshot: the render wrote no manifest, so the draft's scene doesn't read | Unchanged | Drops that draft's rows, moves `source` to Main, redraws the tile and repaints its Main label, as a rebuilt payload would |
  | Any other draft cue with neither | Unchanged | Advances the cursor. The tile and its `source` stay |
  | Main cue page | Unchanged | Replaces the Main rows. A tile on a draft redraws Main under it and keeps the draft |
  | A contender discards a draft | Built again: `discarded` lists every draft the contender discarded, read from its `.discarded-<id>` markers, and the tile reads the disk. Cue pages handled after the discard carry no cues for the draft | Redraws the tile if its files changed or a cue page moved it. Skips cues for listed drafts, including pages queued before the payload |
  | Pause: a draft or a contender's card opens, or a print source | Null | Retires the tiles and evicts the contender feeds. The single view shows the card or print source. Queued cue pages are dropped, and pages that arrive are acknowledged and dropped |
  | Resume: the card or Print is left, any way | Built again from the disk. A repick keeps Take open | As a first payload, except that the same round keeps the view the person left: Grid or Lead, the focused contender, blink and Changes only |
  | Socket reconnect, or the LiveView restarts | Built again from the disk, with no card open. A print source in the URL opens again and pauses | Same instance. A live stage redraws the tiles whose signature changed and keeps `cursors`, so replayed cues it already applied, or passed over for a newer payload, are skipped. A paused one resumes like Resume: as a first payload, keeping the view for the same round |
  | Turn start, end or stop, or a copy to Main | Built again from the disk with the new state, metrics and outcome | Redraws the tiles whose signature changed or that a cue page moved |
  | A question is asked or answered | Built again when an outcome changes | New words and Take. A tile redraws only if its files changed |
  | Main moves under the round | Built again: the Main label and collisions | As above. The Main tile follows `viewer:scene` |
  | Take opens the tray, or a pick starts | Built again when the fresh round differs. While a pick runs, every Take is closed | New words and Take |
  | The pick finishes | Null: the round leaves the page | Retires the tiles. `multicam:taken` fades Main in |
  | Repick | Built from the picked round with Take open again | As a first payload, keeping the view for the same round. No cue pages arrive for a round with a recorded pick |
  | Sweep | Built again: only a picked contender keeps its files, and Take is closed | The swept contenders' tiles leave |

  Known gap: a draft that renders again while its scene still doesn't read
  sends the tile to Main, even when another draft rendered after it broke. The
  next payload puts that draft back.
  """
  use ClayWeb, :html
  alias ClayWeb.ChatOnly
  alias ClayWeb.Project.{Compare, Header}

  attr :fit_running, :boolean, default: false
  attr :selected, :any, default: nil
  attr :scene_url, :string, required: true
  attr :model_url, :any, required: true
  attr :ref_url, :any, required: true
  attr :area, :map, required: true
  attr :print_view, :string, default: nil
  attr :rendering, :boolean, required: true
  attr :undrawn, :boolean, required: true
  attr :objects, :list, required: true
  attr :agent_choice_data, :map, required: true
  attr :running_choice, :map, default: nil
  attr :agent_switch_pending, :boolean, default: false
  attr :codex_catalog_revision, :integer, required: true
  attr :project, :any, required: true
  attr :scene_error, :any, required: true
  attr :agent, :atom, required: true
  attr :agent_since, :any, required: true
  attr :jobs, :list, required: true
  attr :open_question, :map, required: true
  attr :starter, :boolean, required: true
  attr :part_files, :list, required: true
  attr :laser?, :boolean, required: true
  attr :scene, :any, required: true
  attr :allowance_managed, :boolean, required: true
  attr :areas, :list, required: true
  attr :area_agent, :any, required: true
  attr :area_turn, :any, required: true
  attr :comparison, :map, required: true
  attr :comparison_outcomes, :map, required: true
  attr :comparison_stage, :map, required: true
  attr :comparison_cards, :list, default: []
  attr :comparison_main_moved, :boolean, required: true
  attr :comparison_repick, :any, default: false
  attr :comparison_undone, :any, default: false
  attr :compare_setup, :any, default: nil
  attr :proposal_origin, :any, required: true
  attr :tab, :string, required: true
  attr :texture, :map, required: true
  attr :coloring, :map, required: true
  attr :curve_split, :map, required: true
  attr :render_error, :any, required: true
  attr :can_undo, :boolean, default: false
  attr :can_redo, :boolean, default: false
  attr :restoring, :boolean, default: false
  attr :stage_printer, :map, default: nil
  attr :stage_printers, :list, default: []

  def stage(assigns) do
    {current, _earlier} = split_exports(assigns.jobs)

    assigns =
      assign(assigns,
        failures:
          Enum.count(current, &(&1.status == :error)) +
            if(assigns.render_error, do: 1, else: 0)
      )

    ~H"""
    <div
      id="viewer"
      phx-hook="ModelViewer"
      phx-update="ignore"
      data-project={@project.id}
      data-agent-running={@agent in [:running, :stopping] && "true"}
      data-scene-url={@scene_url}
      data-model-url={@model_url}
      data-ref-url={@ref_url}
      data-area={@print_view || (@area && @area.id)}
      data-read-only={to_string(not is_nil(@proposal_origin))}
      data-rendering={to_string(if @area, do: @area.rendering?, else: @rendering)}
      data-undrawn={@undrawn && @objects != [] && "true"}
      data-chat-only={ChatOnly.on?() && "true"}
      data-printer={@stage_printer && Jason.encode!(@stage_printer)}
      data-printers={@stage_printers != [] && Jason.encode!(@stage_printers)}
      class="shell-canvas cv-root"
    >
      <div
        data-studio-startup
        class="absolute inset-0 z-[var(--k-z-canvas-chrome)] pointer-events-none"
        role="status"
      >
        <img
          data-studio-poster
          decoding="sync"
          hidden
          alt="Previous view of this project"
          class="size-full object-cover"
        />
        <p data-studio-progress class="shell-startup">Connecting…</p>
      </div>
    </div>
    <div
      id="stage-draft-frame"
      class="studio-draft-frame"
      data-active={to_string(@area != nil and !Map.has_key?(@area, :proposal))}
      data-live={to_string(@agent in [:running, :stopping])}
      aria-hidden="true"
    >
    </div>
    <div
      id="multicam-state"
      hidden
      data-paused={to_string(paused?(@area, @print_view))}
      data-round={
        Jason.encode!(
          # Nil while paused, so ending the pause reads each contender's files again.
          cond do
            @proposal_origin || paused?(@area, @print_view) ->
              nil

            @compare_setup ->
              Compare.multicam_setup(@compare_setup)

            @comparison_stage ->
              Compare.multicam(
                @comparison_stage,
                @comparison_outcomes,
                @comparison_main_moved,
                @comparison_repick,
                @comparison_undone
              )

            true ->
              nil
          end
        )
      }
      data-live={
        Jason.encode!(
          if @comparison_stage && !@proposal_origin && !paused?(@area, @print_view),
            do: Compare.tile_lives(@comparison_cards),
            else: %{}
        )
      }
    />
    <%!-- What comes and goes on the stage sits in a holder that is always here. A patch
         that adds an element moves every later sibling, and a moved Talk sheet loses its
         scroll place and focus. --%>
    <div id="stage-signals" class="contents">
      <%!-- The stage tile's Take and the stage's end control click these, so they work on every Talk tab. --%>
      <div :if={@comparison && !@proposal_origin} id="multicam-takes" hidden>
        <button
          :for={proposal <- @comparison.proposals}
          id={"multicam-take-#{proposal.id}"}
          type="button"
          phx-click="compare_pick"
          phx-value-id={proposal.id}
        >
        </button>
        <button
          :for={{label, event} <- List.wrap(Compare.stage_control(@comparison))}
          id="multicam-end"
          type="button"
          phx-click={event}
          data-label={label}
        >
        </button>
      </div>
      <%!-- Reopening the round leaves the card or Print. A repick stays a repick. --%>
      <.button
        :if={@comparison && !@proposal_origin && paused?(@area, @print_view)}
        id="multicam-resume"
        variant="glass"
        class="shell-job-signal"
        phx-click={if @comparison_repick, do: "compare_repick", else: "compare_open"}
        phx-value-id={@comparison.id}
      >
        Back to live comparison
      </.button>
    </div>
    <template id="studio-older-template">
      <.button id="chat-older" variant="plain" size="sm">Load older conversation</.button>
    </template>

    <Header.header
      fit_running={@fit_running}
      selected={@selected}
      catalog_revision={@codex_catalog_revision}
      choice_data={@agent_choice_data}
      running_choice={@running_choice}
      agent_switch_pending={@agent_switch_pending}
      project={@project}
      objects={@objects}
      scene_error={@scene_error}
      agent={@agent}
      agent_since={@agent_since}
      rendering={@rendering}
      jobs={@jobs}
      asking={@open_question != nil}
      model_url={!@starter && @model_url}
      part_files={@part_files}
      laser={!@starter && @laser?}
      guide={assemble_tab?(@scene)}
      allowance={@allowance_managed}
      areas={@areas}
      area={@area}
      area_agent={@area_agent}
      area_turn={@area_turn}
      proposals={
        if @comparison && !@proposal_origin,
          do: Compare.available_proposals(@comparison),
          else: []
      }
      proposal_origin={@proposal_origin}
      can_undo={@can_undo}
      can_redo={@can_redo}
      restoring={@restoring}
    />

    <%!-- The failure signal's holder, for the same reason. --%>
    <div id="job-signals" class="contents">
      <.button
        :if={@failures > 0}
        id="job-failures"
        variant="glass"
        class="shell-job-signal"
        phx-click="tab"
        phx-value-tab="chat"
        data-job-signal
        aria-label="View failed operations in Talk"
      >
        <.glyph name="hero-exclamation-triangle-mini" class="size-4" />
        {@failures} failed operation{if @failures != 1, do: "s"}
      </.button>
    </div>
    """
  end

  attr :jobs, :list, required: true
  attr :names, :map, required: true

  def job_entries(assigns) do
    {current, earlier} = split_exports(assigns.jobs)
    assigns = assign(assigns, current: current, earlier: earlier)

    ~H"""
    <details :if={@earlier != []} id="earlier-exports" class="shell-earlier-exports">
      <summary>Earlier print failures ({length(@earlier)})</summary>
      <div class="space-y-2">
        <.job :for={job <- @earlier} job={job} names={@names} />
      </div>
    </details>
    <.job :for={job <- @current} job={job} names={@names} />
    """
  end

  # A later export may have used another scope. Keep each reason and dismissal.
  defp split_exports(jobs) do
    latest = jobs |> Enum.reverse() |> Enum.find(&(&1.kind == "export" and &1.status != :running))

    Enum.split_with(jobs, fn
      %{kind: "export", status: :error} = job -> job.id == latest.id
      _ -> true
    end)
    |> then(fn {current, earlier} ->
      {Enum.reject(current, &(&1.status == :done)), Enum.reverse(earlier)}
    end)
  end

  attr :job, :map, required: true
  attr :names, :map, default: %{}

  def job(assigns) do
    ~H"""
    <section
      id={"job-#{@job.id}"}
      class="shell-job glass-strong"
      data-status={@job.status}
      data-job-progress={ClayWeb.Project.Jobs.progress(@job)}
      data-state={if @job.status == :error, do: "failed", else: "working"}
    >
      <div class="shell-job-heading">
        <strong>{ClayWeb.Project.Jobs.phrase(@job)}</strong>
        <span :if={@job.status == :running && is_number(@job.fraction)}>
          {round(@job.fraction * 100)}%
        </span>
      </div>
      <p :if={@job.status == :running && @job.stage} class="text-footnote text-label-2">
        {ClayWeb.Project.Jobs.detail(@job)}
      </p>
      <div class="flex items-center gap-2">
        <.button
          :if={@job.kind == "plugin" && @job.status == :running}
          id={"cancel-job-#{@job.id}"}
          size="sm"
          variant="plain"
          phx-click="plugin_cancel"
        >
          Cancel
        </.button>
        <.button
          :if={@job.status == :error && @job.message}
          id={"job-#{@job.id}-reason"}
          size="sm"
          variant="plain"
          phx-click={why(@job.id)}
          aria-controls={"job-#{@job.id}-why"}
          aria-expanded="false"
        >
          Why?
        </.button>
        <.icon_button
          :if={@job.status == :error}
          id={"job-#{@job.id}-dismiss"}
          icon="hero-x-mark-mini"
          label="Dismiss"
          phx-click="dismiss_job"
          phx-value-id={@job.id}
        />
      </div>
      <div
        :if={@job.status == :error && @job.message}
        id={"job-#{@job.id}-why"}
        hidden
        class="shell-why"
      >
        <p>{ClayWeb.Project.Jobs.reason(@job, @names)}</p>
        <details
          :if={tech = ClayWeb.Project.Jobs.technical_detail(@job)}
          class="mt-1.5 text-caption text-label-3"
        >
          <summary class="cursor-pointer select-none">Technical details</summary>
          <p class="mt-1 font-mono break-words">{tech}</p>
        </details>
      </div>
    </section>
    """
  end

  # A tool owns its running progress. Failures retain a durable operation entry in Talk.
  def entry_jobs(jobs, tab, texture, coloring, curve_split) do
    Enum.filter(jobs, fn
      %{kind: "export"} ->
        true

      %{status: :error} ->
        true

      %{kind: "plugin", status: :running} ->
        !(texture && texture.busy) && !(coloring && coloring.busy)

      %{kind: "curve_split", status: :running} ->
        is_nil(curve_split)

      %{kind: "plates", status: :running} ->
        tab != "print"

      %{kind: "trace", status: :running} ->
        tab != "media"

      %{status: status} ->
        status == :running
    end)
  end

  # The stage pauses while the viewer shows something other than Main: a draft, a
  # contender's card or a print source. This is the one place that says so. It
  # takes the two assigns, not a `@paused?` assigned in stage/1: a function
  # component marks such an assign changed on every render, which would rebuild
  # the payload on every card tick.
  defp paused?(area, print_view), do: not is_nil(area) or not is_nil(print_view)

  defp assemble_tab?(%Clay.Scene{} = scene), do: Clay.Guide.applies?(scene)
  defp assemble_tab?(_), do: false

  defp why(id) do
    target = "#job-#{id}-why"

    JS.toggle_attribute({"aria-expanded", "true", "false"})
    |> JS.toggle_attribute({"hidden", ""}, to: target)
    |> JS.dispatch("clay:job-reason", to: target)
  end
end
