defmodule ClayWeb.Project.Compare do
  @moduledoc "Compare's request sheet, live round and saved verdict row."
  use ClayWeb, :html

  alias Clay.{Agent, Assembly, Chat, Project, Projects, Proposals, Scene}
  alias Clay.Agent.{Catalog, Usage}
  alias Clay.Proposals.{Metrics, Outcome, Round}
  alias Clay.Workpad.Drafts
  alias ClayWeb.Chat.{Question, Turn}
  alias ClayWeb.ChatComponents

  def initial(project, scope, history \\ []) do
    origin =
      with id when not is_nil(id) <- project.parent_id,
           {:ok, parent} <- Projects.get(scope, id),
           round when not is_nil(round) <-
             Enum.find(Proposals.rounds(parent), fn r ->
               Enum.any?(r.proposals, &(&1.project_id == project.id))
             end) do
        origin(parent, round, project.id)
      else
        _ -> nil
      end

    rounds = for %{"comparison" => round} <- history, round, do: round
    open = if is_nil(origin), do: Proposals.latest_open_round(project)

    comparison =
      if is_nil(project.parent_id),
        do: Enum.find(Enum.reverse(rounds), &picking?/1) || open,
        else: if(origin && picking?(origin.round), do: origin.round)

    states = Map.new(rounds, &{&1.id, pick_signature(&1)})

    states =
      if origin, do: Map.put(states, origin.round.id, pick_signature(origin.round)), else: states

    %{
      compare_form: nil,
      compare_starting: false,
      compare_setup: nil,
      compare_options: [],
      compare_lineup: [],
      compare_images: [],
      compare_files: [],
      compare_error: nil,
      comparison_eval_form: nil,
      comparison_eval_error: nil,
      comparison_eval_saved: nil,
      comparison: comparison,
      comparison_cards: [],
      comparison_main: main_state(nil, project),
      comparison_pick: nil,
      # Per proposal id, a card's answer still on its way to the agent.
      comparison_answering: %{},
      comparison_busy: picking?(comparison),
      comparison_end: false,
      comparison_end_ready: 0,
      comparison_undone: false,
      comparison_repick: false,
      comparison_states: states,
      comparison_timer: nil,
      comparison_parent_subscription: nil,
      parts_round: open,
      proposal_origin: origin
    }
  end

  def entry(%{"kind" => "round", "round_id" => id} = entry, project),
    do: entry(entry, project, Proposals.round(project, id))

  def entry(entry, _project), do: entry

  def entry(entry, project, round),
    do:
      Map.merge(entry, %{
        "comparison" => round,
        "pick_undone" => Proposals.pick_undone?(project, round)
      })

  def cards(round, previous \\ [])
  def cards(nil, _previous), do: []

  def cards(round, previous) do
    Enum.map(round.proposals, fn proposal ->
      case Enum.find(previous, &(&1.proposal.id == proposal.id)) do
        nil ->
          card_data(proposal)

        card ->
          metrics =
            if proposal.state == :running and
                 proposal.metrics["started_at"] == card.proposal.metrics["started_at"],
               do:
                 Map.merge(
                   proposal.metrics,
                   Map.take(card.proposal.metrics, ~w(tokens cost_usd payer plan pricing_basis))
                 ),
               else: proposal.metrics

          %{
            card
            | proposal: %{proposal | metrics: metrics},
              parts: proposal.metrics["parts"] || card.parts
          }
      end
    end)
  end

  def progress(card, :activity, activity) do
    turn = if card.turn, do: Map.put(card.turn, "live", activity)
    %{card | activity: activity, turn: turn}
  end

  def progress(card, :render, render), do: Map.put(card, :render, render)

  def progress(card, :usage, usage) do
    %{card | proposal: %{card.proposal | metrics: Map.merge(card.proposal.metrics, usage)}}
  end

  def progress(card, :chat, entry) do
    card = card |> project_turn(entry) |> project_end(entry)

    case entry["kind"] do
      "narration" ->
        %{card | narration: entry["text"]}

      "question" ->
        %{card | question: entry, draft: nil}

      "user" ->
        %{card | question: nil, draft: nil}

      "pad_item" ->
        picture = entry |> Map.get("pictures", []) |> List.last()
        card = if note = note_text(entry), do: %{card | note: note}, else: card

        if picture,
          do: %{card | picture: ChatComponents.file_url(card.proposal.project, picture)},
          else: card

      "image" ->
        %{card | picture: ChatComponents.file_url(card.proposal.project, entry["path"])}

      "tool" ->
        metrics = Map.update(card.proposal.metrics, "tool_calls", 1, &((&1 || 0) + 1))
        %{card | proposal: %{card.proposal | metrics: metrics}}

      _ ->
        card
    end
  end

  # A discard the stage must see: `stage_round/1` keeps the discarded id.
  def progress(card, :drafts, id) do
    %{
      card
      | proposal: %{card.proposal | metrics: Map.put(card.proposal.metrics, "discarded", id)}
    }
  end

  def progress(card, _kind, _data), do: card

  defp project_turn(card, %{"kind" => "turn_start"} = entry) do
    turn = Turn.start(entry) |> Map.put("id", "proposal-#{card.proposal.id}")
    %{card | turn: turn, narration: nil, activity: nil}
  end

  defp project_turn(card, %{"kind" => "turn_end", "turn_id" => id} = entry) do
    case card.turn do
      %{"turn_id" => ^id} = turn ->
        %{
          card
          | turn: turn |> Turn.close(entry["at"]) |> Map.put("complete", true),
            activity: nil
        }

      _ ->
        card
    end
  end

  defp project_turn(card, %{"kind" => kind} = entry) when kind in ~w(tool narration) do
    turn =
      case card.turn do
        %{"state" => "working"} = turn -> Turn.add(turn, entry)
        _ -> Turn.new(entry, entry["at"])
      end

    %{card | turn: contender_turn(turn, card)}
  end

  defp project_turn(card, %{"kind" => "user", "queued" => true}), do: card

  defp project_turn(card, %{"kind" => "user"}) do
    %{card | turn: nil, narration: nil, activity: nil}
  end

  defp project_turn(card, %{"kind" => kind} = entry) when kind in ~w(status assistant) do
    case card.turn do
      nil ->
        card

      turn ->
        cond do
          is_map(entry["usage"]) ->
            %{card | turn: Turn.add(turn, entry)}

          entry["text"] == "Stopped." or is_nil(turn["turn_id"]) ->
            %{card | turn: Turn.close(turn, entry["at"]), activity: nil}

          true ->
            card
        end
    end
  end

  defp project_turn(card, _entry), do: card

  # Whether the contender's last turn ended, and the error or stop it reported.
  # The proposal still reads running until Clay has measured the turn, which can
  # take minutes under load; the tile says how the turn ended before that.
  # Works on a card and on the accumulator `turn_state/1` folds.
  defp project_end(acc, %{"kind" => "turn_start"}),
    do: %{acc | ended: false, error: nil, stopped: false}

  defp project_end(acc, %{"kind" => "turn_end"}), do: %{acc | ended: true}

  defp project_end(acc, %{"kind" => "status", "level" => "error", "text" => text})
       when is_binary(text) and text != "",
       do: %{acc | error: text}

  defp project_end(acc, %{"kind" => "status", "text" => "Stopped" <> _}),
    do: %{acc | stopped: true, ended: true}

  defp project_end(acc, _entry), do: acc

  defp turn_state(history),
    do: Enum.reduce(history, %{ended: false, error: nil, stopped: false}, &project_end(&2, &1))

  defp note_text(%{"text" => text}) when is_binary(text) and text != "", do: text
  defp note_text(_entry), do: nil

  defp contender_turn(turn, card) do
    turn
    |> Map.put("id", "proposal-#{card.proposal.id}")
    |> Map.put("live", card.activity)
  end

  def available_proposals(round), do: Enum.filter(round.proposals, & &1.project)

  def repickable?(round), do: recorded?(round) and is_nil(take_closed(round, true))

  @doc """
  The proposal page's view of its round. Its Pick reads the board's outcome
  (`outcome/2`), so a part Main also changed closes it there too. `collision`
  names that part: only the board can take it, by part. A contender `pickable?/1`
  rejects (still working, or with nothing to take) names none, and Main is not
  hashed.
  """
  def origin(parent, round, project_id) do
    proposal = Enum.find(round.proposals, &(&1.project_id == project_id))
    card = proposal && %{proposal: proposal, parts: parts(proposal.project), question: nil}

    main =
      if card && pickable?(card), do: main_state(round, parent), else: main_state(nil, parent)

    outcome = card && outcome(card, main)

    %{
      parent: parent,
      round: round,
      proposal: proposal,
      pickable?: outcome && outcome.take?,
      collision:
        proposal && Outcome.collision(Map.get(main.collisions, proposal.id, []), main.names)
    }
  end

  @doc "The way out of a collision on the proposal page, which has no per-part Take."
  def by_part_on_board,
    do: "Open the comparison and choose sources by part to replace Main's version"

  defp parts(nil), do: 0

  defp parts(project) do
    case Scene.read(project) do
      {:ok, scene} -> Enum.count(scene.objects, &(&1.role == "part"))
      _ -> 0
    end
  end

  defp card_data(proposal) do
    project = proposal.project
    history = if project, do: Chat.history(project, 200), else: []

    pad =
      case history do
        [first | _] -> Chat.pad_items(project, first["id"], List.last(history)["id"])
        [] -> []
      end

    picture =
      pad
      |> Enum.reverse()
      |> Enum.flat_map(&(&1["pictures"] || []))
      |> Enum.find_value(fn rel -> project && ChatComponents.file_url(project, rel) end)

    running? = proposal.state == :running
    activity = if project && running?, do: Agent.activity(project.id)
    {arranged, question} = ChatComponents.arrange(history, running: running?)
    turn = ChatComponents.open_turn(arranged)

    turn =
      if turn,
        do:
          turn
          |> Map.put("id", "proposal-#{proposal.id}")
          |> Map.put("live", activity)
          |> Map.delete("pad")

    narration =
      history
      |> Enum.reverse()
      |> Enum.take_while(&(&1["kind"] != "user"))
      |> Enum.find(&(&1["kind"] == "narration"))

    %{ended: ended, error: error, stopped: stopped} = turn_state(history)

    %{
      proposal: proposal,
      render: render_state(project),
      picture: picture,
      note: pad |> Enum.reverse() |> Enum.find_value(&note_text/1),
      ended: ended,
      error: error,
      stopped: stopped,
      parts: if(project, do: parts(project), else: proposal.metrics["parts"] || 0),
      activity: activity,
      turn: turn,
      narration: narration && narration["text"],
      question: question,
      # The answer on its way to the contender's agent, from this card.
      answering: nil,
      # The answer the agent last refused, back in the field of a typed answer.
      draft: nil
    }
  end

  defp render_state(nil), do: nil

  defp render_state(project) do
    Clay.Proposals.Queue.render_state()
    |> Enum.find_value(fn row ->
      if row.project && row.project.id == project.id, do: Map.drop(row, [:project])
    end)
  end

  def label(nil), do: "Unavailable source"

  def label(proposal) do
    module = Clay.Agent.Catalog
    metrics = Map.get(proposal, :metrics) || %{}
    model = metrics["runtime_model"] || proposal.model
    effort = metrics["runtime_effort"] || proposal.effort

    if Code.ensure_loaded?(module) and function_exported?(module, :label, 3) do
      apply(module, :label, [proposal.backend, model, effort])
    else
      [String.capitalize(proposal.backend), model, effort]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")
    end
  end

  def active?(round), do: Enum.any?(round.proposals, &(&1.state in [:queued, :running]))

  @doc """
  Whether the round ended without a pick: the person ended it or stopped it.
  Take stays open on what it can still take, so the row and the board say so.
  """
  def ended?(round), do: not is_nil(round.cancelled_at) and is_nil(round.picked_at)

  @doc """
  The control that ends `round`: Stop all while a proposal runs, End comparison
  once they have all finished. Nil when there is nothing to end: a pick is in
  progress, the round is picked or saved, or it is stopped with nothing running.
  """
  def ender(nil), do: nil

  def ender(round) do
    cond do
      picking?(round) || round.picked_at || round.swept_at -> nil
      active?(round) -> {"Stop all", "compare_stop"}
      not Clay.Proposals.Round.open?(round) -> nil
      true -> {"End comparison", "compare_end"}
    end
  end

  @doc "What the stage's own control does: end the round, or close a finished one's view."
  def stage_control(nil), do: nil

  def stage_control(round) do
    cond do
      picking?(round) -> nil
      control = ender(round) -> control
      true -> {"Close", "compare_board_close"}
    end
  end

  @doc "How many proposals can be taken now, from `outcomes/2`."
  def ready(outcomes), do: Enum.count(outcomes, fn {_id, outcome} -> outcome.take? end)

  def pickable?(card), do: Outcome.takeable?(card.proposal, card.parts)

  @doc """
  What the contender has and what the person can do: label, reason and whether
  Take is open. `main` comes from `main_state/2`. `opts` go to `Outcome.of/2`.
  """
  def outcome(card, main \\ %{collisions: %{}}, opts \\ []) do
    Outcome.of(
      card.proposal,
      [
        parts: card.parts,
        question?: Outcome.asked?(card.proposal, card.question),
        collisions: Map.get(main.collisions, card.proposal.id, []),
        names: Map.get(main, :names, %{})
      ] ++ opts
    )
  end

  @doc """
  Each card's outcome by proposal id. The stage reads this, not the cards, so a
  card's activity tick leaves the stage's payload alone.
  """
  def outcomes(cards, main), do: Map.new(cards, &{&1.proposal.id, outcome(&1, main)})

  @doc """
  What a running contender's stage tile shows beside its outcome, from the same
  card the board draws: the activity line (`line`), when the proposal started
  working (`since`, ISO 8601, which the browser ticks), the newest note and
  picture, `ended` once the turn has ended before Clay measures it, and live
  `stats` (parts changed, checks, weight, elapsed, cost). Nil for a proposal
  that isn't running. Counts that tick every second (tokens, lines written) are
  left out of `line`, so only a new step changes it.
  """
  def tile_live(%{proposal: %{state: :running} = p} = card) do
    %{
      "line" => tile_line(card),
      "since" => p.metrics["started_at"],
      "note" => card.note,
      "picture" => card.picture,
      "ended" => tile_ended(card),
      "stats" => tile_stats(p, card.parts, read_export?: false)
    }
  end

  def tile_live(_card), do: nil

  @doc "`tile_live/1` of each running card, by proposal id: the stage's `data-live`."
  def tile_lives(cards),
    do: for(card <- cards, live = tile_live(card), into: %{}, do: {card.proposal.id, live})

  @doc false
  def tile_line(%{turn: %{"state" => "working"} = turn}),
    do: join_detail(Turn.label(turn), Turn.detail(steady(turn["live"])))

  def tile_line(%{activity: %{} = activity} = card) do
    label = card.narration || "Thinking"

    case Turn.detail(steady(activity)) do
      {"Thinking it through", _since} when label == "Thinking" -> label
      detail -> join_detail(label, detail)
    end
  end

  def tile_line(%{render: %{state: :waiting, position: position}}),
    do: "Waiting for render, position #{position}"

  def tile_line(%{render: %{}}), do: "Rendering"
  def tile_line(_card), do: "Starting the agent"

  defp steady(nil), do: nil
  defp steady(live), do: Map.drop(live, ~w(tokens lines))

  defp join_detail(label, {label, _since}), do: label
  defp join_detail(label, {detail, _since}), do: label <> " · " <> detail
  defp join_detail(label, nil), do: label

  defp tile_ended(card) do
    closed? = match?(%{"state" => state} when state != "working", card.turn)

    cond do
      card.error && (card.ended or closed?) ->
        %{"label" => "Could not finish", "reason" => card.error, "tone" => "fail"}

      Map.get(card, :stopped) ->
        %{"label" => "Stopped", "reason" => "Stopped. Checking what changed.", "tone" => "warn"}

      not (card.ended or closed?) ->
        nil

      card.question ->
        %{
          "label" => "Needs your answer",
          "reason" => "It asked a question. Checking what changed.",
          "tone" => "warn"
        }

      true ->
        %{"label" => "Finished", "reason" => "Checking what changed", "tone" => "neutral"}
    end
  end

  defp tile_stats(proposal, parts \\ nil, opts \\ []) do
    metrics = proposal.metrics || %{}
    read_export? = Keyword.get(opts, :read_export?, true)

    changed =
      case metrics["changed"] do
        list when is_list(list) -> length(list)
        _ -> nil
      end

    checks =
      case metrics["checks"] do
        %{"pass" => p, "warn" => w, "fail" => f} ->
          %{"pass" => p, "warn" => w, "fail" => f}

        _ ->
          nil
      end

    elapsed_s =
      if is_number(metrics["minutes"]), do: round(metrics["minutes"] * 60)

    grams =
      cond do
        is_number(metrics["grams"]) -> Float.round(metrics["grams"] * 1.0, 1)
        read_export? -> export_grams(proposal.project)
        true -> nil
      end

    %{
      "changed" => changed,
      "parts" => parts || metrics["parts"],
      "checks" => checks,
      "grams" => grams,
      "since" => if(proposal.state == :running, do: metrics["started_at"]),
      "elapsed_s" => elapsed_s,
      "cost_usd" => if(is_number(metrics["cost_usd"]), do: metrics["cost_usd"]),
      "tokens" => if(is_number(metrics["tokens"]), do: metrics["tokens"])
    }
  end

  defp export_grams(nil), do: nil

  defp export_grams(project) do
    path = Project.path(project, "export/latest.json")

    with {:ok, raw} <- File.read(path),
         {:ok, %{"total_grams" => g}} when is_number(g) <- Jason.decode(raw) do
      Float.round(g * 1.0, 1)
    else
      _ -> nil
    end
  end

  defdelegate main_state(round, parent), to: Outcome

  @doc "Why no proposal of the round can be taken now, or nil. See `Outcome.closed/2`."
  defdelegate take_closed(round, repick \\ false), to: Outcome, as: :closed

  @doc "Ends `text` with one period. See `Outcome.with_period/1`."
  defdelegate with_period(text), to: Outcome

  def picking?(nil), do: false
  def picking?(round), do: Map.get(round, :pick_state) == "picking"

  def picked?(round),
    do:
      Map.get(round, :pick_state) == "picked" ||
        (is_nil(Map.get(round, :pick_state)) && round.picked_at != nil)

  def recorded?(round), do: not is_nil(round.picked_at)

  def pick_failed?(round), do: Map.get(round, :pick_state) == "failed"

  def pick_signature(round),
    do: {Map.get(round, :pick_state), round.picked_at, Map.get(round, :before_revision)}

  def before_revision(round), do: Map.get(round, :before_revision)

  def take_preview(round, proposal, parent \\ nil) do
    alias Clay.Workpad.Drafts
    alias Clay.Workpad.Drafts.Copy

    baseline = round.baseline["objects"] || %{}

    collision =
      if parent do
        main = main_state(round, parent)
        main.collisions |> Map.get(proposal.id, []) |> Outcome.collision(main.names)
      end

    with {:ok, hashes} <- Copy.project_hashes(proposal.project) do
      ids = Enum.sort(Enum.uniq(Map.keys(baseline) ++ Map.keys(hashes)))
      changed = Enum.filter(ids, &(baseline[&1] != hashes[&1]))
      present = Enum.filter(changed, &Map.has_key?(hashes, &1))

      plan =
        if present == [],
          do: {:ok, %{files: %{}}},
          else: Copy.plan(proposal.project, present, owned: true)

      with {:ok, plan} <- plan do
        objects = Map.new(Scene.load(proposal.project).objects, &{&1.id, &1})

        {:ok,
         %{
           fingerprints: hashes,
           collision: collision,
           parts:
             Enum.map(changed, fn id ->
               %{
                 id: id,
                 name: if(objects[id], do: objects[id].name || id, else: id),
                 action:
                   cond do
                     !Map.has_key?(hashes, id) -> "Remove"
                     !Map.has_key?(baseline, id) -> "Add"
                     true -> "Change"
                   end
               }
             end),
           files:
             plan.files
             |> Map.keys()
             |> Enum.map(&Path.relative_to(&1, proposal.project.dir))
             |> Enum.reject(&(&1 == ".clay/clay.scad"))
             |> Enum.sort(),
           drafts:
             Enum.uniq(
               Enum.map(Drafts.uncopied(proposal.project, nil), & &1["name"]) ++
                 (proposal.metrics["uncopied"] || [])
             )
         }}
      end
    end
  end

  def mixed?(round), do: round && round.pick_data["kind"] in ~w(mixed partial)

  def verdict(round) do
    if mixed?(round) do
      String.capitalize(round.pick_data["kind"]) <> " Take · no winner · agent unchanged"
    else
      "You picked " <> label(winner(round))
    end
  end

  @doc """
  A source of per-part Take by the name the stage and the cards give it: Main,
  or a contender's label. A contender whose label another one shares also
  gets its letter in the round (`Round.letter/1`), as the only way to tell
  them apart.
  """
  def source_label(_round, :main), do: "Main"
  def source_label(_round, "main"), do: "Main"

  def source_label(round, id) do
    case Enum.find_index(round.proposals, &(&1.id == id)) do
      nil ->
        "Unavailable source"

      index ->
        label = label(Enum.at(round.proposals, index))

        if Enum.count(round.proposals, &(label(&1) == label)) > 1,
          do: Round.letter(index) <> " · " <> label,
          else: label
    end
  end

  @doc """
  Each changed part a contender offers to per-part Take. A part goes by its
  name in `parent`, Main, as the card and the plan name it (`Outcome.part_name/2`).
  """
  def mixed_options(round, parent) do
    main = Scene.load(parent)

    for card <- cards(round),
        pickable?(card),
        {:ok, preview} <- [take_preview(round, card.proposal)],
        scene = Scene.load(card.proposal.project),
        part <- preview.parts do
      %{
        id: part.id,
        name: Outcome.part_name(part.id, [main, scene]),
        action: part.action,
        contender: card.proposal.id
      }
    end
  end

  def mixed_sources(round, parent),
    do: Enum.group_by(mixed_options(round, parent), & &1.id) |> Enum.sort()

  @doc """
  Why the per-part tray cannot take its choices, or nil. A part Main also
  changed stays closed until the person confirms Replace Main's version for it.
  """
  def mixed_refusal(round, pick, parent) do
    options = mixed_options(round, parent)

    Enum.find_value(pick.choices, fn {id, source} ->
      case Enum.find(options, &(&1.id == id and &1.contender == source)) do
        nil ->
          "Choose an available changed part and source."

        option ->
          if locked?(pick, option),
            do: Outcome.collision([option.name]) <> ". Choose Replace Main's version to take it."
      end
    end)
  end

  @doc """
  Drops each chosen source Main has locked since: a part Main changed that the
  person has not chosen to replace. The tray can only draw such a choice
  disabled, and a browser leaves a disabled option out of the next change, so
  it would go back to the empty choice (`keep_main/2`) without a word. Returns
  the pick and the names of the parts it dropped.
  """
  def drop_locked(round, pick, parent) do
    case for({id, source} <- pick.choices, locked?(pick, %{id: id, contender: source}), do: id) do
      [] ->
        {pick, []}

      ids ->
        names = Map.new(mixed_options(round, parent), &{&1.id, &1.name})
        {%{pick | choices: Map.drop(pick.choices, ids)}, Enum.map(ids, &Map.get(names, &1, &1))}
    end
  end

  @doc """
  The per-part tray's empty choice, which takes no contender's version of a
  part. After a recorded pick, Take puts an omitted part back as Main was
  before the comparison. Without one, or once Undo took it back, the part
  keeps Main's version.
  """
  def keep_main(round, undone?) do
    if recorded?(round) and not undone?,
      do: "Use Main from before this comparison",
      else: "Keep Main"
  end

  @doc """
  Says that the choices for parts `names` went back to `empty`, the tray's
  empty choice (`keep_main/2`), after `drop_locked/3`. When a Preview was
  refused, the message follows that `refusal`, whatever it named.
  """
  def reverted(names, empty, refusal \\ nil)

  def reverted(names, empty, nil) do
    {choice, it} = choices(names)

    Outcome.collision([sentence(names)]) <>
      ", so your #{choice} went back to #{empty}. Choose Replace Main's version to take #{it}."
  end

  def reverted(names, empty, refusal) do
    {choice, _it} = choices(names)
    with_period(refusal) <> " Your #{choice} for #{sentence(names)} went back to #{empty}."
  end

  defp choices([_]), do: {"choice", "it"}
  defp choices(_names), do: {"choices", "them"}

  defp collides?(pick, option), do: option.id in Map.get(pick.collisions, option.contender, [])
  defp locked?(pick, option), do: collides?(pick, option) and option.id not in pick.replace

  # A source that changes the part goes by its name alone. One that adds or
  # removes the part says so.
  defp source_option(round, pick, option) do
    label =
      case option.action do
        "Change" -> source_label(round, option.contender)
        "Add" -> source_label(round, option.contender) <> " · Adds it"
        "Remove" -> source_label(round, option.contender) <> " · Removes it"
      end

    cond do
      locked?(pick, option) ->
        [key: label <> " · Collides with Main", value: option.contender, disabled: true]

      collides?(pick, option) ->
        [key: label <> " · Replaces Main's version", value: option.contender]

      true ->
        [key: label, value: option.contender]
    end
  end

  defp collision_note(pick, [first | _] = options) do
    cond do
      Enum.any?(options, &locked?(pick, &1)) ->
        "Collides with Main: " <> Outcome.collision([first.name]) <> "."

      Enum.any?(options, &collides?(pick, &1)) ->
        Outcome.collision([first.name]) <>
          ". Taking a contender's version replaces it, and Undo brings it back."

      true ->
        nil
    end
  end

  defp replace_parts(sources, pick) do
    chosen =
      for {id, options} <- sources,
          Enum.any?(options, &locked?(pick, &1)),
          do: {id, hd(options).name}

    brought =
      for {id, name} <- pick.refused,
          id not in pick.replace,
          not List.keymember?(chosen, id, 0),
          do: {id, name}

    chosen ++ brought
  end

  defp replace_title([name]), do: "Replace Main's version of #{name}?"
  defp replace_title(names), do: "Replace Main's version of #{length(names)} parts?"

  defp replace_message(names) do
    it = if match?([_], names), do: "it", else: "them"

    Outcome.collision([sentence(names)]) <>
      ". A contender's version can then replace Main's. Take saves your Main in History first, so Undo brings #{it} back."
  end

  defp sentence([name]), do: name

  defp sentence(names),
    do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  # Use the commit engine's exact composition, including omitted previous picks
  # and dropped joints. Keep its rendered preview outside Main's design inputs.
  def compose_preview(parent, round, plan, owner) do
    alias Clay.Proposals.MixedPick
    alias Clay.Workpad.Drafts.Copy

    directory = Project.path(parent, "out/mixed-" <> Ecto.UUID.generate())
    scratch = %{parent | id: nil, dir: directory}
    File.mkdir_p!(Project.clay_dir(scratch))

    result =
      try do
        with :ok <- MixedPick.revalidate(parent, round, plan),
             {:ok, prepared} <- MixedPick.prepare(parent, round, plan),
             :ok <- preview_files(scratch, prepared.report.files),
             :ok <- Scene.save(scratch, relocate_preview(prepared.scene, parent.dir, scratch.dir)),
             {:ok, rendered} <- Assembly.render(scratch, views: false, broadcast: false),
             {:ok, hashes} <- Copy.project_hashes(scratch),
             true <-
               hashes == prepared.advice["objects"] ||
                 {:error, "The composed preview changed. Preview the selection again."},
             :ok <- MixedPick.revalidate(parent, round, plan) do
          {:ok, cleanup} =
            Task.Supervisor.start_child(Clay.TaskSup, fn ->
              monitor = Process.monitor(owner)

              receive do
                :cleanup -> :ok
                {:DOWN, ^monitor, :process, ^owner, _} -> :ok
              end

              File.rm_rf(directory)
            end)

          {:ok,
           %{
             cleanup: cleanup,
             plan: plan,
             advice: prepared.advice,
             parts:
               Enum.map(Enum.sort(prepared.provenance), fn {id, part} ->
                 object = Scene.get(prepared.scene, id)

                 %{
                   id: id,
                   name: if(object, do: object.name || id, else: id),
                   contender: part["contender"],
                   hash: part["hash"],
                   deleted: part["deleted"] == true,
                   required: id in plan.required,
                   replaced: id in plan.replace
                 }
               end),
             files: Enum.sort(Map.keys(prepared.report.files)),
             notices: prepared.report.notices,
             manifest: preview_urls(rendered.manifest, parent, scratch),
             directory: directory
           }}
        else
          {:error, reason} when is_binary(reason) ->
            {:error, reason}

          {:error, _} ->
            {:error, "The composed preview could not render. Change the sources and try again."}
        end
      rescue
        _ -> {:error, "The composed preview could not render. Change the sources and try again."}
      end

    if match?({:error, _}, result), do: File.rm_rf(directory)
    result
  end

  defp preview_files(scratch, files) do
    Enum.each(files, fn {rel, bytes} ->
      {:ok, file} = Projects.safe_path(scratch, rel)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, bytes)
    end)

    :ok
  end

  defp relocate_preview(scene, from, to) do
    scene |> Scene.to_map() |> relocate_paths(from, to) |> Scene.from_map()
  end

  defp relocate_paths(value, from, to) when is_binary(value) do
    if String.starts_with?(value, from <> "/"),
      do: Path.join(to, Path.relative_to(value, from)),
      else: value
  end

  defp relocate_paths(value, from, to) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, relocate_paths(v, from, to)} end)

  defp relocate_paths(value, from, to) when is_list(value),
    do: Enum.map(value, &relocate_paths(&1, from, to))

  defp relocate_paths(value, _from, _to), do: value

  defp preview_urls(value, parent, scratch) when is_map(value) do
    Map.new(value, fn
      {"url", url} when is_binary(url) ->
        [_, rel] = Regex.run(~r{\A/(?:files|project-assets)/[^/]+/([^?]+)}, url)

        {"url",
         ChatComponents.file_url(
           parent,
           Path.join(Path.relative_to(scratch.dir, parent.dir), URI.decode(rel))
         )}

      {k, v} ->
        {k, preview_urls(v, parent, scratch)}
    end)
  end

  defp preview_urls(value, parent, scratch) when is_list(value),
    do: Enum.map(value, &preview_urls(&1, parent, scratch))

  defp preview_urls(value, _parent, _scratch), do: value

  def undo_action(round) do
    JS.push("area_pick", value: %{area: "main"})
    |> JS.push("undo", value: %{n: before_revision(round)})
  end

  def winner(round), do: Enum.find(round.proposals, &(&1.id == round.picked_proposal_id))
  def state(:queued), do: "Waiting for an agent slot"
  def state(:running), do: "Working on the proposal"
  def state(:done), do: "Ready"
  def state(:failed), do: "Could not finish"
  def state(:stopped), do: "Stopped"
  def tone(:done), do: "pass"
  def tone(:failed), do: "fail"
  def tone(:stopped), do: "warn"
  def tone(_), do: "neutral"
  def number(nil), do: "Not measured"

  def number(n) when is_integer(n) and abs(n) < 1000, do: Integer.to_string(n)

  def number(n) when is_number(n) do
    {scale, suffix} =
      cond do
        abs(n) >= 1_000_000_000 -> {1_000_000_000, "B"}
        abs(n) >= 1_000_000 -> {1_000_000, "M"}
        abs(n) >= 1000 -> {1000, "K"}
        true -> {1, ""}
      end

    (:erlang.float_to_binary(Float.round(n / scale, 1), decimals: 1)
     |> String.trim_trailing(".0")) <> suffix
  end

  def number(n), do: to_string(n)
  def tokens(nil), do: "Not measured"
  def tokens(n), do: "#{number(n)} tokens"
  def part_count(1), do: "1 part"
  def part_count(n), do: "#{number(n)} parts"

  def unknown_check(%{"items" => [%{"check" => "checks", "detail" => detail}]}), do: detail
  def unknown_check(_), do: nil

  def check_problems(%{"items" => items}) when is_list(items),
    do: Enum.reject(items, &(&1["pass"] == true))

  def check_problems(_), do: []
  def minutes(nil), do: "Not measured"
  def minutes(n), do: "#{number(n)} min"
  def cost(nil), do: "Not measured"
  def cost(n) when abs(n) >= 1000, do: "$" <> number(n)
  def cost(n), do: "$" <> :erlang.float_to_binary(n * 1.0, decimals: 2)

  defp result(card) do
    p = card.proposal
    reason = pick_reason(card)

    text =
      cond do
        reason -> reason
        p.state == :queued -> Outcome.setup_label(p.metrics["setup"], p.backend)
        true -> state(p.state)
      end

    %{
      text: text,
      tone: if(reason, do: "warn", else: tone(p.state)),
      reason: reason
    }
  end

  defp pick_reason(%{proposal: %{state: state}}) when state not in [:done, :stopped], do: nil
  defp pick_reason(card), do: Outcome.no_take_reason(card.proposal, card.parts)

  def elapsed(%{state: :running, metrics: %{"started_at" => started}}) when is_binary(started) do
    case DateTime.from_iso8601(started) do
      {:ok, at, _} -> minutes(max(DateTime.diff(DateTime.utc_now(), at), 0) / 60)
      _ -> "Not measured"
    end
  end

  def elapsed(proposal), do: minutes(proposal.metrics["minutes"])

  def billed?(metrics), do: metrics["payer"] in ~w(api_key clay extra_usage)

  attr :id, :string, required: true
  attr :metrics, :map, required: true
  attr :backend, :string, default: nil
  attr :active, :boolean, default: false
  attr :hide_past_reset, :boolean, default: false

  def usage(assigns) do
    metrics =
      assigns.metrics
      |> Map.put_new("backend", assigns.backend)
      |> Map.put_new("at", assigns.metrics["finished_at"])
      |> Map.put("estimated_cost_usd", assigns.metrics["cost_usd"])

    field = if billed?(metrics) && is_number(metrics["cost_usd"]), do: "cost_usd", else: "tokens"
    primary = if field == "cost_usd", do: cost(metrics[field]), else: tokens(metrics[field])

    primary =
      if metrics["payer"] == "extra_usage", do: "Claude extra usage: " <> primary, else: primary

    estimate = if is_number(metrics["cost_usd"]), do: Usage.estimate(metrics)
    equivalent = Usage.api_equivalent(metrics)

    assigns =
      assign(assigns,
        primary: primary <> partial_usage(metrics, field, assigns.active),
        plan: Usage.plan_line(metrics, hide_past_reset: assigns.hide_past_reset),
        equivalent:
          equivalent && equivalent <> partial_usage(metrics, "cost_usd", assigns.active),
        estimate: estimate
      )

    ~H"""
    <div id={@id} class="text-footnote whitespace-normal">
      <p id={@id <> "-primary"}>{@primary}</p>
      <p :if={@plan || @equivalent} class="text-label-2">
        <span :if={@plan} id={@id <> "-plan"}>{@plan}</span>
        <span :if={@equivalent} id={@id <> "-equivalent"}>{@equivalent}</span>
      </p>
      <details
        :if={@estimate}
        id={@id <> "-estimate"}
        class="kc-usage-estimate"
        phx-mounted={JS.ignore_attributes(["open"])}
      >
        <summary>
          {elem(@estimate, 0)}
          <.glyph name="hero-chevron-down-micro" class="kc-chev size-3.5" />
        </summary>
        <p>{elem(@estimate, 1)}</p>
      </details>
    </div>
    """
  end

  defp partial_usage(metrics, field, active?) do
    if is_number(metrics[field]) && metrics["partial_#{field}"],
      do: if(active?, do: " recorded so far", else: " recorded; other usage not measured"),
      else: ""
  end

  attr :id, :string, required: true
  attr :round, :any, required: true
  attr :hide_past_reset, :boolean, default: false

  # A provider's line sums its proposals (agents.proposals.screens.usage), and
  # each card keeps its own. Two on one backend are two agents, so the line
  # says how many it sums (Metrics.usage/2 counts them) rather than read as one.
  def round_usage(assigns) do
    assigns =
      assign(
        assigns,
        :usage,
        Metrics.usage(Enum.map(assigns.round.proposals, &{&1.backend, &1.metrics}), :sum)
      )

    ~H"""
    <div id={@id} class="grid gap-2">
      <.provenance :if={mixed?(@round)} round={@round} id={@id <> "-sources"} />
      <div :for={{metrics, n} <- Enum.with_index(@usage)}>
        <p id={@id <> "-#{n}-name"} class="text-footnote text-label-2">{usage_name(metrics)}</p>
        <.usage
          id={@id <> "-#{n}"}
          metrics={metrics}
          active={active?(@round)}
          hide_past_reset={@hide_past_reset}
        />
      </div>
    </div>
    """
  end

  defp usage_name(%{"backend" => backend, "agents" => agents}) when agents > 1,
    do: "#{String.capitalize(backend)} · #{agents} agents"

  defp usage_name(%{"backend" => backend}), do: String.capitalize(backend)

  def models(option, project),
    do: [
      {Catalog.default_label(project, option.backend), ""}
      | Enum.map(option.models, &{&1.label, &1.id})
    ]

  def efforts(option, entry) do
    case Enum.find(option.models, &(&1.id == entry.model)) do
      nil -> []
      model -> model.efforts
    end
  end

  def effort_options(option, entry, project) do
    settings = Map.put(project.agent_settings, option.backend, %{"model" => entry.model})

    defaults =
      Catalog.effective_choice(
        %{project | agent_settings: settings},
        option.backend,
        project.agent_sessions[option.backend]
      )

    label =
      if defaults.effort,
        do: "Default (#{Phoenix.Naming.humanize(defaults.effort)})",
        else: "Default"

    [{label, ""} | Enum.map(efforts(option, entry), &{Phoenix.Naming.humanize(&1), &1})]
  end

  def normalize(entries, options) when is_map(entries) do
    for {key, raw} <- Enum.sort_by(entries, fn {key, _} -> key end),
        is_binary(key),
        is_map(raw),
        option = Enum.find(options, &(&1.backend == raw["backend"] && &1.ready?)) do
      model = Enum.find(option.models, &(&1.id == raw["model"]))
      effort = raw["effort"]

      %{
        backend: option.backend,
        model: model && model.id,
        effort: if(model && effort in model.efforts, do: effort)
      }
    end
  end

  def normalize(_, _), do: []

  # A cloned manifest can still name the original project. Every file goes through
  # the proposal's authenticated route, including paint, marks and collision meshes.
  def manifest(project), do: map_urls(Assembly.manifest(project) || %{"objects" => []}, project)

  @doc "What a contender's tile draws: its Main under its working draft."
  def contender_manifest(project) do
    {_source, main, draft} = contender_feeds(project)
    overlay(main, draft)
  end

  # Drafts.working/1 picks the draft, the one a contender's ended turn copies
  # into its Main. A draft whose scene doesn't read shows Main, as its failed
  # render cue does on the stage.
  defp contender_feeds(project) do
    main = manifest(project)

    case Drafts.working(project) do
      {%{"id" => id}, draft} -> {"draft:" <> id, main, main_colors(draft, main)}
      nil -> {"main", main, nil}
    end
  end

  # A draft part whose colour Clay picked, as it does for an agent that writes
  # a part without one, takes its Main colour, as a Take lands it
  # (Drafts.Copy keeps the destination's colour for such a part). Every tile
  # then draws the same part in the same colour.
  defp main_colors(draft, main) do
    colors = for o <- main["objects"] || [], o["color"], into: %{}, do: {o["id"], o["color"]}

    Map.update(draft, "objects", [], fn objects ->
      for o <- objects do
        if Map.has_key?(colors, o["id"]) and Scene.Object.default_color?(o["role"], o["color"]),
          do: Map.put(o, "color", colors[o["id"]]),
          else: o
      end
    end)
  end

  # `checks` is the payload's own read in multicam/5. `discarded` only makes a
  # discard build the payload again: the payload reads every discard from disk.
  @stage_metrics ~w(checks discarded) ++ Outcome.metrics()

  @doc """
  The round as `multicam/5` reads it: each proposal's metrics cut to the ones
  the payload and `Outcome.of/2` use. A usage or tool tick changes other
  metrics, so it leaves this equal and the stage payload is not rebuilt.
  `discarded` is the last draft the contender discarded, so a discard rebuilds it.
  """
  def stage_round(nil), do: nil

  def stage_round(round) do
    proposals = Enum.map(round.proposals, &%{&1 | metrics: Map.take(&1.metrics, @stage_metrics)})
    %{round | proposals: proposals}
  end

  @doc """
  The stage's payload for a round, given as `stage_round/1` makes it.
  `outcomes` is `outcomes/2` of the round's cards; a proposal without one gets
  the outcome its measured metrics give. Only a card holds the open question,
  so that outcome never reads Needs your answer.

  The parent has already authorized these forks. Draft URLs stay on each fork's
  file route, and a tile keeps its identity when its working draft changes.
  `ClayWeb.Project.Stage` lists when the page builds it again and what the
  browser holds after each event.

  The recorded pick's tile says it was the pick, unless the person undid it
  (`undone`) or another pick is under way.
  """
  def multicam(round, outcomes, main_moved? \\ false, repick \\ false, undone \\ false) do
    closed = take_closed(round, repick)

    picked =
      if round.picked_at && !repick && !undone && !picking?(round),
        do: round.picked_proposal_id

    %{
      id: round.id,
      main_label:
        if(main_moved?,
          do: "Main now, changed since this comparison started",
          else: "Main · reference"
        ),
      # A contender keeps its letter among all the round's proposals, also
      # when one before it has no project left to show.
      contenders:
        for {p, index} <- Enum.with_index(round.proposals), p.project do
          outcome = Map.get(outcomes, p.id) || Outcome.of(p)
          discarded = Drafts.discarded(p.project)
          {source, main, draft_manifest} = contender_feeds(p.project)

          %{
            id: "contender:" <> p.project_id,
            project_id: p.project_id,
            proposal_id: p.id,
            label: label(p),
            letter: Round.letter(index),
            state: p.state,
            # A standing pick ends the race: no tile leads, and the pick's says Picked.
            score: if(is_nil(picked), do: p.metrics["checks"]["pass"]),
            outcome: tile_outcome(outcome, closed, p.id == picked, Outcome.setup?(p)),
            stats: tile_stats(p),
            source: source,
            # Every draft this contender discarded. Read from disk, so a refresh or
            # a reconnect keeps it, and cues for these drafts never draw again.
            discarded: discarded,
            feeds: Map.put(%{"main" => main}, source, draft_manifest || main),
            manifest: overlay(main, draft_manifest)
          }
        end
    }
  end

  @doc """
  Stage payload shown while Clay is still saving Main and copying contender
  folders before the round is persisted. Tiles render from Main's manifest and
  show Clay's current setup step.
  """
  def multicam_setup(%{id: id, step: step, lineup: lineup, manifest: main}) do
    %{
      id: id,
      main_label: "Main · reference",
      contenders:
        for {choice, index} <- Enum.with_index(lineup) do
          %{
            id: "contender:setup-#{index}",
            project_id: nil,
            proposal_id: nil,
            label: label(choice),
            letter: Round.letter(index),
            state: :queued,
            score: nil,
            outcome: %{
              label: Outcome.setup_label(step, choice.backend),
              reason: "Take opens when it finishes",
              take: false,
              tone: "neutral",
              setup: true
            },
            source: "main",
            discarded: [],
            feeds: %{"main" => main},
            manifest: main
          }
        end
    }
  end

  # A closed Take gives every tile the round's reason, except the tile of a pick
  # that still stands (multicam/5), which says it was the pick.
  defp tile_outcome(outcome, nil, _picked?, setup?) do
    base = %{
      label: outcome.label,
      reason: outcome.reason,
      take: outcome.take?,
      tone: outcome.tone
    }

    if setup?, do: Map.put(base, :setup, true), else: base
  end

  defp tile_outcome(_outcome, _closed, true, _setup?),
    do: %{label: "Picked", reason: "You picked this one", take: false, tone: "pass"}

  defp tile_outcome(outcome, closed, false, _setup?),
    do: %{label: outcome.label, reason: closed, take: false, tone: "neutral"}

  @scene_tools ~w(update_object remove_object copy_objects pin)

  def cue_manifests(project, cues) do
    feeds =
      cues
      |> Enum.flat_map(&cue_manifest_feeds/1)
      |> Enum.uniq()

    main = if feeds == [], do: %{}, else: %{"main" => manifest(project)}

    Enum.reduce(feeds, main, fn
      "draft:" <> id = feed, feeds ->
        case Drafts.viewer_manifest(project, id) do
          %{} = draft -> Map.put(feeds, feed, main_colors(draft, feeds["main"]))
          _ -> feeds
        end

      _, feeds ->
        feeds
    end)
  end

  defp cue_manifest_feeds(%{kind: kind, feed_id: feed})
       when kind in [:part_completed, :part_failed, :render_completed, :render_failed],
       do: [feed]

  defp cue_manifest_feeds(%{kind: :copy, feed_id: feed, result: result}) do
    from = if is_map(result), do: result[:from] || result["from"]

    if is_binary(from) and from not in ["", "main", "null"],
      do: [feed, "draft:" <> from],
      else: [feed]
  end

  defp cue_manifest_feeds(%{kind: :tool_completed, feed_id: feed, result: result})
       when is_map(result) do
    tool = result[:tool] || result["tool"]
    if tool in @scene_tools, do: [feed], else: []
  end

  defp cue_manifest_feeds(_cue), do: []

  defp overlay(main, nil), do: main

  defp overlay(main, draft) do
    changed = MapSet.new(draft["objects"] || [], & &1["id"])
    context = Enum.reject(main["objects"] || [], &MapSet.member?(changed, &1["id"]))
    Map.put(draft, "objects", context ++ (draft["objects"] || []))
  end

  defp map_urls(value, project) when is_map(value) do
    Map.new(value, fn
      {"url", url} when is_binary(url) -> {"url", file_url(project, url)}
      {key, child} -> {key, map_urls(child, project)}
    end)
  end

  defp map_urls(value, project) when is_list(value), do: Enum.map(value, &map_urls(&1, project))
  defp map_urls(value, _project), do: value

  defp file_url(project, url) do
    case Regex.run(~r{\A/(?:files|project-assets)/[^/]+/([^?]+)(?:\?.*)?\z}, url) do
      [_, rel] -> ChatComponents.file_url(project, URI.decode(rel))
      _ -> nil
    end
  end

  attr :entry, :map, required: true

  def row(assigns) do
    round = assigns.entry["comparison"]

    agents =
      for p <- (round && round.proposals) || [],
          do: {p, result(%{proposal: p, parts: p.metrics["parts"] || 0})}

    assigns =
      assign(assigns, round: round, agents: agents, undone: assigns.entry["pick_undone"] == true)

    ~H"""
    <.card id={"round-#{@entry["round_id"]}"} title="Compare" class="compare-row">
      <p class="compare-request">{(@round && @round.request) || "Saved comparison"}</p>
      <%!-- The neutral tone's clock reads as pending; the round is over. --%>
      <.status_text :if={@round && ended?(@round)} id={"round-ended-#{@round.id}"} glyph="check">
        Ended
      </.status_text>
      <.provenance :if={mixed?(@round)} round={@round} id={"round-sources-#{@round.id}"} />
      <p :if={@round && recorded?(@round)} id={"round-verdict-#{@round.id}"} class="text-footnote">
        <%= if @undone do %>
          Pick undone. Earlier choice: {verdict(@round)}
        <% else %>
          {verdict(@round)}
        <% end %>
        <.button
          :if={!@undone && is_integer(before_revision(@round))}
          id={"round-undo-#{@round.id}"}
          size="sm"
          variant="plain"
          phx-click={undo_action(@round)}
        >
          Undo
        </.button>
      </p>
      <.status_text :if={@round && picking?(@round)} id={"round-picking-#{@round.id}"}>
        Picking…
      </.status_text>
      <.notice :if={@round && pick_failed?(@round)} id={"round-pick-error-#{@round.id}"} tone="fail">
        {Map.get(@round, :pick_error)}
      </.notice>
      <div :if={@round} class="compare-agents" aria-live="polite">
        <span
          :for={{p, status} <- @agents}
          class="inline-flex items-center gap-1 text-footnote"
          title={label(p)}
        >
          <span class="compare-avatar" aria-hidden="true">
            {String.first(p.backend) |> String.upcase()}
          </span>
          <.status_text id={"round-agent-#{p.id}"} tone={status.tone}>
            {label(p)} · {status.text}
          </.status_text>
        </span>
      </div>
      <:action>
        <.button
          id={"round-open-#{@entry["round_id"]}"}
          size="sm"
          variant="tinted"
          phx-click="compare_open"
          phx-value-id={@entry["round_id"]}
        >
          Open
        </.button>
      </:action>
      <:action :if={@round && repickable?(@round)}>
        <.button
          id={"round-repick-#{@round.id}"}
          size="sm"
          variant="tinted"
          phx-click="compare_repick"
          phx-value-id={@round.id}
        >
          Pick a different one
        </.button>
      </:action>
    </.card>
    """
  end

  attr :form, :any, required: true
  attr :options, :list, required: true
  attr :lineup, :list, required: true
  attr :upload, :any, required: true
  attr :images, :list, required: true
  attr :files, :list, default: []
  attr :project, :map, required: true
  attr :error, :any, default: nil
  attr :starting, :boolean, default: false
  attr :turn_running, :boolean, default: false

  def request_sheet(assigns) do
    assigns = assign(assigns, ready: Enum.count(assigns.options, & &1.ready?))

    ~H"""
    <.sheet
      id="compare-sheet"
      title="Compare"
      show={@form != nil}
      on_close={JS.push("compare_close")}
      detents={[:large]}
    >
      <.form
        :if={@form}
        for={@form}
        id="compare-form"
        phx-change="compare_change"
        phx-submit="compare_start"
        phx-drop-target={@upload.ref}
        class="compare-form"
      >
        <fieldset disabled={@starting} class="contents">
          <.field label="What should they make?" for="compare-request">
            <textarea id="compare-request" name="request" rows="3" class="compare-textarea" required>{Phoenix.HTML.Form.input_value(@form, :request)}</textarea>
          </.field>
          <label
            id="compare-upload-drop"
            for={@upload.ref}
            class="drop-tile"
            phx-drop-target={@upload.ref}
          >
            <span class="drop-tile-glyph"><.glyph name="hero-paper-clip" class="size-6" /></span>
            <span class="text-subhead font-semibold">Attach photos or project files</span>
            <span class="text-footnote text-label-2">
              Drop or pick multiple files (photos, STL, 3MF, STEP, SCAD, references).
            </span>
          </label>
          <div :if={@images != [] or @files != []} id="compare-photos" class="compare-agents">
            <.chip
              :for={path <- @images}
              variant="attachment"
              image={ChatComponents.image_url(@project, path)}
              on_remove={JS.push("compare_image_remove", value: %{path: path})}
              remove_label="Remove photo"
            >
              Photo
            </.chip>
            <.chip
              :for={path <- @files}
              variant="attachment"
              icon="hero-document-mini"
              on_remove={JS.push("compare_file_remove", value: %{path: path})}
              remove_label={"Remove #{Path.basename(path)}"}
            >
              {Path.basename(path)}
            </.chip>
          </div>
          <div :if={@upload.entries != []} id="compare-upload-photos" class="compare-agents">
            <div :for={entry <- @upload.entries} class="compare-upload">
              <.live_img_preview
                :if={String.starts_with?(entry.client_type, "image/") and entry.valid?}
                entry={entry}
                id={"compare-preview-#{entry.ref}"}
              />
              <.ring
                :if={entry.valid? and entry.progress < 100}
                value={entry.progress / 100}
                size="sm"
                label={"Uploading #{entry.client_name}"}
              />
              <span class="text-footnote">{entry.client_name}</span>
              <.icon_button
                icon="hero-x-mark-mini"
                label={"Remove #{entry.client_name}"}
                size="sm"
                tooltip={false}
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                phx-value-name="attach"
              />
            </div>
          </div>
          <.notice id="compare-private" tone="note">
            Each works alone on a private copy. Their changes reach your design only when you pick.
          </.notice>
          <.notice :if={@turn_running} id="compare-turn-running" tone="warn">
            {Proposals.turn_running_message(@project)}
          </.notice>
          <.notice :if={@ready < 2} id="compare-needs-providers" tone="warn">
            Compare needs two ready providers. Set up another agent to start.
          </.notice>
          <fieldset
            :for={{entry, index} <- Enum.with_index(@lineup)}
            id={"compare-entry-#{index}"}
            class="compare-lineup"
          >
            <legend class="text-headline">Agent {index + 1}</legend>
            <.picker
              id={"compare-backend-#{index}"}
              name={"lineup[#{index}][backend]"}
              label={"Agent #{index + 1}"}
              variant="filled"
              block
              value={entry.backend}
              options={for o <- @options, o.ready?, do: {o.label, o.backend}}
            />
            <%= for option <- @options, option.backend == entry.backend do %>
              <.picker
                id={"compare-model-#{index}"}
                name={"lineup[#{index}][model]"}
                label={"Model for agent #{index + 1}"}
                variant="filled"
                block
                value={entry.model || ""}
                options={models(option, @project)}
              />
              <.picker
                :if={efforts(option, entry) != []}
                id={"compare-effort-#{index}"}
                name={"lineup[#{index}][effort]"}
                label={"Effort for agent #{index + 1}"}
                variant="filled"
                block
                value={entry.effort || ""}
                options={effort_options(option, entry, @project)}
              />
            <% end %>
            <.button
              id={"compare-remove-#{index}"}
              size="sm"
              variant="plain"
              disabled={length(@lineup) <= 2}
              phx-click="compare_remove"
              phx-value-index={index}
            >
              Remove
            </.button>
          </fieldset>
          <.button
            id="compare-add"
            variant="tinted"
            disabled={length(@lineup) >= 4 || @ready == 0}
            phx-click="compare_add"
            icon="hero-plus-mini"
          >
            Add an agent
          </.button>
          <.notice
            :for={option <- @options}
            :if={!option.ready?}
            id={"compare-unavailable-#{option.backend}"}
            tone="warn"
            title={option.label}
          >
            {option.reason}
            <.link
              href={setup_url(option.backend)}
              target="_blank"
              rel="noopener"
              class="text-tint-text"
            >
              Set up {option.label}
            </.link>
          </.notice>
          <.notice :if={@error} id="compare-error" tone="fail">{@error}</.notice>
        </fieldset>
      </.form>
      <:footer :if={@form}>
        <.button
          id="compare-ask"
          type="submit"
          form="compare-form"
          variant="filled"
          class="w-full"
          disabled={@starting || @turn_running || @ready < 2 || length(@lineup) < 2}
          phx-disable-with="Starting…"
        >
          {if @starting, do: "Starting…", else: "Ask #{length(@lineup)} agents"}
        </.button>
      </:footer>
    </.sheet>
    """
  end

  def setup_url("antigravity"), do: "/settings/antigravity"
  def setup_url("claude"), do: "https://code.claude.com/docs/en/setup"
  def setup_url("codex"), do: "https://developers.openai.com/codex/cli"
  def setup_url(_), do: "/"

  attr :round, :map, required: true
  attr :cards, :list, required: true
  attr :main, :map, default: %{moved?: false, collisions: %{}}

  def live_round_card(assigns) do
    leader_id =
      if is_nil(assigns.round.picked_at) do
        assigns.cards
        |> Enum.filter(&is_number(get_in(&1.proposal.metrics, ["checks", "pass"])))
        |> Enum.max_by(&get_in(&1.proposal.metrics, ["checks", "pass"]), fn -> nil end)
        |> then(&(&1 && &1.proposal.id))
      end

    rows =
      for {card, index} <- Enum.with_index(assigns.cards) do
        p = card.proposal
        outcome = outcome(card, assigns.main)
        live = tile_live(card)

        {status, tone, live?} =
          cond do
            live && live["ended"] ->
              {live["ended"]["reason"] || live["ended"]["label"], live["ended"]["tone"], false}

            live ->
              {live["line"], "live", true}

            p.state == :failed && is_binary(p.failure) && p.failure != "" ->
              {p.failure, "fail", false}

            true ->
              text =
                if outcome.reason && outcome.reason != outcome.label,
                  do: outcome.label <> " · " <> outcome.reason,
                  else: outcome.label

              {text, outcome.tone, false}
          end

        %{
          id: p.id,
          letter: Round.letter(index),
          label: label(p),
          status: status,
          tone: tone,
          live?: live?,
          leader?: leader_id == p.id,
          since: if(p.state == :running, do: p.metrics["started_at"]),
          elapsed: compact_elapsed(p),
          cost: if(is_number(p.metrics["cost_usd"]), do: cost(p.metrics["cost_usd"]))
        }
      end

    assigns = assign(assigns, rows: rows, live?: active?(assigns.round))

    ~H"""
    <section id="comparison-live-card" class="mc-round-card" aria-label="Active comparison round">
      <header class="mc-round-head">
        <span class="mc-round-title">Round</span>
        <span class="mc-round-request">{@round.request}</span>
        <span :if={@live?} class="mc-live-pill"><i aria-hidden="true"></i>LIVE</span>
      </header>
      <ul class="mc-round-rows">
        <li
          :for={row <- @rows}
          id={"comparison-live-row-#{row.id}"}
          class="mc-round-row"
          data-leader={to_string(row.leader?)}
          data-tone={row.tone}
        >
          <span class="mc-round-letter" aria-hidden="true">{row.letter}</span>
          <div class="mc-round-main">
            <span class="mc-round-name">{row.label}</span>
            <span class="mc-round-status" data-tone={row.tone} title={row.status}>
              <i :if={row.live?} class="mc-round-dot" aria-hidden="true"></i>{row.status}
            </span>
          </div>
          <div class="mc-round-meta">
            <span
              :if={row.since}
              class="mc-clock"
              data-since={row.since}
            >
              {row.elapsed}
            </span>
            <span :if={!row.since && row.elapsed}>{row.elapsed}</span>
            <span :if={row.cost} class="mc-round-cost">{row.cost}</span>
          </div>
        </li>
      </ul>
    </section>
    """
  end

  defp compact_elapsed(%{state: :running, metrics: %{"started_at" => started}})
       when is_binary(started) do
    case DateTime.from_iso8601(started) do
      {:ok, at, _} -> format_clock(max(DateTime.diff(DateTime.utc_now(), at), 0))
      _ -> nil
    end
  end

  defp compact_elapsed(%{metrics: %{"minutes" => m}}) when is_number(m),
    do: format_clock(max(round(m * 60), 0))

  defp compact_elapsed(_proposal), do: nil

  defp format_clock(s) when s < 3600,
    do: "#{div(s, 60)}:#{s |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"

  defp format_clock(s), do: "#{div(s, 3600)} h #{rem(div(s, 60), 60)} min"

  attr :round, :map, required: true
  attr :cards, :list, required: true
  attr :repick, :boolean, default: false
  attr :eval_form, :any, default: nil
  attr :eval_error, :any, default: nil
  attr :eval_saved, :string, default: nil
  attr :undone, :boolean, default: false
  attr :main, :map, default: %{moved?: false, collisions: %{}}

  def board(assigns) do
    closed = take_closed(assigns.round, assigns.repick)
    takes = Enum.count(assigns.cards, &outcome(&1, assigns.main).take?)
    assigns = assign(assigns, closed: closed, takes: takes)

    ~H"""
    <section id="comparison-board" class="compare-board kc-panel" aria-label="Proposals">
      <%!-- No title: the Round details disclosure names this section, and a
           centred title left no room for End comparison in a narrow Talk sheet. --%>
      <.nav_bar>
        <:leading>
          <.button id="comparison-close" variant="plain" phx-click="compare_board_close">
            Close
          </.button>
        </:leading>
        <:trailing>
          <.button
            :for={{label, event} <- List.wrap(ender(@round))}
            id="comparison-end"
            variant="plain"
            phx-click={event}
          >
            {label}
          </.button>
        </:trailing>
      </.nav_bar>
      <div class="compare-board-scroll">
        <p class="compare-request">{@round.request}</p>
        <%!-- A count only while Take is open. A closed round says why, as the
             notices below it do. --%>
        <p id="comparison-progress" class="text-footnote text-label-2" aria-live="polite">
          <%= cond do %>
            <% is_nil(@closed) && ended?(@round) -> %>
              Ended. {number(@takes)} of {number(length(@round.proposals))} can still be picked
            <% is_nil(@closed) -> %>
              {number(@takes)} of {number(length(@round.proposals))} can be picked
            <% picking?(@round) && !@round.swept_at -> %>
              Picking…
            <% true -> %>
              Saved comparison
          <% end %>
        </p>
        <.round_usage id="comparison-total-usage" round={@round} />
        <.provenance :if={mixed?(@round)} round={@round} id="comparison-provenance" />
        <.button
          :if={is_nil(@closed)}
          id="comparison-parts"
          variant="tinted"
          phx-click="compare_pick"
          phx-value-mode="parts"
          phx-value-round={@round.id}
        >
          Choose sources by part
        </.button>
        <div :if={!Clay.Hosted.enabled?()} class="grid gap-3">
          <.button
            :if={!@eval_form}
            id="comparison-save-eval"
            variant="plain"
            size="sm"
            class="justify-self-start"
            phx-click="compare_eval_open"
          >
            Save as eval
          </.button>
          <.form
            :if={@eval_form}
            for={@eval_form}
            id="comparison-eval-form"
            phx-submit="compare_eval_save"
            class="grid gap-3"
          >
            <.field
              label="Eval name"
              for="comparison-eval-name"
              help="Use 1 to 80 lowercase letters, numbers or underscores."
            >
              <.text_field
                field={@eval_form[:name]}
                id="comparison-eval-name"
                label="Eval name"
                maxlength="80"
                pattern="[a-z0-9_]{1,80}"
                required
                phx-mounted={JS.focus()}
              />
            </.field>
            <.notice :if={@eval_error} id="comparison-eval-error" tone="fail">
              {@eval_error}
            </.notice>
            <div class="flex flex-wrap gap-2">
              <.button
                id="comparison-eval-save"
                type="submit"
                variant="filled"
                phx-disable-with="Saving…"
              >
                Save eval
              </.button>
              <.button
                id="comparison-eval-cancel"
                variant="plain"
                phx-click="compare_eval_close"
              >
                Cancel
              </.button>
            </div>
          </.form>
          <.notice :if={@eval_saved} id="comparison-eval-saved" tone="pass">
            Saved <span class="break-all">{@eval_saved}</span>. Ready to replay in the eval suite.
          </.notice>
        </div>
        <.notice
          :if={recorded?(@round) && !@repick && !picking?(@round)}
          id="comparison-read-only"
          tone="note"
        >
          <%= if @undone do %>
            Pick undone. Earlier choice: {verdict(@round)}. This is the saved comparison.
          <% else %>
            {verdict(@round)}. This is the saved comparison.
          <% end %>
          <:action :if={!@undone && is_integer(before_revision(@round))}>
            <.button id="comparison-undo" variant="plain" size="sm" phx-click={undo_action(@round)}>
              Undo
            </.button>
          </:action>
        </.notice>
        <.button
          :if={repickable?(@round) && !@repick}
          id="comparison-repick"
          variant="tinted"
          phx-click="compare_repick"
          phx-value-id={@round.id}
        >
          Pick a different one
        </.button>
        <.notice :if={@repick && winner(@round)} id="comparison-choosing-again" tone="note">
          {if @undone,
            do: "Your earlier choice stays recorded, but its pick was undone.",
            else: "Your previous pick stays recorded until you confirm another proposal."}
        </.notice>
        <%!-- The count above already reads Picking…. --%>
        <.notice :if={picking?(@round)} id="comparison-picking" tone="note">
          Your choice keeps going if you reload or close this page.
        </.notice>
        <.notice :if={pick_failed?(@round)} id="comparison-pick-failed" tone="fail">
          {with_period(Map.get(@round, :pick_error) || "The pick failed")}
          <%= if is_nil(@closed) && Enum.any?(@cards, &pickable?/1) do %>
            Choose a proposal below to try again.
          <% end %>
        </.notice>
        <.notice
          :if={
            !winner(@round) && @cards != [] &&
              Enum.all?(@cards, &(&1.proposal.state == :failed)) &&
              !Enum.any?(@cards, &pickable?/1)
          }
          id="comparison-failed"
          tone="fail"
        >
          No agent could finish. Your design is unchanged. Open a proposal for details, or try Compare again.
        </.notice>
        <div class="compare-cards">
          <.proposal_card
            :for={card <- @cards}
            card={card}
            main={@main}
            picked={@round.picked_proposal_id}
            read_only={@closed != nil}
          />
        </div>
      </div>
    </section>
    """
  end

  attr :card, :map, required: true
  attr :picked, :any, default: nil
  attr :read_only, :boolean, default: false
  attr :main, :map, default: %{moved?: false, collisions: %{}}

  defp proposal_card(assigns) do
    card = assigns.card
    outcome = outcome(card, assigns.main)
    collides? = Map.has_key?(assigns.main.collisions, card.proposal.id)

    assigns =
      assign(assigns,
        p: card.proposal,
        result: result(card),
        outcome: outcome,
        collides?: collides?,
        answers?:
          card.question != nil and card.proposal.project != nil and not assigns.read_only and
            is_nil(card.answering) and card.proposal.state in [:done, :stopped, :failed]
      )

    ~H"""
    <.card
      id={"proposal-#{@p.id}"}
      title={label(@p)}
      class="compare-card"
      data-state={@p.state}
      data-picked={to_string(@picked == @p.id)}
    >
      <:trailing>
        <.badge :if={@picked == @p.id} tone="tint">Picked</.badge>
      </:trailing>
      <div id={"proposal-status-#{@p.id}"} aria-live="polite">
        <%= cond do %>
          <% @p.state == :running && @card.turn != nil -> %>
            <Turn.line turn={@card.turn} project={@p.project} />
          <% @p.state == :running && @card.activity != nil -> %>
            <Turn.thinking
              id={"proposal-thinking-#{@p.id}"}
              since={@p.metrics["started_at"]}
              label={@card.narration || "Thinking"}
              live={@card.activity}
            />
          <% @card.question && @p.state in [:done, :stopped] -> %>
            <.status_text tone="warn">Asked a question</.status_text>
          <% @collides? && !@outcome.take? -> %>
            <.status_text tone="warn">{@outcome.label}</.status_text>
          <% true -> %>
            <.status_text tone={@result.tone}>{@p.failure || @result.text}</.status_text>
        <% end %>
      </div>
      <p :if={@card.render} id={"proposal-render-#{@p.id}"} class="text-footnote" aria-live="polite">
        <%= if @card.render.state == :waiting do %>
          Waiting for render, position {@card.render.position}
        <% else %>
          Rendering
        <% end %>
      </p>
      <p
        :if={@card.question && !@answers? && !@card.answering}
        id={"proposal-question-#{@p.id}"}
        class="text-footnote"
      >
        {@card.question["text"]}
      </p>
      <%!-- The options leave while the answer is on its way, so a refused answer
           draws them anew without the mark the tap left. --%>
      <p
        :if={@card.answering}
        id={"proposal-answering-#{@p.id}"}
        class="text-footnote text-label-2 break-words"
        aria-live="polite"
      >
        Sending your answer: {@card.answering}
      </p>
      <Question.open_question
        :if={@answers?}
        id={"proposal-question-#{@p.id}"}
        question={@card.question}
        project={@p.project}
        value={%{proposal: @p.id}}
      >
        <%!-- A question without options takes a typed answer on the same path.
             Enter sends, and the browser holds back an empty field. LiveView
             leaves only a focused input alone, so the field ignores redraws and
             keeps what was typed. It mounts again after each send, with the
             text of a refused answer. --%>
        <.form
          :if={Question.free_text?(@card.question)}
          for={%{}}
          id={"proposal-answer-#{@p.id}"}
          phx-submit="answer"
          class="compare-answer"
        >
          <input type="hidden" name="proposal" value={@p.id} />
          <.text_field
            id={"proposal-answer-text-#{@p.id}"}
            name="answer"
            value={@card.draft}
            label="Your answer"
            placeholder="Type your answer"
            autocomplete="off"
            enterkeyhint="send"
            required
            phx-update="ignore"
            class="compare-answer-field"
          />
          <.button id={"proposal-answer-send-#{@p.id}"} type="submit" variant="filled">
            Send
          </.button>
        </.form>
      </Question.open_question>
      <.thumbnail
        :if={@card.picture}
        src={@card.picture}
        alt={"Latest picture from #{label(@p)}"}
        aspect="16:10"
        class="my-2"
      />
      <p :if={!@card.picture} class="text-footnote text-label-2">No picture yet</p>
      <dl id={"proposal-metrics-#{@p.id}"} class="compare-metrics">
        <dt>Time</dt>
        <dd>{elapsed(@p)}</dd>
        <dt>
          {if billed?(@p.metrics) && is_number(@p.metrics["cost_usd"]), do: "Cost", else: "Usage"}
        </dt>
        <dd>
          <.usage id={"proposal-usage-#{@p.id}"} metrics={@p.metrics} backend={@p.backend} />
        </dd>
        <dt>Tool calls</dt>
        <dd id={"proposal-tools-#{@p.id}"}>{number(@p.metrics["tool_calls"])}</dd>
        <dt>Parts</dt>
        <dd>{number(@card.parts)}</dd>
      </dl>
      <div id={"proposal-checks-#{@p.id}"} class="compare-checks">
        <%= cond do %>
          <% unknown_check(@p.metrics["checks"]) -> %>
            <.status_text tone="warn">{unknown_check(@p.metrics["checks"])}</.status_text>
          <% is_map(@p.metrics["checks"]) -> %>
            <.status_text
              :for={{key, title} <- [{"pass", "Pass"}, {"warn", "Warn"}, {"fail", "Fail"}]}
              tone={key}
            >
              {title} {number(@p.metrics["checks"][key])}
            </.status_text>
          <% true -> %>
            <.status_text>Print checks not measured</.status_text>
        <% end %>
      </div>
      <.disclosure
        :if={check_problems(@p.metrics["checks"]) != [] && !unknown_check(@p.metrics["checks"])}
        id={"proposal-check-details-#{@p.id}"}
        title="Print check details"
      >
        <p :for={item <- check_problems(@p.metrics["checks"])} class="text-footnote">
          {Phoenix.Naming.humanize(item["check"] || "Check")}: {item["detail"]}
        </p>
      </.disclosure>
      <p :if={@p.metrics["summary"]} id={"proposal-summary-#{@p.id}"} class="compare-summary">
        {@p.metrics["summary"]}
      </p>
      <p
        :if={@card.question && @result.reason}
        id={"proposal-pick-reason-#{@p.id}"}
        class="text-footnote text-label-2"
      >
        {@result.reason}
      </p>
      <p
        :if={!@read_only && @p.state in [:done, :stopped, :failed] && (@collides? || @outcome.take?)}
        id={"proposal-outcome-#{@p.id}"}
        class="text-footnote text-label-2"
      >
        {@outcome.reason}
      </p>
      <:action>
        <.button
          :if={@p.project}
          id={"proposal-open-#{@p.id}"}
          navigate={~p"/p/#{@p.project_id}"}
          size="sm"
          variant="plain"
        >
          Open
        </.button>
      </:action>
      <:action>
        <.button
          :if={!@read_only}
          id={"proposal-pick-#{@p.id}"}
          size="sm"
          variant="tinted"
          disabled={!@outcome.take?}
          phx-click="compare_pick"
          phx-value-id={@p.id}
        >
          Pick this one
        </.button>
      </:action>
    </.card>
    """
  end

  attr :pick, :any, required: true
  attr :round, :any, required: true
  attr :busy, :boolean, default: false
  attr :error, :any, default: nil
  attr :undone, :boolean, default: false
  attr :parent, :any, required: true, doc: "Main: the project the round compares against"
  attr :origin, :any, default: nil, doc: "The proposal page's round, from `origin/3`"

  def pick_sheet(assigns) do
    assigns =
      assign(assigns, :parts_open, assigns.pick != nil && Map.get(assigns.pick, :mode) == :parts)

    ~H"""
    <.sheet
      id="comparison-pick-sheet"
      title="Take tray"
      show={@parts_open}
      on_close={JS.push("compare_pick_close")}
      detents={[:medium, :large]}
      modal={false}
      placement={:panel}
    >
      <.notice :if={@busy} id="comparison-pick-working" tone="note">
        Picking… Your choice keeps going if you reload or close this page.
      </.notice>
      <.mixed_tray
        :if={@parts_open && @round}
        pick={@pick}
        round={@round}
        parent={@parent}
        busy={@busy}
        error={@error}
        undone={@undone}
      />
    </.sheet>
    """
  end

  attr :round, :any, required: true
  attr :id, :string, required: true

  def provenance(assigns) do
    ~H"""
    <details id={@id} class="mixed-provenance">
      <summary>{verdict(@round)} · Sources</summary>
      <.group>
        <.list_row
          :for={{id, part} <- Enum.sort(@round.pick_data["parts"] || %{})}
          title={id}
          subtitle={
            source_label(@round, part["contender"]) <>
              if(part["deleted"], do: " · Removed", else: "") <>
              if(id in (@round.pick_data["replaced"] || []), do: " · Replaced Main's version", else: "")
          }
          wrap_title
        />
      </.group>
      <p :for={notice <- @round.pick_data["notices"] || []}>{notice}</p>
    </details>
    """
  end

  attr :pick, :map, required: true
  attr :round, :any, required: true
  attr :parent, :any, required: true
  attr :busy, :boolean, default: false
  attr :error, :any, default: nil
  attr :undone, :boolean, default: false

  def mixed_tray(assigns) do
    sources = mixed_sources(assigns.round, assigns.parent)
    pick = assigns.pick

    assigns =
      assign(assigns,
        form: to_form(%{}),
        sources: sources,
        notes: Map.new(sources, fn {id, options} -> {id, collision_note(pick, options)} end),
        empty: keep_main(assigns.round, assigns.undone)
      )

    # The parts the Replace sheet names: Main changed them and they are still
    # closed, as a choice or as a part a refused Preview found the choices bring in.
    {locked, locked_names} = Enum.unzip(replace_parts(sources, pick))
    assigns = assign(assigns, locked: locked, locked_names: locked_names)

    ~H"""
    <section id="mixed-take-tray" class="mixed-tray" aria-label="Choose sources by part">
      <p class="text-footnote text-label-2">
        Pick a source for each changed part. Partial and mixed Take keep your agent and record no winner.
      </p>
      <p :if={recorded?(@round) && !@undone} class="text-footnote text-label-2">
        Omitted earlier choices return to Main from before this comparison.
      </p>
      <.form
        for={@form}
        id="mixed-sources-form"
        phx-change="compare_pick"
        phx-submit="compare_confirm"
      >
        <input type="hidden" name="mode" value="parts" />
        <input type="hidden" name="action" value="preview" />
        <.field :for={{id, options} <- @sources} label={hd(options).name} for={"mixed-source-#{id}"}>
          <.picker
            id={"mixed-source-#{id}"}
            name={"sources[#{id}]"}
            value={@pick.choices[id] || ""}
            label={"Source for #{hd(options).name}"}
            disabled={@busy || @pick.status == :committing}
            aria-describedby={@notes[id] && "mixed-collision-#{id}"}
            options={[{@empty, ""} | Enum.map(options, &source_option(@round, @pick, &1))]}
          />
          <p :if={@notes[id]} id={"mixed-collision-#{id}"} class="text-footnote text-label-2">
            {@notes[id]}
          </p>
        </.field>
        <.button
          :if={@locked != []}
          id="mixed-replace"
          variant="plain"
          size="sm"
          popovertarget="mixed-replace-sheet"
          disabled={@busy || @pick.status in [:loading, :committing]}
        >
          Replace Main's version
        </.button>
        <.notice :if={@pick.status == :loading} id="mixed-preview-loading" tone="note">
          Rendering the composition and checking fit…
        </.notice>
        <.notice :if={@error} id="mixed-take-error" tone="fail">{@error}</.notice>
        <.button
          id="mixed-preview"
          type="submit"
          variant="tinted"
          disabled={@busy || @pick.status in [:loading, :committing] || map_size(@pick.choices) == 0}
          phx-disable-with="Rendering…"
        >
          Preview selection in 3D
        </.button>
      </.form>
      <.action_sheet
        :if={@locked != []}
        id="mixed-replace-sheet"
        title={replace_title(@locked_names)}
        message={replace_message(@locked_names)}
        confirm_label="Replace Main's version"
        cancel_label="Keep Main's version"
        on_confirm={JS.push("compare_replace", value: %{parts: @locked})}
      />
      <section :if={@pick.preview} id="mixed-ready" aria-label="Composed preview">
        <p id="mixed-preview-summary">Composed preview. Main stays unchanged until Take.</p>
        <.group header="Selected sources and required additions">
          <.list_row
            :for={part <- @pick.preview.parts}
            id={"mixed-part-#{part.id}"}
            title={if(part.deleted, do: "Remove " <> part.name, else: part.name)}
            subtitle={source_label(@round, part.contender) <>
              if(part.required, do: " · Required addition", else: "") <>
              if(part.replaced, do: " · Replaces Main's version", else: "")}
            data-source={part.contender}
            data-hash={part.hash}
            wrap_title
          />
        </.group>
        <details id="mixed-inputs">
          <summary>Sources and dependencies</summary>
          <.group>
            <.list_row
              :for={file <- @pick.preview.files}
              title={file}
              wrap_title
            />
          </.group>
        </details>
        <p :for={notice <- @pick.preview.notices}>{notice}</p>
        <details id="mixed-advice" aria-label="Composed checks advice">
          <summary>
            Checks advise · {number(@pick.preview.advice["checks"]["pass"])} passed · {number(
              @pick.preview.advice["checks"]["fail"]
            )} failed
          </summary>
          <p>You can Take with warnings or unknown checks.</p>
          <p :for={kind <- ~w(pass warn fail unknown)}>
            {Phoenix.Naming.humanize(kind)}: {number(@pick.preview.advice["checks"][kind])}
          </p>
          <p :for={item <- @pick.preview.advice["checks"]["items"] || []}>{item["detail"]}</p>
        </details>
        <.form for={@form} id="mixed-confirm-form" phx-submit="compare_confirm">
          <input type="hidden" name="mode" value="parts" />
          <input type="hidden" name="action" value="take" />
          <input type="hidden" name="token" value={@pick.preview.plan.token} />
          <.field
            :if={@pick.preview.plan.required != []}
            label="Include the required additions above"
            for="mixed-required"
            layout="inline"
          >
            <.switch id="mixed-required" name="required" label="Include required additions" />
          </.field>
          <p>
            Take these sources into Main in one History revision. You can Undo or pick again. Any changed input requires a new preview.
          </p>
          <.button
            id="mixed-confirm"
            type="submit"
            variant="filled"
            disabled={@busy || @pick.status != :ready}
            phx-disable-with="Taking…"
          >
            {if @pick.status == :committing, do: "Taking…", else: "Take selected parts"}
          </.button>
        </.form>
      </section>
    </section>
    """
  end

  attr :origin, :any, required: true

  def banner(assigns) do
    ~H"""
    <div :if={@origin} id="proposal-banner" class="compare-banner">
      <p class="text-footnote">
        Proposal from <.link navigate={~p"/p/#{@origin.parent.id}"} class="text-tint-text">{@origin.parent.title}</.link>, {label(
          @origin.proposal
        )}
      </p>
      <.button
        :if={!recorded?(@origin.round) || picking?(@origin.round)}
        id="proposal-banner-pick"
        size="sm"
        variant="tinted"
        disabled={!@origin.pickable? || take_closed(@origin.round) != nil}
        phx-click="compare_origin_pick"
      >
        {if picking?(@origin.round), do: "Picking…", else: "Pick this one"}
      </.button>
      <p
        :if={@origin.collision}
        id="proposal-banner-collision"
        class="text-footnote"
      >
        {@origin.collision}. <.link
          navigate={~p"/p/#{@origin.parent.id}?round=#{@origin.round.id}"}
          class="text-tint-text"
        >{by_part_on_board()}</.link>.
      </p>
      <.button
        :if={recorded?(@origin.round) && !picking?(@origin.round)}
        id="proposal-banner-repick"
        size="sm"
        variant="tinted"
        navigate={~p"/p/#{@origin.parent.id}?round=#{@origin.round.id}"}
      >
        Review the pick
      </.button>
    </div>
    """
  end

  attr :open, :boolean, default: false
  attr :ready, :integer, required: true, doc: "how many proposals can still be taken"

  def end_sheet(assigns) do
    ~H"""
    <.sheet
      id="comparison-end-sheet"
      title="End comparison?"
      show={@open}
      on_close={JS.push("compare_end", value: %{step: "cancel"})}
      detents={[:fit]}
    >
      <%!-- No Done button: under this question it would read as yes. --%>
      <:header><.nav_bar title="End comparison?" title_id="comparison-end-sheet-title" /></:header>
      <%!-- Not gated on @open: the body stays through the exit, which would
           otherwise show the sheet's loading skeleton. --%>
      <div class="compare-form">
        <p id="comparison-end-ready">
          {if @ready == 1,
            do: "1 proposal can still be taken.",
            else: "#{@ready} proposals can still be taken."} Ending takes this comparison off the stage. It stays in chat, where you can still take a proposal, and Main stays as it is.
        </p>
        <.button
          id="comparison-end-confirm"
          variant="destructive"
          phx-click="compare_end"
          phx-value-step="confirm"
        >
          End comparison
        </.button>
        <.button
          id="comparison-end-keep"
          variant="plain"
          phx-click="compare_end"
          phx-value-step="cancel"
        >
          Keep comparing
        </.button>
      </div>
    </.sheet>
    """
  end
end
