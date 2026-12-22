defmodule ClayWeb.Project.Comparison do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias Clay.{Chat, Pipeline, Projects, Proposals}
  alias ClayWeb.Project.Live.Editing
  alias Clay.Eval.Scenario
  alias Clay.Proposals.MixedPick
  alias ClayWeb.Chat.Question
  alias ClayWeb.Project.Compare
  alias ClayWeb.Project.Live.{Feeds, HeldRequest, Shared}

  def refresh(socket) do
    a = socket.assigns
    round = a.comparison || (a.proposal_origin && a.proposal_origin.round)
    cards = if a.proposal_origin, do: [], else: Compare.cards(a.comparison, a.comparison_cards)
    # An answer on its way outlives the cards when the board closes (`send_answer/3`).
    cards = Enum.map(cards, &%{&1 | answering: a.comparison_answering[&1.proposal.id]})
    parent = if a.proposal_origin, do: a.proposal_origin.parent, else: a.project

    socket =
      put_round(socket,
        comparison_cards: cards,
        comparison_main:
          Compare.main_state(if(a.proposal_origin, do: nil, else: a.comparison), parent),
        comparison_busy: Compare.picking?(round),
        comparison_undone: Proposals.pick_undone?(parent, round),
        # The End comparison? sheet closes once the round stops offering that end.
        comparison_end:
          a.comparison_end and match?({_, "compare_end"}, Compare.ender(a.comparison))
      )

    # The open End comparison? sheet keeps its count current; a closing one keeps
    # the count it showed, so it never reads 0 on the way out.
    socket =
      if socket.assigns.comparison_end,
        do:
          assign(socket, comparison_end_ready: Compare.ready(socket.assigns.comparison_outcomes)),
        else: socket

    follow_origin? =
      a.proposal_origin &&
        (Compare.active?(round) || Compare.picking?(round) || a.agent in [:running, :stopping])

    socket
    |> sync_parent_lifecycle(if(follow_origin?, do: round))
    |> ClayWeb.Project.Live.Cues.sync_contenders(if(a.proposal_origin, do: nil, else: round))
  end

  @doc """
  Assigns `attrs` and derives the two assigns the stage renders from:
  `comparison_outcomes` from the cards and Main, and `comparison_stage` from the
  round. Every write to `comparison`, `comparison_cards` or `comparison_main`
  goes through here, so the derived two never lag the three they come from.

  An activity, usage or tool tick changes a card and neither derived assign, so
  they stay equal and the stage payload is not rebuilt.
  """
  def put_round(socket, attrs) do
    socket = assign(socket, attrs)
    a = socket.assigns

    assign(socket,
      comparison_outcomes: Compare.outcomes(a.comparison_cards, a.comparison_main),
      comparison_stage: Compare.stage_round(a.comparison)
    )
  end

  defp sync_parent_lifecycle(socket, round) do
    wanted =
      if connected?(socket) && round && authorized_origin?(socket, round), do: round.id

    existing = socket.assigns.comparison_parent_subscription

    if existing != wanted do
      if existing,
        do: Phoenix.PubSub.unsubscribe(Clay.PubSub, Proposals.lifecycle_topic(existing))

      if wanted,
        do: Phoenix.PubSub.subscribe(Clay.PubSub, Proposals.lifecycle_topic(wanted))
    end

    assign(socket, comparison_parent_subscription: wanted)
  end

  defp authorized_origin?(socket, round) do
    with %{parent: %{id: parent_id}} <- socket.assigns.proposal_origin,
         {:ok, parent} <- Projects.get(socket.assigns.current_scope, parent_id),
         {:ok, fork} <- Projects.get(socket.assigns.current_scope, socket.assigns.project.id) do
      fork.parent_id == parent.id && round.project_id == parent.id &&
        Enum.any?(round.proposals, &(&1.project_id == fork.id))
    else
      _ -> false
    end
  end

  def tick(socket), do: socket

  def changed(socket, id) do
    a = socket.assigns
    parent = if a.proposal_origin, do: a.proposal_origin.parent, else: a.project
    round = Proposals.round(parent, id)
    previous = a.comparison_states[id]

    socket =
      if round do
        current? = a.comparison && a.comparison.id == id
        origin? = a.proposal_origin && a.proposal_origin.round.id == id

        socket =
          assign(socket,
            comparison_states: Map.put(a.comparison_states, id, Compare.pick_signature(round))
          )

        socket = if current?, do: put_round(socket, comparison: round), else: socket

        socket =
          if origin?,
            do: assign(socket, proposal_origin: Compare.origin(parent, round, a.project.id)),
            else: socket

        completed? =
          Compare.picked?(round) && previous != nil && previous != Compare.pick_signature(round)

        cond do
          completed? ->
            comparison_picked(socket, round)

          current? || origin? ->
            socket = refresh(socket)

            socket =
              if Compare.pick_failed?(round) do
                message = Map.get(round, :pick_error)
                socket = assign(socket, compare_error: message)

                if origin? && is_nil(a.comparison_pick) &&
                     previous != Compare.pick_signature(round),
                   do: put_flash(socket, :error, message),
                   else: socket
              else
                socket
              end

            selected = socket.assigns.comparison_pick

            pick =
              if selected && Map.get(selected, :mode) != :parts,
                do:
                  Enum.find(
                    Compare.cards(round),
                    &(&1.proposal.id == selected.proposal.id && Compare.pickable?(&1))
                  )

            pick =
              if pick,
                do: Map.put(pick, :preview, Compare.take_preview(round, pick.proposal, parent))

            socket =
              if selected && Map.get(selected, :mode) == :parts,
                do:
                  assign(socket,
                    comparison_pick:
                      if(Compare.pick_failed?(round) && selected.status == :committing,
                        do: %{selected | status: :ready},
                        else: selected
                      )
                  ),
                else: assign(socket, comparison_pick: pick)

            case socket.assigns.area do
              %{proposal: proposal} -> Feeds.comparison_view(socket, proposal)
              _ -> socket
            end

          true ->
            socket
        end
      else
        if a.comparison && a.comparison.id == id,
          do:
            socket
            |> Feeds.comparison_view(nil)
            |> put_round(
              comparison: nil,
              comparison_cards: [],
              comparison_pick: nil,
              comparison_busy: false,
              comparison_end: false
            )
            |> ClayWeb.Project.Live.Cues.sync_contenders(nil),
          else: socket
      end

    if a.proposal_origin do
      socket
    else
      socket =
        if round && Compare.picked?(round) do
          case Projects.get(a.current_scope, parent.id) do
            {:ok, project} -> Shared.put_project(socket, project)
            _ -> socket
          end
        else
          socket
        end

      socket = put_parts_round(socket)

      # Talk loads its history a page at a time. A row it hasn't loaded stays
      # out: inserting it would append it below the newest row.
      Enum.reduce(Chat.history(parent, 400), socket, fn
        %{"kind" => "round", "round_id" => ^id} = entry, socket ->
          stream_insert(socket, :chat, Compare.entry(entry, parent, round), update_only: true)

        _, socket ->
          socket
      end)
    end
  end

  # Main changed under an open round: the tiles, cards and an open per-part
  # tray say so before a Take.
  def main_changed(%{assigns: %{comparison: round, proposal_origin: nil}} = socket)
      when not is_nil(round) do
    project = socket.assigns.project

    socket =
      case socket.assigns.comparison_pick do
        %{mode: :parts} = pick ->
          case recheck(socket, pick, round) do
            {socket, []} ->
              socket

            {socket, reverted} ->
              assign(socket, compare_error: reverted_message(socket, reverted))
          end

        _ ->
          socket
      end

    put_round(socket, comparison_main: Compare.main_state(round, project))
  end

  def main_changed(socket), do: socket

  def history_changed(socket) do
    socket = refresh(socket)

    if socket.assigns.proposal_origin do
      socket
    else
      Enum.reduce(Chat.history(socket.assigns.project, 400), socket, fn
        %{"kind" => "round"} = entry, socket ->
          stream_insert(socket, :chat, Compare.entry(entry, socket.assigns.project),
            update_only: true
          )

        _, socket ->
          socket
      end)
    end
  end

  def event("compare_request", %{"text" => text}, socket) do
    project = socket.assigns.project

    if Proposals.enabled?() && is_nil(project.parent_id) do
      options = Proposals.lineup_options(project)

      assign(socket,
        compare_form: to_form(%{"request" => text}),
        compare_options: options,
        compare_lineup: Proposals.default_lineup(project),
        compare_error: nil
      )
    else
      put_flash(socket, :error, "Start Compare from an original project on this Mac.")
    end
  end

  def event("compare_close", _, socket) do
    assign(socket, compare_form: nil, compare_error: nil)
  end

  def event("compare_change", params, socket) do
    entries = if is_map(params["lineup"]), do: params["lineup"], else: %{}
    lineup = Compare.normalize(entries, socket.assigns.compare_options)

    assign(socket,
      compare_form: to_form(%{"request" => params["request"] || ""}),
      compare_lineup: Enum.take(lineup, 4),
      compare_error: nil
    )
  end

  def event("compare_add", _, socket) do
    a = socket.assigns
    choice = Enum.find(a.compare_options, & &1.ready?)

    if choice && length(a.compare_lineup) < 4,
      do: assign(socket, compare_lineup: a.compare_lineup ++ [choice.default]),
      else: socket
  end

  def event("compare_remove", %{"index" => raw}, socket) when is_binary(raw) do
    case Integer.parse(raw) do
      {index, ""} when index >= 0 ->
        if length(socket.assigns.compare_lineup) > 2,
          do:
            assign(socket, compare_lineup: List.delete_at(socket.assigns.compare_lineup, index)),
          else: socket

      _ ->
        socket
    end
  end

  def event("compare_start", params, socket) do
    a = socket.assigns
    uploads = a.uploads.attach.entries
    valid_uploads = Enum.filter(uploads, & &1.valid?)

    cond do
      a.compare_starting ->
        socket

      is_nil(a.compare_form) || not Proposals.enabled?() || not is_nil(a.project.parent_id) ->
        socket

      Enum.any?(valid_uploads, &(!&1.done?)) ->
        assign(socket, compare_error: "Wait for the files to finish uploading")

      true ->
        start(params, socket)
    end
  end

  def event("compare_open", %{"id" => id}, socket), do: open(socket, id, false)
  def event("compare_repick", %{"id" => id}, socket), do: open(socket, id, true)

  def event("compare_eval_open", _, socket) do
    if round = eval_round(socket) do
      socket
      |> clear_eval()
      |> assign(
        comparison_eval_form:
          to_form(%{"name" => "compare_#{String.slice(round.id, 0, 8)}"}, as: :eval)
      )
    else
      eval_unavailable(socket)
    end
  end

  def event("compare_eval_close", _, socket), do: clear_eval(socket)

  def event("compare_eval_save", params, socket) do
    name =
      case params do
        %{"eval" => %{"name" => name}} when is_binary(name) -> name
        _ -> ""
      end

    if round = eval_round(socket) do
      case Scenario.from_round(round, name) do
        {:ok, scenario} ->
          socket |> clear_eval() |> assign(comparison_eval_saved: scenario.name)

        {:error, message} ->
          assign(socket,
            comparison_eval_form: to_form(%{"name" => name}, as: :eval),
            comparison_eval_error: message,
            comparison_eval_saved: nil
          )
      end
    else
      eval_unavailable(socket)
    end
  end

  def event(
        "compare_board_close",
        _,
        %{assigns: %{comparison_pick: %{status: :committing}}} = socket
      ),
      do: socket

  # Closing only leaves the view. The round stays open until the person ends it.
  def event("compare_board_close", _, socket), do: close_view(socket)

  def event("compare_end", %{"step" => "cancel"}, socket),
    do: assign(socket, comparison_end: false)

  def event("compare_end", _, %{assigns: %{comparison_pick: %{status: :committing}}} = socket),
    do: socket

  def event("compare_end", params, %{assigns: %{proposal_origin: nil}} = socket) do
    a = socket.assigns

    case Compare.ender(a.comparison) do
      # Only a click sent before the page showed Stop all gets here. end_round/1
      # rereads the round, so it never stops a proposal that started again.
      {_, "compare_stop"} ->
        end_round(socket)

      {_, "compare_end"} ->
        if params["step"] == "confirm" or Compare.ready(a.comparison_outcomes) == 0,
          do: end_round(socket),
          else:
            assign(socket,
              comparison_end: true,
              comparison_end_ready: Compare.ready(a.comparison_outcomes)
            )

      nil ->
        assign(socket, comparison_end: false)
    end
  end

  def event("compare_end", _, socket), do: socket

  def event("compare_stop", _, %{assigns: %{comparison_pick: %{status: :committing}}} = socket),
    do: socket

  def event("compare_stop", _, socket) do
    if round = socket.assigns.comparison do
      stopped(socket, round.id, Proposals.stop(socket.assigns.project, round.id))
    else
      socket
    end
  end

  def event("compare_pick", %{"mode" => "parts"} = params, socket) do
    a = socket.assigns
    round_id = params["round"] || (a.comparison && a.comparison.id)

    with true <- is_nil(a.proposal_origin),
         round when not is_nil(round) <- Proposals.round(a.project, round_id),
         nil <- Compare.take_closed(round, a.comparison_repick),
         # Stopped and ended rounds share cancelled_at. One still in view (stopped
         # here or in another tab, or reopened from its chat row) keeps its board's
         # part choices. A part choice must not bring a cancelled round back into view.
         true <- is_nil(round.cancelled_at) || (a.comparison && a.comparison.id == round.id),
         false <- a.comparison_busy,
         false <- match?(%{status: :committing}, a.comparison_pick) do
      choices =
        if is_map(params["sources"]),
          do: Map.reject(params["sources"], fn {_id, source} -> source == "" end),
          else: %{}

      # A confirmed Replace Main's version lasts while this tray stays open.
      replace =
        case a.comparison_pick do
          %{mode: :parts, replace: ids} -> ids
          _ -> []
        end

      # `refused` holds the parts the choices bring in that Main also changed,
      # once a Preview refused them. New choices bring in other parts, so it
      # starts empty.
      pick = %{
        mode: :parts,
        choices: choices,
        preview: nil,
        status: :editing,
        collisions: MixedPick.collisions(a.project, round),
        refused: [],
        replace: replace
      }

      case Compare.mixed_refusal(round, pick, a.project) do
        nil ->
          socket
          |> discard_preview()
          |> put_round(comparison: round, comparison_pick: pick, compare_error: nil)

        reason ->
          assign(socket, compare_error: reason)
      end
    else
      closed when is_binary(closed) -> put_flash(socket, :error, Compare.with_period(closed))
      _ -> put_flash(socket, :error, "This comparison is not available for part choices.")
    end
  end

  # The person confirmed Replace Main's version for the parts its sheet named.
  # Only those that still collide open: a part Main changed after the sheet
  # drew stays closed until a sheet names it. A part the choices bring in
  # opens only once a Preview refused it, since only then does the sheet name it.
  def event("compare_replace", %{"parts" => parts}, socket) when is_list(parts) do
    a = socket.assigns

    with %{mode: :parts, status: status} = pick <- a.comparison_pick,
         true <- status not in [:loading, :committing] and !a.comparison_busy,
         round when not is_nil(round) <- Proposals.round(a.project, a.comparison.id) do
      {socket, reverted} = recheck(socket, pick, round)
      pick = socket.assigns.comparison_pick

      colliding =
        List.flatten(Map.values(pick.collisions)) ++ Enum.map(pick.refused, &elem(&1, 0))

      replace = Enum.sort(Enum.uniq(pick.replace ++ Enum.filter(parts, &(&1 in colliding))))

      assign(socket,
        comparison_pick: %{pick | replace: replace},
        compare_error: if(reverted != [], do: reverted_message(socket, reverted))
      )
    else
      _ -> socket
    end
  end

  # 1-click full Take: saves a History revision automatically, no confirm modal.
  def event("compare_pick", %{"id" => id} = params, socket) do
    fresh =
      if round = socket.assigns.comparison,
        do: Proposals.round(socket.assigns.project, round.id)

    with %{} <- fresh,
         nil <- Compare.take_closed(fresh, socket.assigns.comparison_repick),
         false <- socket.assigns.comparison_busy,
         false <- match?(%{status: :committing}, socket.assigns.comparison_pick),
         card when not is_nil(card) <- Enum.find(Compare.cards(fresh), &(&1.proposal.id == id)),
         main = Compare.main_state(fresh, socket.assigns.project),
         %{take?: true} <- Compare.outcome(card, main) do
      take_whole(socket, fresh, card, Map.get(params, "switch_agent", "true") == "true")
    else
      closed when is_binary(closed) ->
        socket
        |> put_round(comparison: fresh)
        |> put_flash(:error, Compare.with_period(closed))

      %{take?: false, label: label, reason: reason} ->
        put_flash(socket, :error, "#{label}: #{Compare.with_period(reason)}")

      _ ->
        put_flash(socket, :error, "This proposal is not ready to pick.")
    end
  end

  # A contender's question answered from its card goes to that fork's agent,
  # the same message its own thread would send. A blank answer sends nothing.
  def event("compare_answer", %{"proposal" => id, "answer" => answer}, socket)
      when is_binary(answer) do
    case String.trim(answer) do
      "" -> socket
      answer -> send_answer(socket, id, answer)
    end
  end

  def event("compare_pick_close", _, socket) do
    if match?(%{status: :committing}, socket.assigns.comparison_pick),
      do: socket,
      else: socket |> discard_preview() |> assign(comparison_pick: nil)
  end

  def event("compare_confirm", %{"mode" => "parts", "action" => "preview"}, socket) do
    a = socket.assigns

    with %{mode: :parts, choices: choices, status: state, replace: replace} <- a.comparison_pick,
         true <- state not in [:loading, :committing] && !a.comparison_busy,
         {:ok, plan} <-
           Proposals.preview_mixed(a.project, a.comparison.id, choices, replace: replace) do
      request = Ecto.UUID.generate()
      parent = a.project
      round = Proposals.round(parent, a.comparison.id)
      owner = self()

      socket
      |> discard_preview()
      |> assign(
        comparison_pick:
          %{a.comparison_pick | status: :loading, preview: nil}
          |> Map.put(:request, request),
        compare_error: nil
      )
      |> start_async(:comparison_start, fn ->
        {:ok, {:mixed_preview, request, Compare.compose_preview(parent, round, plan, owner)}}
      end)
    else
      {:error, reason} -> refused(socket, reason)
      _ -> socket
    end
  end

  def event("compare_confirm", %{"mode" => "parts", "action" => "take"} = params, socket) do
    a = socket.assigns

    with %{mode: :parts, status: :ready, preview: preview} = pick <- a.comparison_pick,
         true <- !a.comparison_busy && params["token"] == preview.plan.token,
         true <- preview.plan.required == [] || params["required"] == "true",
         round when not is_nil(round) <- Proposals.round(a.project, a.comparison.id),
         :ok <-
           Proposals.pick_mixed_async(a.project, round.id, preview.plan,
             confirmed_required: preview.plan.required
           ) do
      socket
      |> assign(
        comparison_pick: %{pick | status: :committing},
        comparison_busy: true,
        compare_error: nil
      )
      |> changed(round.id)
    else
      {:error, reason} ->
        assign(socket, compare_error: reason)

      false ->
        assign(socket, compare_error: "Confirm the required additions before taking parts.")

      _ ->
        socket
    end
  end

  def event("compare_confirm", %{"mode" => "parts"}, socket), do: socket

  def event("compare_confirm", params, socket) do
    a = socket.assigns

    if a.comparison_pick && Map.get(a.comparison_pick, :mode) != :parts && !a.comparison_busy do
      parent = if a.proposal_origin, do: a.proposal_origin.parent, else: a.project

      # A verdict recorded since the tray opened is replaced only after a fresh
      # confirmation below, so this reads the rule as a repick.
      with fresh when not is_nil(fresh) <- Proposals.round(parent, a.comparison.id),
           nil <- Compare.take_closed(fresh, true),
           card when not is_nil(card) <-
             Enum.find(Compare.cards(fresh), &(&1.proposal.id == a.comparison_pick.proposal.id)),
           true <- Compare.pickable?(card) do
        socket = select_pick(socket, fresh, card)

        if Compare.recorded?(fresh) &&
             {fresh.picked_proposal_id, fresh.picked_at, fresh.pick_data["plan_token"]} !=
               {a.comparison.picked_proposal_id, a.comparison.picked_at,
                a.comparison.pick_data["plan_token"]} do
          assign(socket,
            compare_error:
              "Another proposal was picked. Review this replacement and confirm again."
          )
        else
          if a.comparison_pick.preview != socket.assigns.comparison_pick.preview do
            assign(socket,
              compare_error: "This proposal changed. Review the Take tray and confirm again."
            )
          else
            case Proposals.pick_async(parent, fresh.id, card.proposal.id,
                   switch_agent: Map.get(params, "switch_agent", "true") == "true"
                 ) do
              :ok ->
                signature = {"picking", fresh.picked_at, Compare.before_revision(fresh)}

                socket
                |> assign(
                  comparison_busy: true,
                  compare_error: nil,
                  comparison_states:
                    Map.put(socket.assigns.comparison_states, fresh.id, signature)
                )
                |> changed(fresh.id)

              {:error, message} ->
                assign(socket, comparison_busy: false, compare_error: message)
            end
          end
        end
      else
        # The fresh round reaches the stage, so every tile closes Take with the tray.
        closed when is_binary(closed) ->
          socket
          |> assign(comparison_pick: nil)
          |> put_flash(:error, Compare.with_period(closed))
          |> changed(a.comparison.id)

        _ ->
          socket
          |> assign(comparison_pick: nil)
          |> put_flash(:error, "This proposal is no longer available to pick.")
      end
    else
      socket
    end
  end

  # 1-click full Take from a proposal's own page banner.
  def event("compare_origin_pick", params, socket) do
    with %{parent: parent, round: round} <- socket.assigns.proposal_origin,
         fresh when not is_nil(fresh) <- Proposals.round(parent, round.id),
         nil <- Compare.take_closed(fresh, true),
         card when not is_nil(card) <-
           Enum.find(Compare.cards(fresh), &(&1.proposal.project_id == socket.assigns.project.id)),
         main = Compare.main_state(fresh, parent),
         %{take?: true} <-
           Compare.outcome(card, main, way_out: Compare.by_part_on_board()) do
      take_whole(socket, fresh, card, Map.get(params || %{}, "switch_agent", "true") == "true")
    else
      closed when is_binary(closed) ->
        put_flash(socket, :error, Compare.with_period(closed))

      %{take?: false, label: label, reason: reason} ->
        put_flash(socket, :error, "#{label}: #{Compare.with_period(reason)}")

      _ ->
        put_flash(
          socket,
          :error,
          "This proposal needs finished parts in Main before you can pick it."
        )
    end
  end

  def event("compare_image_remove", %{"path" => path}, socket),
    do: assign(socket, compare_images: Enum.reject(socket.assigns.compare_images, &(&1 == path)))

  def event("compare_file_remove", %{"path" => path}, socket),
    do: assign(socket, compare_files: Enum.reject(socket.assigns.compare_files, &(&1 == path)))

  def event(_, _, socket), do: socket

  defp eval_round(socket) do
    a = socket.assigns

    with false <- Clay.Hosted.enabled?(),
         nil <- a.project.parent_id,
         %{id: id} <- a.comparison do
      Proposals.round(a.project, id)
    else
      _ -> nil
    end
  end

  defp eval_unavailable(socket) do
    socket
    |> clear_eval()
    |> put_flash(:error, "Open a comparison on Clay Local to save it as an eval.")
  end

  defp discard_preview(socket) do
    case socket.assigns.comparison_pick do
      %{mode: :parts, preview: %{directory: directory, cleanup: cleanup}} ->
        send(cleanup, :cleanup)
        File.rm_rf(directory)

      _ ->
        :ok
    end

    push_event(socket, "mixed:close", %{})
  end

  defp clear_eval(socket),
    do:
      assign(socket,
        comparison_eval_form: nil,
        comparison_eval_error: nil,
        comparison_eval_saved: nil
      )

  defp take_whole(socket, fresh, card, switch_agent) do
    parent =
      if socket.assigns.proposal_origin,
        do: socket.assigns.proposal_origin.parent,
        else: socket.assigns.project

    case Compare.take_preview(fresh, card.proposal, parent) do
      {:ok, %{collision: collision}} when is_binary(collision) ->
        put_flash(socket, :error, Compare.with_period(collision))

      {:error, reason} ->
        put_flash(socket, :error, Compare.with_period(reason))

      {:ok, _} ->
        case Proposals.pick_async(parent, fresh.id, card.proposal.id, switch_agent: switch_agent) do
          :ok ->
            signature = {"picking", fresh.picked_at, Compare.before_revision(fresh)}

            socket =
              socket
              |> discard_preview()
              |> put_round(
                comparison: fresh,
                comparison_pick: nil,
                comparison_busy: true,
                compare_error: nil,
                comparison_states: Map.put(socket.assigns.comparison_states, fresh.id, signature)
              )
              |> changed(fresh.id)

            if origin = socket.assigns.proposal_origin,
              do:
                assign(socket,
                  proposal_origin: Compare.origin(origin.parent, fresh, socket.assigns.project.id)
                ),
              else: socket

          {:error, message} ->
            put_flash(socket, :error, Compare.with_period(message))
        end
    end
  end

  defp select_pick(socket, round, card) do
    parent =
      if socket.assigns.proposal_origin,
        do: socket.assigns.proposal_origin.parent,
        else: socket.assigns.project

    socket =
      put_round(socket,
        comparison: round,
        comparison_pick:
          Map.put(card, :preview, Compare.take_preview(round, card.proposal, parent)),
        comparison_undone: Proposals.pick_undone?(parent, round),
        compare_error: nil,
        comparison_states:
          Map.put(socket.assigns.comparison_states, round.id, Compare.pick_signature(round))
      )

    if origin = socket.assigns.proposal_origin,
      do:
        assign(socket,
          proposal_origin: Compare.origin(origin.parent, round, socket.assigns.project.id)
        ),
      else: socket
  end

  defp open(socket, id, repick?) do
    case Proposals.round(socket.assigns.project, id) do
      nil ->
        put_flash(socket, :error, "This comparison is no longer available.")

      round ->
        socket
        |> discard_preview()
        |> Feeds.comparison_view(nil)
        # Closing a card goes back to the tab it opened from; the round lives on
        # Talk. Leaving Print ends its source view, which pauses the stage like a card.
        |> Shared.set_tab("chat")
        |> clear_eval()
        |> put_round(
          comparison: round,
          comparison_pick: nil,
          comparison_end: false,
          comparison_repick: repick? and Compare.repickable?(round),
          compare_error: nil,
          comparison_states:
            Map.put(socket.assigns.comparison_states, id, Compare.pick_signature(round))
        )
        |> refresh()
    end
  end

  defp start(params, socket) do
    a = socket.assigns

    stored =
      consume_uploaded_entries(socket, :attach, fn %{path: tmp}, entry ->
        path = Pipeline.store_upload(a.project, tmp, entry.client_name)
        {:ok, path}
      end)

    {img_paths, file_paths} = Enum.split_with(stored, &(Pipeline.kind(&1) == :image))
    rel = &Path.relative_to(&1, a.project.dir)

    images =
      Enum.uniq(a.compare_images ++ Enum.map(img_paths, rel) ++ Enum.map(a.snapshots, & &1.path))

    files = Enum.uniq(a.compare_files ++ Enum.map(file_paths, rel))

    socket =
      assign(socket,
        compare_images: images,
        compare_files: files,
        compare_form: to_form(%{"request" => params["request"] || ""})
      )

    lineup = Compare.normalize(params["lineup"] || %{}, a.compare_options)
    raw_request = params["request"] || ""

    request =
      if String.trim(raw_request) != "" and files != [] do
        notes = Enum.map(files, &ClayWeb.Project.Live.Media.attached_note/1)
        Enum.join([String.trim(raw_request) | notes], "\n\n")
      else
        raw_request
      end

    project = a.project
    lv = self()

    setup =
      if length(lineup) in 2..4 and String.trim(request) != "" do
        %{
          id: "starting:" <> Ecto.UUID.generate(),
          step: :saving,
          lineup: Enum.map(lineup, &Proposals.resolve_choice(project, &1)),
          manifest: Compare.manifest(project)
        }
      end

    on_step =
      if setup, do: fn step -> send(lv, {:compare_setup, setup.id, step}) end

    socket
    |> assign(compare_starting: true, compare_setup: setup, compare_error: nil)
    |> start_async(:comparison_start, fn ->
      Proposals.start(project, request, lineup, images, on_step: on_step)
    end)
  end

  def started(socket, round) do
    HeldRequest.take(socket)

    socket
    |> HeldRequest.clear()
    |> clear_eval()
    # The start can land while Print shows a source. Leaving the tab ends it.
    |> Shared.set_tab("chat")
    |> put_round(
      comparison: round,
      comparison_end: false,
      compare_starting: false,
      compare_setup: nil,
      compare_form: nil,
      compare_error: nil,
      compare_images: [],
      compare_files: [],
      composer: to_form(%{"text" => ""}),
      snapshots: [],
      comparison_repick: false,
      comparison_states:
        Map.put(socket.assigns.comparison_states, round.id, Compare.pick_signature(round))
    )
    |> refresh()
    |> push_event("composer:sent", %{})
  end

  # The parent page has no Continue for a contender's own pause.
  defp answer_error(:allowance_paused), do: "That proposal is paused. Open it to continue."

  defp answer_error(reason) when reason in [:read_only, :insufficient_credits],
    do: ClayWeb.Project.Live.Conversation.decline_error(reason)

  defp answer_error(_reason), do: "Could not send that answer"

  # The checks are the ones that draw the card's answer controls, run on a fresh
  # round. The answer is one of the options, or any words when the question
  # offers none. The fork's agent checks the round again as it takes the
  # answer. The call can wait up to a minute on a stuck agent, so it runs off
  # this process. `comparison_answering` keeps the answer on its way until the
  # agent replies, also while the board is closed, so the card shows it and a
  # second tap sends nothing.
  defp send_answer(%{assigns: %{comparison_answering: answering}} = socket, id, _answer)
       when is_map_key(answering, id),
       do: socket

  defp send_answer(socket, id, answer) do
    a = socket.assigns

    with round when not is_nil(round) <- a.comparison,
         fresh when not is_nil(fresh) <- Proposals.round(a.project, round.id),
         nil <- Compare.take_closed(fresh, a.comparison_repick),
         %{state: state} when state in [:done, :stopped, :failed] <-
           Enum.find(fresh.proposals, &(&1.id == id)),
         %{question: %{} = question} = card <-
           Enum.find(a.comparison_cards, &(&1.proposal.id == id)),
         true <- Question.free_text?(question) or Question.picked?(question, answer),
         %{id: fork} <- card.proposal.project do
      repick = a.comparison_repick

      socket
      |> assign(comparison_answering: Map.put(a.comparison_answering, id, answer))
      |> update_card(id, &%{&1 | answering: answer})
      |> start_async({:compare_answer, id}, fn -> Clay.Agent.answer(fork, answer, repick) end)
    else
      closed when is_binary(closed) -> put_flash(socket, :error, Compare.with_period(closed))
      _ -> put_flash(socket, :error, "That question is no longer open.")
    end
  end

  # A refused Preview may name a part Main changed that the tray did not lock,
  # such as one a chosen part brings in. The tray then offers Replace for it.
  defp refused(%{assigns: %{comparison_pick: %{mode: :parts} = pick}} = socket, reason) do
    case Proposals.round(socket.assigns.project, socket.assigns.comparison.id) do
      nil ->
        assign(socket, compare_error: reason)

      round ->
        {socket, reverted} = recheck(socket, pick, round, true)

        assign(socket,
          compare_error:
            if(reverted == [], do: reason, else: reverted_message(socket, reverted, reason))
        )
    end
  end

  defp refused(socket, reason), do: assign(socket, compare_error: reason)

  # Names the tray's empty choice as its picker does (`Compare.keep_main/2`).
  defp reverted_message(socket, names, refusal \\ nil) do
    a = socket.assigns
    Compare.reverted(names, Compare.keep_main(a.comparison, a.comparison_undone), refusal)
  end

  # What collides with Main now. A chosen source Main has locked since goes back
  # to the empty choice, with any preview of it (`Compare.drop_locked/3`), unless its
  # Take is landing. The parts the choices bring in take a plan to find, so
  # they are rechecked only after a Preview refused one, and not while a
  # preview renders or a Take lands. Returns the parts that went back.
  defp recheck(socket, pick, round, refused? \\ false) do
    project = socket.assigns.project
    pick = %{pick | collisions: MixedPick.collisions(project, round)}

    {pick, reverted} =
      if pick.status == :committing,
        do: {pick, []},
        else: Compare.drop_locked(round, pick, project)

    {socket, pick} =
      if reverted == [],
        do: {socket, pick},
        else:
          {discard_preview(socket),
           %{Map.delete(pick, :request) | status: :editing, preview: nil}}

    refused =
      cond do
        pick.status in [:loading, :committing] -> pick.refused
        refused? or pick.refused != [] -> MixedPick.plan_collisions(project, round, pick.choices)
        true -> []
      end

    {assign(socket, comparison_pick: %{pick | refused: refused}), reverted}
  end

  defp update_card(socket, id, fun) do
    cards =
      Enum.map(socket.assigns.comparison_cards, fn
        %{proposal: %{id: ^id}} = card -> fun.(card)
        card -> card
      end)

    put_round(socket, comparison_cards: cards)
  end

  def start_failed(socket, message) do
    socket = assign(socket, compare_starting: false, compare_setup: nil)

    if socket.assigns.compare_form,
      do: assign(socket, compare_error: message),
      else: put_flash(socket, :error, message)
  end

  def info({:compare_setup, id, step}, %{assigns: %{compare_setup: %{id: id} = setup}} = socket) do
    {:noreply, assign(socket, compare_setup: %{setup | step: step})}
  end

  def info({:compare_setup, _id, _step}, socket), do: {:noreply, socket}

  def info({:round, {:progress, project_id, kind, data}}, socket) do
    with :ok <- Clay.Authz.authorize(socket.assigns.current_scope, :read, socket.assigns.project),
         {:ok, fork} <- Projects.get(socket.assigns.current_scope, project_id),
         true <- fork.parent_id == socket.assigns.project.id do
      cards =
        Enum.map(socket.assigns.comparison_cards, fn card ->
          if card.proposal.project_id == project_id,
            do: Compare.progress(card, kind, data),
            else: card
        end)

      round = socket.assigns.comparison
      round = if round, do: %{round | proposals: Enum.map(cards, & &1.proposal)}
      {:noreply, put_round(socket, comparison_cards: cards, comparison: round)}
    else
      _ ->
        {:noreply, ClayWeb.Project.Live.Cues.sync_contenders(socket, socket.assigns.comparison)}
    end
  end

  def info({:round, id}, socket), do: {:noreply, changed(socket, id)}

  def info({:proposal_round, parent_id, id}, socket) do
    with ^id <- socket.assigns.comparison_parent_subscription,
         %{parent: %{id: ^parent_id}} <- socket.assigns.proposal_origin,
         {:ok, parent} <- Projects.get(socket.assigns.current_scope, parent_id),
         {:ok, fork} <- Projects.get(socket.assigns.current_scope, socket.assigns.project.id),
         true <- fork.parent_id == parent.id,
         round when not is_nil(round) <- Proposals.round(parent, id),
         true <- Enum.any?(round.proposals, &(&1.project_id == fork.id)) do
      {:noreply, changed(socket, id)}
    else
      _ -> {:noreply, sync_parent_lifecycle(socket, nil)}
    end
  end

  def info(:comparison_tick, socket), do: {:noreply, tick(socket)}

  # Preview work belongs to the page. Accepted Takes report through saved rounds.
  def async(:comparison_start, {:ok, {:ok, {:mixed_preview, request, result}}}, socket) do
    case socket.assigns.comparison_pick do
      %{mode: :parts, request: ^request} = pick ->
        case result do
          {:ok, preview} ->
            {:noreply,
             socket
             |> assign(
               comparison_pick: %{pick | status: :ready, preview: preview},
               compare_error: nil
             )
             |> push_event("mixed:preview", %{id: request, manifest: preview.manifest})}

          {:error, reason} ->
            {:noreply,
             assign(socket, comparison_pick: %{pick | status: :editing}, compare_error: reason)}
        end

      _ ->
        if match?({:ok, _}, result) do
          send(elem(result, 1).cleanup, :cleanup)
          File.rm_rf(elem(result, 1).directory)
        end

        {:noreply, socket}
    end
  end

  def async(:comparison_start, {:ok, {:ok, round}}, socket),
    do: {:noreply, started(socket, round)}

  def async(:comparison_start, {:ok, {:error, message}}, socket),
    do: {:noreply, start_failed(socket, message)}

  def async(
        :comparison_start,
        {:exit, _reason},
        %{assigns: %{comparison_pick: %{mode: :parts} = pick}} = socket
      ),
      do:
        {:noreply,
         assign(socket,
           comparison_busy: false,
           comparison_pick: %{pick | status: if(pick.preview, do: :ready, else: :editing)},
           compare_error: "This selection could not finish. Preview again or retry Take."
         )}

  def async(:comparison_start, {:exit, _reason}, socket),
    do:
      {:noreply,
       start_failed(
         socket,
         "The comparison could not start. Try again."
       )}

  # A card's answer is back from the contender's agent. An answer it took, or
  # one it may still take after the call ran out, leaves the card. One it
  # refused brings the options back drawn anew, so none keeps the tap's mark,
  # and a typed one back into the field.
  def async({:compare_answer, id}, result, socket) do
    {sent?, error} = answer_result(result)
    {answer, answering} = Map.pop(socket.assigns.comparison_answering, id)

    socket =
      socket
      |> assign(comparison_answering: answering)
      |> update_card(id, fn card ->
        if sent?,
          do: %{card | answering: nil, question: nil, draft: nil},
          else: %{card | answering: nil, draft: answer}
      end)

    # A closed reason or a decline text may end in a period already.
    # with_period/1 leaves exactly one.
    {:noreply, if(error, do: put_flash(socket, :error, Compare.with_period(error)), else: socket)}
  end

  defp answer_result({:ok, :ok}), do: {true, nil}

  defp answer_result({:ok, {:error, :submission_interrupted}}),
    do:
      {true,
       "Could not confirm your answer. Check that proposal's conversation before you answer again."}

  defp answer_result({:ok, {:error, {:closed, reason}}}), do: {false, reason}
  defp answer_result({:ok, {:error, reason}}), do: {false, answer_error(reason)}
  defp answer_result({:exit, _reason}), do: {false, answer_error(:exit)}

  def show_pick_toast(socket, round),
    do:
      Shared.show_toast(
        socket,
        if(Compare.mixed?(round),
          do: Compare.verdict(round),
          else: "Picked #{Compare.label(Compare.winner(round))}"
        ),
        Compare.before_revision(round)
      )

  @doc false
  def comparison_picked(socket, round) do
    socket =
      socket
      |> discard_preview()
      |> put_round(
        comparison: nil,
        comparison_cards: [],
        comparison_pick: nil,
        comparison_busy: false,
        comparison_end: false,
        comparison_repick: false,
        compare_error: nil
      )

    socket =
      socket
      |> sync_parent_lifecycle(nil)
      |> ClayWeb.Project.Live.Cues.sync_contenders(nil)

    if origin = socket.assigns.proposal_origin do
      push_navigate(socket, to: "/p/#{origin.parent.id}?picked=#{round.id}")
    else
      case Projects.get(socket.assigns.current_scope, socket.assigns.project.id) do
        {:ok, project} ->
          socket =
            socket
            |> Feeds.show_main()
            |> Shared.put_project(project)
            # A pick from another tab can land while this page's Print shows a contender.
            |> Shared.set_tab("chat")
            |> Editing.load_scene()
            |> Editing.load_manifest()
            |> Editing.load_params()
            |> Editing.load_history()

          socket
          |> push_event("viewer:scene", socket.assigns.manifest || %{"objects" => []})
          |> push_event("multicam:taken", %{round_id: round.id})
          |> show_pick_toast(round)

        _ ->
          put_flash(socket, :error, "This project is no longer available.")
      end
    end
  end

  # Rereads the round, since a proposal may have started again or a pick begun
  # after this view last updated. Then the round stays in view and says why.
  # stop/2 refuses a pick on its own.
  defp end_round(socket) do
    a = socket.assigns
    round = Proposals.round(a.project, a.comparison.id)

    case {Compare.ender(round), Compare.picking?(round)} do
      {{_, "compare_end"}, _} ->
        case Proposals.stop(a.project, round.id) do
          :ok -> socket |> close_view() |> put_flash(:info, "Comparison ended.")
          refused -> stopped(socket, round.id, refused)
        end

      {{_, "compare_stop"}, _} ->
        socket
        |> changed(round.id)
        |> put_flash(:info, "A proposal started again, so the comparison stays open.")

      {nil, true} ->
        socket
        |> changed(round.id)
        |> put_flash(:info, "A pick is under way, so the comparison stays open.")

      _ ->
        close_view(socket)
    end
  end

  # A refused stop keeps the round in view; the reread shows why.
  defp stopped(socket, round_id, :ok), do: changed(socket, round_id)

  defp stopped(socket, round_id, {:error, :busy}) do
    socket
    |> changed(round_id)
    |> put_flash(:info, "A pick is under way, so the comparison stays open.")
  end

  defp stopped(socket, round_id, {:error, :closed}), do: changed(socket, round_id)

  # Leaving the view drops ?round= from the URL but keeps the Talk tab and the
  # selection, since the stage's end control works from any tab.
  defp close_view(socket) do
    socket
    |> discard_preview()
    |> Feeds.comparison_view(nil)
    |> clear_eval()
    |> put_round(
      comparison: nil,
      comparison_cards: [],
      comparison_pick: nil,
      comparison_repick: false,
      comparison_busy: false,
      comparison_end: false
    )
    |> ClayWeb.Project.Live.Cues.sync_contenders(nil)
    |> put_parts_round()
    |> then(&push_patch(&1, to: Shared.project_path(&1, Shared.url_state(&1.assigns))))
  end

  # Parts offers part choices from the newest open round, so an ended round
  # leaves it at once. A proposal page offers none.
  defp put_parts_round(%{assigns: %{proposal_origin: nil, project: project}} = socket),
    do: assign(socket, parts_round: Proposals.latest_open_round(project))

  defp put_parts_round(socket), do: socket
end
