defmodule Clay.Proposals.Outcome do
  @moduledoc """
  What a contender has and what the person can do with it.

  A proposal's state says how its turn ended. The outcome says what can be
  taken: a label, the reason and whether Take is open. The stage tile, the
  card and the Take tray all read it from here.
  """

  alias Clay.Scene
  alias Clay.Workpad.Drafts.Copy

  @no_main %{moved?: false, changed: [], collisions: %{}, names: %{}}
  @metrics ~w(parts changed uncopied setup)

  @type t :: %{label: String.t(), reason: String.t() | nil, take?: boolean, tone: String.t()}

  @doc """
  The outcome of one proposal.

  Options: `:parts` is the count of finished parts in the proposal's Main
  (default: its measured count), `:question?` whether it waits on the person's
  answer now, from `asked?/2` (default: false), `:collisions` the part ids from
  `main_state/2`, `:names` the names `main_state/2` gives them, and `:way_out`
  what the person can do about a collision (default: `by_part/0`).
  """
  @spec of(map, keyword) :: t
  def of(proposal, opts \\ []) do
    parts = Keyword.get(opts, :parts, measured_parts(proposal))
    collisions = Keyword.get(opts, :collisions, [])
    names = Keyword.get(opts, :names, %{})
    way_out = Keyword.get(opts, :way_out, by_part())
    takeable? = takeable?(proposal, parts)
    asked? = Keyword.get(opts, :question?, false)

    cond do
      proposal.state == :queued ->
        outcome(
          setup_label(proposal.metrics["setup"], Map.get(proposal, :backend)),
          "Take opens when it finishes",
          false,
          "neutral"
        )

      proposal.state == :running ->
        outcome("Working", "Take opens when it finishes", false, "neutral")

      asked? and takeable? and collisions == [] ->
        outcome(
          "Needs your answer",
          sentences(["It asked a question", ready(proposal)]),
          true,
          "warn"
        )

      asked? ->
        reason =
          collision(collisions, names) || no_take_reason(proposal, parts) || "Nothing to take"

        outcome("Needs your answer", sentences(["It asked a question", reason]), false, "warn")

      takeable? and collisions != [] ->
        outcome(
          "Collides with Main",
          sentences([collision(collisions, names), way_out]),
          false,
          "warn"
        )

      takeable? and proposal.state == :done ->
        outcome("Ready", ready(proposal), true, "pass")

      takeable? ->
        outcome(ended(proposal), ready(proposal), true, "warn")

      true ->
        label =
          cond do
            proposal.state == :failed -> ended(proposal)
            uncopied(proposal) != [] -> "Only in a draft"
            true -> "Nothing to take"
          end

        tone = if proposal.state == :failed, do: "fail", else: "warn"
        reason = no_take_reason(proposal, parts) || "Nothing to take"
        outcome(label, failed_reason(proposal, reason), false, tone)
    end
  end

  @doc """
  The proposal metrics `of/2` reads. The stage keeps only these and its own when
  it cuts a round (`ClayWeb.Project.Compare.stage_round/1`), so a new read in
  `of/2` belongs in this list.
  """
  def metrics, do: @metrics

  @doc "Plain-language label for Clay's setup step before a proposal's turn begins."
  def setup_label(step, backend \\ nil)
  def setup_label(step, _backend) when step in [:saving, "saving"], do: "Saving Main"
  def setup_label(step, _backend) when step in [:copying, "copying"], do: "Copying the design"

  def setup_label(step, _backend) when step in [:preparing, "preparing"],
    do: "Preparing the design"

  def setup_label(step, backend) when step in [:starting, "starting"],
    do: "Starting #{backend_label(backend)}"

  def setup_label(_step, _backend), do: "Waiting for an agent slot"

  @doc "Whether the proposal is currently in one of Clay's own setup steps."
  def setup?(%{state: :queued, metrics: %{"setup" => step}}) when is_binary(step), do: true
  def setup?(_proposal), do: false

  defp backend_label("claude"), do: "Claude"
  defp backend_label("codex"), do: "Codex"
  defp backend_label("antigravity"), do: "Antigravity"
  defp backend_label(_), do: "the agent"

  @doc """
  Why no proposal of the round can be taken now, whatever its own outcome, or
  nil when Take is open. This is the one rule: the stage tile, the cards, the
  Compare events and `list_comparisons` all close Take on it. `repick` is true
  while the person chooses again after a recorded pick.
  """
  @spec closed(map, boolean) :: String.t() | nil
  def closed(round, repick \\ false) do
    cond do
      round.swept_at -> "This comparison is saved"
      Map.get(round, :pick_state) == "picking" -> "A pick is in progress"
      round.picked_at && !repick -> "Already picked. Pick a different one from the comparison."
      true -> nil
    end
  end

  @doc """
  Whether the proposal waits on the person's answer: its turn ended and
  `question`, the one its chat holds with no message of theirs after it, is
  set. Callers read the question from the chat when they build the outcome, so
  an answer counts before any turn records it. The `has_question` a turn
  measured never decides it: a turn measured before it meant "unanswered"
  recorded every question it asked.
  """
  def asked?(proposal, question),
    do: proposal.state in [:done, :stopped, :failed] and question != nil

  @doc """
  Whether the proposal ended with changes in its Main that a Take could copy.
  `parts` counts the finished parts in its Main (default: its measured count).
  The pick engine checks the files again.
  """
  def takeable?(proposal), do: takeable?(proposal, measured_parts(proposal))

  def takeable?(proposal, parts) do
    ended? = proposal.project != nil and proposal.state in [:done, :stopped, :failed]

    changed? =
      proposal.metrics["changed"] == true || match?([_ | _], proposal.metrics["changed"])

    draft_work? = Clay.Hosted.owner_mode?() and uncopied(proposal) != []

    ended? and ((parts > 0 and changed?) or draft_work?)
  end

  @doc "Why an ended proposal has nothing to take, or nil when it has."
  def no_take_reason(proposal, parts) do
    cond do
      takeable?(proposal, parts) -> nil
      uncopied(proposal) != [] -> "Only in a draft: " <> Enum.join(uncopied(proposal), ", ")
      proposal.metrics["changed"] in [false, []] -> "No change to your design"
      is_nil(proposal.metrics["changed"]) -> "Changes in Main not confirmed yet"
      parts == 0 -> "No finished parts in this proposal's Main yet"
      true -> nil
    end
  end

  @doc """
  Names the first colliding part and counts the rest, or nil for no collision.
  `names` maps a part id to the name the person knows it by (`part_name/2`).
  """
  def collision(ids, names \\ %{})
  def collision([], _names), do: nil
  def collision([id], names), do: Copy.changed_in_main(Map.get(names, id, id))

  def collision([id | rest], names),
    do: Copy.changed_in_main("#{Map.get(names, id, id)} and #{length(rest)} more")

  @doc "What the person can do about a collision with Main."
  def by_part, do: "Choose sources by part to replace Main's version"

  @doc "The same way out, told to an agent."
  def by_part_for_agent,
    do: "unless the person chooses sources by part and replaces Main's version"

  @doc """
  The name the person knows a part by: its name in the first of `scenes` that
  has one, or else its id. Pass Main's scene first.
  """
  def part_name(id, scenes) do
    Enum.find_value(scenes, id, fn scene ->
      case Scene.get(scene, id) do
        %{name: name} when is_binary(name) and name != "" -> name
        _ -> nil
      end
    end)
  end

  @doc """
  Compares current Main with the round's baseline: whether Main moved, which
  parts changed, per proposal id the changed parts Main also changed, and the
  colliding parts' names (`part_name/2`). Only a round that `closed/1` leaves
  open is compared. A recorded pick moves Main itself, so a picked round
  reports no movement, also during a repick.
  """
  @spec main_state(map | nil, Clay.Project.t()) ::
          %{moved?: boolean, changed: [String.t()], collisions: map, names: map}
  def main_state(nil, _parent), do: @no_main

  def main_state(round, parent) do
    baseline = round.baseline["objects"]

    with true <- is_map(baseline) and is_nil(closed(round)),
         {:ok, current} when current != baseline <- Copy.project_hashes(parent) do
      collisions = collisions(round.proposals, baseline, current)

      changed =
        (Map.keys(current) ++ Map.keys(baseline))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.filter(&(current[&1] != baseline[&1]))

      %{
        moved?: true,
        changed: changed,
        collisions: collisions,
        names: names(parent, round.proposals, collisions)
      }
    else
      _ -> @no_main
    end
  end

  @doc """
  Per proposal id, the parts it changed from `baseline` that Main also changed
  to something else. Proposals without a collision are left out.
  """
  def collisions(proposals, baseline, current) do
    for p <- proposals,
        p.project,
        {:ok, proposed} <- [Copy.project_hashes(p.project)],
        ids = Copy.collisions(baseline, proposed, current),
        ids != [],
        into: %{},
        do: {p.id, ids}
  end

  defp names(_parent, _proposals, collisions) when map_size(collisions) == 0, do: %{}

  defp names(parent, proposals, collisions) do
    main = Scene.load(parent)

    for p <- proposals,
        ids = Map.get(collisions, p.id, []),
        ids != [],
        scene = Scene.load(p.project),
        id <- ids,
        into: %{},
        do: {id, part_name(id, [main, scene])}
  end

  defp measured_parts(proposal), do: proposal.metrics["parts"] || 0

  # A failed or stopped turn with an error leads with why it failed, as the agent or Clay said it.
  defp failed_reason(%{state: state, failure: failure}, reason)
       when state in [:failed, :stopped] and is_binary(failure) and failure != "",
       do: sentences([failure, reason])

  defp failed_reason(_proposal, reason), do: reason

  defp uncopied(proposal), do: proposal.metrics["uncopied"] || []

  defp ended(%{state: :stopped}), do: "Stopped"

  defp ended(proposal) do
    if is_binary(proposal.failure) and proposal.failure =~ ~r/ran out of time/i,
      do: "Ran out of time",
      else: "Could not finish"
  end

  defp ready(%{metrics: %{"changed" => [_]}}), do: "1 part is ready to take"

  defp ready(%{metrics: %{"changed" => [_ | _] = changed}}),
    do: "#{length(changed)} parts are ready to take"

  defp ready(%{metrics: %{"uncopied" => [_ | _] = drafts}}),
    do: "Draft ready to take: " <> Enum.join(drafts, ", ")

  defp ready(_proposal), do: "Its changes are ready to take"

  @doc "Ends `text` with one period, as a sentence that more text follows."
  def with_period(text), do: String.trim_trailing(text, ".") <> "."

  # A reason of two sentences ends each in a period. A one-fragment reason
  # ("1 part is ready to take") reads as a label and keeps none.
  defp sentences(parts), do: Enum.map_join(parts, " ", &with_period/1)

  defp outcome(label, reason, take?, tone),
    do: %{label: label, reason: reason, take?: take?, tone: tone}
end
