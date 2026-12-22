defmodule ClayWeb.Project.Talk do
  @moduledoc false
  use ClayWeb, :html
  alias ClayWeb.Project.{ChatPanel, Compare}

  attr :jobs, :list, default: []
  attr :rendering, :boolean, default: false
  attr :choice_data, :map, required: true
  attr :running_choice, :map, default: nil
  attr :agent_switch_pending, :boolean, default: false
  attr :tab, :string, required: true
  attr :comparison, :map, required: true
  attr :proposal_origin, :any, required: true
  attr :comparison_cards, :list, required: true
  attr :comparison_main, :map, required: true
  attr :comparison_repick, :any, required: true
  attr :comparison_eval_form, :any, required: true
  attr :comparison_eval_error, :any, required: true
  attr :comparison_eval_saved, :any, required: true
  attr :comparison_undone, :any, required: true
  attr :chat, :any, required: true
  attr :project, :any, required: true
  attr :compare_images, :list, required: true
  attr :compare_files, :list, default: []
  attr :starter, :boolean, required: true
  attr :objects, :list, required: true
  attr :selected, :any, default: nil
  attr :bboxes, :map, default: %{}
  attr :area, :any, default: nil
  attr :areas, :list, required: true
  attr :agent, :atom, required: true
  attr :draft, :string, required: true
  attr :turn, :map, required: true
  attr :activity, :map, required: true
  attr :thinking_since, :any, required: true
  attr :last_reply, :any, required: true
  attr :open_question, :map, required: true
  attr :template_offer, :any, required: true
  attr :stopped, :boolean, required: true
  attr :render_error, :any, required: true
  attr :composer, :any, required: true
  attr :held, :map, default: nil
  attr :attach_upload, :any, required: true
  attr :snapshots, :list, required: true
  attr :media, :list, required: true
  attr :ref_url, :any, required: true
  attr :params, :list, required: true
  attr :allowance, :map, required: true
  attr :allowance_managed, :boolean, required: true
  attr :allowance_pause, :map, required: true
  attr :allowance_estimate, :any, required: true
  attr :pending_queue, :list, default: []
  attr :editing_queued_id, :string, default: nil
  attr :edit_queued_form, :any, default: nil

  def panel(assigns) do
    compare_open? = not is_nil(assigns.comparison) and is_nil(assigns.proposal_origin)

    selected_object =
      if assigns.tab == "chat" && is_nil(assigns.area) && !compare_open? && assigns.selected,
        do: Enum.find(assigns.objects, &(&1.id == assigns.selected))

    selected_size =
      with %{id: id} <- selected_object,
           %{"size" => [x, y, z]} <- Map.get(assigns.bboxes || %{}, id) do
        "#{Float.round(x * 1.0, 1)} × #{Float.round(y * 1.0, 1)} × #{Float.round(z * 1.0, 1)} mm"
      else
        _ -> nil
      end

    assigns = assign(assigns, selected_object: selected_object, selected_size: selected_size)

    ~H"""
    <div
      :if={@selected_object}
      id="talk-part-inspector"
      class="mx-3 mb-2 px-3 py-2 rounded-card bg-surface-2 flex items-center gap-2.5 text-footnote"
    >
      <.object_dot color={@selected_object.color} role={@selected_object.role} />
      <div class="min-w-0 flex-1">
        <div class="font-semibold text-label truncate">{@selected_object.name}</div>
        <div :if={@selected_size} class="text-caption text-label-2 tabular-nums">
          {@selected_size}
        </div>
      </div>
      <div class="flex items-center gap-1 shrink-0">
        <.button
          id="talk-part-inspect"
          variant="tinted"
          size="sm"
          phx-click="tab"
          phx-value-tab="objects"
        >
          Inspect
        </.button>
        <.icon_button
          id="talk-part-clear"
          icon="hero-x-mark-mini"
          label="Clear selection"
          size="sm"
          phx-click="select"
          phx-value-id={@selected_object.id}
        />
      </div>
    </div>
    <%!-- Always here, so a round opening adds nothing before the feed. A patch that adds an
         element moves every later sibling, and a moved feed loses its scroll place. --%>
    <div id="comparison-details-slot" class="mc-details-slot">
      <Compare.live_round_card
        :if={@tab == "chat" && @comparison && !@proposal_origin}
        round={@comparison}
        cards={@comparison_cards}
        main={@comparison_main}
      />
      <%!-- Opens on a round with a proposal running, where its progress lives.
           After that the person's own toggle wins. --%>
      <details
        :if={@tab == "chat" && @comparison && !@proposal_origin}
        id="comparison-details"
        class="mc-details"
        open={Compare.active?(@comparison)}
        phx-mounted={JS.ignore_attributes(["open"])}
      >
        <summary>Round details and Take</summary>
        <Compare.board
          :if={@tab == "chat" && @comparison && !@proposal_origin}
          round={@comparison}
          cards={@comparison_cards}
          main={@comparison_main}
          repick={@comparison_repick}
          eval_form={@comparison_eval_form}
          eval_error={@comparison_eval_error}
          eval_saved={@comparison_eval_saved}
          undone={@comparison_undone}
        />
      </details>
    </div>
    <nav :if={@tab == "chat"} id="talk-history" class="studio-talk-history" aria-label="Talk history">
      <.button
        id="talk-history-open"
        variant="plain"
        phx-click={open_history()}
      >
        History and restore
      </.button>
      <details :if={!Clay.Hosted.enabled?()} id="talk-replays">
        <summary>Recorded turns</summary>
        <div data-replay-index class="studio-recorded-turns"></div>
      </details>
    </nav>
    <ChatPanel.panel
      jobs={@jobs}
      rendering={@rendering}
      visible={@tab == "chat"}
      choice_data={@choice_data}
      running_choice={@running_choice}
      agent_switch_pending={@agent_switch_pending}
      chat={@chat}
      project={@project}
      compare_images={@compare_images}
      compare_files={@compare_files}
      objects={if @starter, do: [], else: @objects}
      hide_starters={@starter && @areas != []}
      agent={@agent}
      draft={@draft}
      turn={@turn}
      activity={@activity}
      thinking_since={@thinking_since}
      last_reply={@last_reply}
      open_question={@open_question}
      template_offer={@template_offer != nil}
      stopped={@stopped}
      render_error={@render_error}
      form={@composer}
      held={@held}
      upload={@attach_upload}
      snapshots={@snapshots}
      photos={length(@media)}
      reference={is_binary(@ref_url)}
      params={@params != []}
      allowance={@allowance}
      hide_usage={@allowance_managed}
      allowance_pause={@allowance_pause}
      allowance_estimate={if @tab == "chat", do: @allowance_estimate}
      pending_queue={@pending_queue}
      editing_queued_id={@editing_queued_id}
      edit_queued_form={@edit_queued_form}
    />
    """
  end

  defp open_history do
    show_sheet("history-sheet") |> JS.push("sheet", value: %{sheet: "history"})
  end

  attr :project, :any, required: true
  attr :choice_data, :map, default: nil
  attr :agent, :atom, default: :idle
  attr :running_choice, :map, default: nil
  attr :agent_switch_pending, :boolean, default: false

  def agent_choice(assigns) do
    next_label =
      if assigns.choice_data,
        do: assigns.choice_data.choice_label,
        else: String.capitalize(assigns.project.agent_backend) <> " · Model and effort"

    running? = assigns.agent in [:running, :stopping] and not is_nil(assigns.running_choice)
    switched? = running? and assigns.running_choice.label != next_label

    assigns =
      assign(assigns,
        next_label: next_label,
        running?: running?,
        switched?: switched?
      )

    ~H"""
    <div :if={!ClayWeb.ChatOnly.on?()} class="shell-composer-meta">
      <div class="shell-composer-agent-row">
        <.button
          id="agent-choice"
          variant="plain"
          phx-click={show_sheet("agent-settings-sheet")}
          title="Switch agent, model or effort"
        >
          <span class="shell-agent-dot" aria-hidden="true"></span>
          <span class="truncate">
            <%= if @switched? do %>
              Running: {@running_choice.label} · Next: {@next_label}
            <% else %>
              {@next_label}
            <% end %>
          </span>
          <.glyph name="hero-chevron-down-mini" class="size-4" />
        </.button>
      </div>
      <div
        :if={@switched? && @agent_switch_pending}
        id="composer-switch-prompt"
        class="kc-switch-bar"
      >
        <span class="k-field-help">
          Next turn uses <strong>{@next_label}</strong>.
        </span>
        <div class="flex flex-wrap gap-2">
          <.button
            id="composer-switch-next"
            size="sm"
            variant="plain"
            phx-click="agent_switch_next"
          >
            Use next turn
          </.button>
          <.button
            :if={@agent == :running}
            id="composer-switch-interrupt"
            size="sm"
            variant="tinted"
            phx-click="agent_switch_interrupt"
          >
            Interrupt and switch
          </.button>
        </div>
      </div>
    </div>
    """
  end
end
