defmodule Clay.Agent.Handoff do
  @moduledoc """
  Structured conversation handoff across harness switches and stale-session
  recoveries.

  Tracks the last `chat_events` row seen by each `{backend, session}` via
  `turn_end` and `usage` entries in Postgres. When a turn launches on a
  different harness (fresh session) or returns to an earlier native session
  after another harness ran in between (delta handoff), or recovers from a
  stale session, `carry/4` builds a concise `<clay-handoff>` block within a
  strict token and time budget so zero conversation context is lost.

  Budget defaults: 10,000 tokens and 2,500 ms (configurable under
  `config :clay, Clay.Agent.Handoff, tokens: ..., budget_ms: ...`).
  """

  import Ecto.Query

  alias Clay.{History, Project, Repo, Scene}
  alias Clay.Chat.Event
  alias Clay.Workpad.Drafts

  @tokens 10_000
  @budget_ms 2_500
  @goal_share 5
  @max_events 400
  @handoff_span ~r/<clay-handoff>.*?(<\/clay-handoff>\n*|\z)/s
  @query_opts [log: false, telemetry_event: nil]

  @doc """
  Builds a `<clay-handoff>` block for a turn on `project` using `backend` and
  `session`, or returns `nil` when no handoff is needed (brand-new chat,
  same-harness continuation with no missed turns, or timeout/error).

  Options:
    * `:exclude_ids` – list of `event_id`s for the current turn's own user
      message(s) so they are not duplicated in the handoff
    * `:reason` – `:stale_session` when retrying after a dropped native session
    * `:sync` – when true, runs inline without spawning a linked task (useful in tests)
  """
  @spec carry(Project.t(), String.t(), String.t() | nil, keyword()) :: String.t() | nil
  def carry(%Project{} = project, backend, session, opts \\ []) when is_binary(backend) do
    budget = config(:budget_ms, @budget_ms)

    if Keyword.get(opts, :sync, false) do
      safely(fn -> build(project, backend, session, opts) end)
    else
      task = Task.async(fn -> safely(fn -> build(project, backend, session, opts) end) end)

      case Task.yield(task, budget) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> nil
      end
    end
  end

  @doc "The last `chat_events.id` observed by `{backend, session}`, or 0."
  @spec last_seen_event_id(Project.t(), String.t(), String.t() | nil) :: non_neg_integer()
  def last_seen_event_id(_project, _backend, nil), do: 0

  def last_seen_event_id(%Project{} = project, backend, session)
      when is_binary(backend) and is_binary(session) do
    reset_id = latest_reset_id(project)
    project_id = Project.key(project)

    Repo.one(
      from(e in Event,
        where:
          e.project_id == ^project_id and not e.draft and e.id > ^reset_id and
            ((fragment("?->>'kind' = 'turn_end'", e.entry) and
                fragment("?->>'backend' = ?", e.entry, ^backend) and
                fragment("?->>'session' = ?", e.entry, ^session)) or
               (fragment("?->>'kind' = 'status'", e.entry) and
                  fragment("?->'usage'->>'backend' = ?", e.entry, ^backend) and
                  fragment("?->'usage'->>'session' = ?", e.entry, ^session))),
        select: coalesce(max(e.id), 0)
      ),
      @query_opts
    ) || 0
  end

  @doc "Strips nested `<clay-handoff>` spans and trims whitespace."
  @spec clean(String.t()) :: String.t()
  def clean(text) when is_binary(text) do
    text
    |> String.replace(@handoff_span, "")
    |> String.replace(["<clay-handoff>", "</clay-handoff>"], "")
    |> String.trim()
  end

  def clean(_), do: ""

  @doc "Approximate token count (~4 chars per token)."
  @spec tokens(String.t()) :: non_neg_integer()
  def tokens(text) when is_binary(text), do: div(String.length(text) + 3, 4)
  def tokens(_), do: 0

  defp safely(fun) do
    fun.()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp build(project, backend, session, opts) do
    exclude = MapSet.new(Keyword.get(opts, :exclude_ids, []))
    reason = Keyword.get(opts, :reason)
    reset_id = latest_reset_id(project)
    all_rows = conversation_rows(project, reset_id)

    prior_rows =
      Enum.reject(all_rows, fn {_id, entry} ->
        MapSet.member?(exclude, entry["id"])
      end)

    last_seen = if session, do: last_seen_event_id(project, backend, session), else: 0

    missed_rows =
      if session do
        Enum.filter(prior_rows, fn {id, _entry} -> id > last_seen end)
      else
        prior_rows
      end

    missed_turns = extract_turns(missed_rows)

    cond do
      missed_turns == [] ->
        nil

      session != nil and not other_harness_ran?(missed_rows, backend) ->
        nil

      session == nil and not prior_turn_ran?(prior_rows) ->
        nil

      true ->
        render_handoff(project, backend, session, reason, prior_rows, missed_rows, missed_turns)
    end
  end

  defp prior_turn_ran?(rows) do
    Enum.any?(rows, fn {_id, entry} ->
      case entry do
        %{"kind" => kind} when kind in ["assistant", "question", "turn_end"] -> true
        %{"kind" => "status", "usage" => %{"backend" => b}} when is_binary(b) -> true
        _ -> false
      end
    end)
  end

  defp other_harness_ran?(rows, backend) do
    Enum.any?(rows, fn {_id, entry} ->
      case entry do
        %{"kind" => "turn_end", "backend" => other} when is_binary(other) and other != backend ->
          true

        %{"kind" => "status", "usage" => %{"backend" => other}}
        when is_binary(other) and other != backend ->
          true

        %{"kind" => "assistant"} ->
          true

        _ ->
          false
      end
    end)
  end

  defp render_handoff(project, backend, session, reason, prior_rows, missed_rows, missed_turns) do
    cap = config(:tokens, @tokens)
    previous_backend = last_backend(prior_rows, backend)

    intro =
      cond do
        reason == :stale_session ->
          "Starting a fresh #{harness_name(backend)} session after the previous session could not be resumed. Carry the conversation seamlessly."

        is_binary(session) ->
          if previous_backend do
            "Returning to your #{harness_name(backend)} session after #{harness_name(previous_backend)} handled recent turns. Here is what happened while you were away."
          else
            "Returning to your #{harness_name(backend)} session. Here is what happened since your last turn."
          end

        previous_backend && previous_backend != backend ->
          "Continuing this project's conversation after switching from #{harness_name(previous_backend)} to #{harness_name(backend)}. Carry on seamlessly without asking the user to repeat themselves."

        true ->
          "Continuing this project's conversation in a fresh #{harness_name(backend)} session."
      end

    design_lines = design_state_lines(project)
    open_lines = open_items_lines(prior_rows)
    attachment_lines = attachment_lines(missed_rows)

    fixed_cost =
      tokens(intro) +
        Enum.sum(Enum.map(design_lines ++ open_lines ++ attachment_lines, &tokens/1)) + 80

    turn_budget = max(cap - fixed_cost, 256)

    goal =
      if is_nil(session) do
        first_user_goal(prior_rows, div(cap, @goal_share))
      end

    {kept, dropped_count} = newest(missed_turns, max(turn_budget - tokens(goal || ""), 128))
    goal = if goal && ("User: " <> goal) in kept, do: nil, else: goal

    turns_heading =
      if is_binary(session), do: "### Turns since your last message", else: "### Recent turns"

    omission =
      if dropped_count > 0 do
        ["", "#{dropped_count} earlier turn(s) were omitted to stay within the handoff budget."]
      else
        []
      end

    lines =
      ["<clay-handoff>", intro] ++
        section("### Original goal", goal && [goal]) ++
        section(turns_heading, kept) ++
        omission ++
        section("### Current design state", design_lines) ++
        section("### Open items", open_lines) ++
        section("### Referenced attachments", attachment_lines) ++
        ["</clay-handoff>"]

    Enum.join(lines, "\n")
  end

  defp latest_reset_id(%Project{} = project) do
    project_id = Project.key(project)

    Repo.one(
      from(e in Event,
        where:
          e.project_id == ^project_id and not e.draft and
            fragment("?->>'kind' = 'conversation_reset'", e.entry),
        select: coalesce(max(e.id), 0)
      ),
      @query_opts
    ) || 0
  end

  defp conversation_rows(%Project{} = project, after_id) do
    project_id = Project.key(project)

    Repo.all(
      from(e in Event,
        where: e.project_id == ^project_id and not e.draft and e.id > ^after_id,
        order_by: [desc: e.id],
        limit: @max_events,
        select: {e.id, e.entry}
      ),
      @query_opts
    )
    |> Enum.reverse()
  end

  defp last_backend(rows, current_backend) do
    rows
    |> Enum.reverse()
    |> Enum.find_value(fn {_id, entry} ->
      case entry do
        %{"kind" => "turn_end", "backend" => b} when is_binary(b) and b != current_backend ->
          b

        %{"kind" => "status", "usage" => %{"backend" => b}}
        when is_binary(b) and b != current_backend ->
          b

        _ ->
          nil
      end
    end)
  end

  defp first_user_goal(rows, max_tokens) do
    text =
      Enum.find_value(rows, fn
        {_id, %{"kind" => "user", "text" => text}} ->
          cleaned = clean(text)
          if cleaned != "", do: cleaned

        _ ->
          nil
      end)

    case text do
      nil -> nil
      "" -> nil
      value -> if tokens(value) > max_tokens, do: cut(value, max_tokens), else: value
    end
  end

  defp extract_turns(rows) do
    Enum.flat_map(rows, fn {_id, entry} ->
      case entry do
        %{"kind" => "user", "text" => text} ->
          case clean(text) do
            "" -> []
            cleaned -> ["User: #{cleaned}"]
          end

        %{"kind" => "assistant", "text" => text} ->
          case clean(text) do
            "" -> []
            cleaned -> ["Assistant: #{cleaned}"]
          end

        %{"kind" => "question", "text" => text} ->
          case clean(text) do
            "" -> []
            cleaned -> ["Assistant asked: #{cleaned}"]
          end

        _ ->
          []
      end
    end)
  end

  defp design_state_lines(project) do
    rev_line =
      case History.list(project) do
        [%{"n" => n} = rev | _] ->
          label =
            if is_binary(rev["label"]) and rev["label"] != "", do: " (#{rev["label"]})", else: ""

          "- Latest revision: ##{n}#{label}"

        _ ->
          nil
      end

    parts_line =
      case Scene.load(project).objects do
        [] ->
          nil

        objects ->
          names =
            objects
            |> Enum.take(12)
            |> Enum.map_join(", ", &(&1.name || &1.id))

          extra = if length(objects) > 12, do: " (+#{length(objects) - 12} more)", else: ""
          "- Main scene objects (#{length(objects)}): #{names}#{extra}"
      end

    drafts_line =
      case Drafts.list(project) do
        [] ->
          nil

        drafts ->
          names =
            drafts
            |> Enum.take(6)
            |> Enum.map_join(", ", fn draft ->
              "#{draft["name"] || draft["id"]} (#{draft["id"]})"
            end)

          "- Active drafts: #{names}"
      end

    Enum.reject([rev_line, parts_line, drafts_line], &is_nil/1)
  rescue
    _ -> []
  end

  defp open_items_lines(rows) do
    open_question =
      rows
      |> Enum.reduce(nil, fn
        {_id, %{"kind" => "question"} = q}, _acc -> q
        {_id, %{"kind" => kind}}, _acc when kind in ~w(user question_dismissed) -> nil
        _row, acc -> acc
      end)

    question_line =
      case open_question do
        %{"text" => text} when is_binary(text) ->
          cleaned = clean(text)
          if cleaned != "", do: "- Unanswered question to user: #{cut(cleaned, 120)}"

        _ ->
          nil
      end

    Enum.reject([question_line], &is_nil/1)
  end

  defp attachment_lines(rows) do
    rows
    |> Enum.flat_map(fn
      {_id, %{"kind" => "user", "images" => images}} when is_list(images) ->
        Enum.filter(images, &is_binary/1)

      _ ->
        []
    end)
    |> Enum.uniq()
    |> Enum.take(20)
    |> Enum.map(&("- " <> &1))
  end

  defp newest(lines, budget) do
    {kept, _left, dropped} =
      lines
      |> Enum.reverse()
      |> Enum.reduce({[], budget, 0}, fn
        _line, {kept, left, dropped} when dropped > 0 ->
          {kept, left, dropped + 1}

        line, {kept, left, 0} ->
          cost = tokens(line)

          cond do
            cost <= left -> {[line | kept], left - cost, 0}
            kept == [] and left > 0 -> {[cut(line, left)], 0, 1}
            true -> {kept, left, 1}
          end
      end)

    {kept, dropped}
  end

  defp cut(text, max_tokens) do
    String.slice(text, 0, max(max_tokens * 4 - 6, 0)) <> " [cut]"
  end

  defp section(_title, nil), do: []
  defp section(_title, []), do: []
  defp section(title, lines), do: ["", title | lines]

  defp harness_name("claude"), do: "Claude"
  defp harness_name("codex"), do: "Codex"
  defp harness_name("antigravity"), do: "Antigravity"
  defp harness_name("grok"), do: "Grok"
  defp harness_name(other), do: String.capitalize(to_string(other))

  defp config(key, default),
    do: Keyword.get(Application.get_env(:clay, __MODULE__, []), key, default)
end
