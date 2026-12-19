defmodule Clay.Runner.Replies do
  @moduledoc """
  The chat consumer: folds what a hosted worker says into its project's chat.
  It runs on
  `Clay.Runner.Consumer` with its own cursors (consumer `"chat"`).

    * `chat {text}` becomes an assistant entry, as `Clay.Chat.reply/2` saves
      one, so the page renders it as sanitized Markdown.
    * `progress {text}` becomes a tool entry: `name: summary` when the text
      starts with a plain tool name, otherwise all of it as the summary. A
      bare `progress {}` is a heartbeat and posts nothing.
    * `stopped` posts fixed copy for its reason; the worker's words never
      reach the chat.

  Per session it folds at most 4 MiB of text, replies and tool summaries
  together, and 2,000 tool entries. The event that would pass either posts
  one notice instead, a blank reply too, and every chat and tool event after
  it is dropped. The running totals live on the session's cursor row and move
  with it, so a page never re-reads what the session said before.

  Each page of events commits in one transaction with the cursor. Then its
  entries are broadcast, and the session's topic (`topic/1`) hears
  `{:runner_replies, session_id, %{acked: seq | nil, stopped: boolean}}`
  for the turn acknowledgements and `stopped` events it passed, so a
  `Clay.Runner.Turn` ends only once its replies are in the chat. `folded/1`
  reads the same from the database for one that missed the broadcast.
  """

  import Ecto.Query

  alias Clay.{Chat, Project, Repo, Runner}
  alias Clay.Projects.Record
  alias Clay.Runner.Cursors
  alias Clay.Sessions.Session

  @consumer "chat"
  @max_text 4 * 1024 * 1024
  @max_tools 2_000
  @too_much "This design session has said more than Clay shows for one session, so the rest of its replies are hidden."
  @restore_failed "Clay couldn't load this project into the design session, so the turn didn't run. Send your message again to retry."
  @stopped "The design session stopped before this turn finished. Send your message again to retry."

  @doc "The consumer's `Clay.Runner.Consumer` child, which takes `:deadline`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Clay.Runner.Consumer.child_spec(
      [id: __MODULE__, consumer: @consumer, consume: &consume/2] ++ opts
    )
  end

  @doc "The PubSub topic that hears what the consumer folded for `session_id`."
  @spec topic(Ecto.UUID.t()) :: String.t()
  def topic(session_id), do: "runner_replies:" <> session_id

  @doc "Subscribes the caller to `topic/1`."
  @spec subscribe(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe(session_id), do: Phoenix.PubSub.subscribe(Clay.PubSub, topic(session_id))

  @doc """
  Folds the session's events past its cursor, a page per transaction.
  Returns `:ok` once caught up. Accepts the `Clay.Runner.Consumer` options,
  plus `:before_fold` (a callback before each fold), `:max_text` (4 MiB)
  and `:max_tools` (2,000) for the session's limits.
  """
  @spec consume(Ecto.UUID.t(), keyword()) :: :ok | {:error, term()}
  def consume(session_id, opts \\ []) do
    cursor = Cursors.get(@consumer, session_id)

    with {:ok, [_ | _] = events} <- Runner.events(session_id, cursor, verify_artifacts: false),
         _ = Keyword.get(opts, :before_fold, fn -> :ok end).(),
         {:ok, folded} <- fold(session_id, cursor, events, opts) do
      announce(session_id, folded)
      consume(session_id, opts)
    else
      {:ok, []} -> :ok
      {:error, :cursor_moved} -> consume(session_id, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  What the consumer has folded for the session: the latest command it saw
  acknowledged, whether it saw `stopped`, and whether it has caught up with
  every event the worker wrote.
  """
  @spec folded(Ecto.UUID.t()) :: %{
          acked: non_neg_integer(),
          stopped: boolean(),
          caught_up: boolean()
        }
  def folded(session_id) do
    cursor = Cursors.get(@consumer, session_id)

    {acked, stopped} =
      Repo.one(
        from e in "worker_events",
          where:
            e.session_id == type(^session_id, Ecto.UUID) and e.seq <= ^cursor and
              e.kind in ["command_ack", "stopped"],
          select:
            {fragment(
               "coalesce(max((?->>'command_seq')::bigint) FILTER (WHERE ? = 'command_ack'), 0)",
               e.payload,
               e.kind
             ), fragment("coalesce(bool_or(? = 'stopped'), false)", e.kind)}
      )

    written =
      Repo.one(
        from s in "sessions",
          where: s.id == type(^session_id, Ecto.UUID),
          select: s.worker_event_seq
      ) || 0

    %{acked: acked, stopped: stopped, caught_up: cursor >= written}
  end

  defp fold(session_id, cursor, events, opts) do
    Cursors.advance(@consumer, session_id, cursor, List.last(events)["seq"], fn ->
      folded =
        Enum.reduce(events, %{project: nil, entries: [], acked: nil, stopped: false}, &signal/2)

      case project(session_id) do
        nil ->
          {:ok, folded}

        project ->
          limits = %{
            max_text: Keyword.get(opts, :max_text, @max_text),
            max_tools: Keyword.get(opts, :max_tools, @max_tools)
          }

          totals = Map.merge(totals(session_id), limits)
          {specs, totals} = Enum.flat_map_reduce(events, totals, &entries/2)

          Repo.update_all(cursor_row(session_id),
            set: [text_bytes: totals.text, tool_entries: totals.tools]
          )

          {:ok, %{folded | project: project, entries: Chat.insert(project, specs)}}
      end
    end)
  end

  defp announce(session_id, folded) do
    if folded.project, do: Chat.announce(folded.project, folded.entries)

    if folded.acked || folded.stopped do
      message = {:runner_replies, session_id, Map.take(folded, [:acked, :stopped])}
      Phoenix.PubSub.broadcast(Clay.PubSub, topic(session_id), message)
    end

    :ok
  end

  defp signal(%{"kind" => "command_ack", "payload" => %{"command_seq" => seq}}, folded),
    do: %{folded | acked: max(seq, folded.acked || 0)}

  defp signal(%{"kind" => "stopped"}, folded), do: %{folded | stopped: true}
  defp signal(_event, folded), do: folded

  # Chat entries for one event, and the session's totals after it.
  # A blank reply posts nothing but counts.
  defp entries(%{"kind" => "chat", "payload" => %{"text" => text}}, totals) do
    after_ = %{totals | text: totals.text + byte_size(text)}
    within(totals, after_, if(String.trim(text) != "", do: {:assistant, text: text}))
  end

  defp entries(%{"kind" => "progress", "payload" => %{"text" => text}}, totals) do
    after_ = %{totals | text: totals.text + byte_size(text), tools: totals.tools + 1}
    within(totals, after_, {:tool, tool(text)})
  end

  defp entries(%{"kind" => "stopped", "payload" => payload}, totals),
    do: {[{:status, text: stopped(payload["reason"]), level: "error"}], totals}

  defp entries(_event, totals), do: {[], totals}

  # Totals only grow, so ones already past a limit mean the notice was posted.
  defp within(before, after_, spec) do
    cond do
      over?(before) -> {[], after_}
      over?(after_) -> {[{:status, text: @too_much, level: "error"}], after_}
      true -> {List.wrap(spec), after_}
    end
  end

  defp over?(totals), do: totals.text > totals.max_text or totals.tools > totals.max_tools

  # What the session's events before the page added up to, from its cursor
  # row, which `Cursors.advance/5` has locked.
  defp totals(session_id) do
    Repo.one!(
      from c in cursor_row(session_id), select: %{text: c.text_bytes, tools: c.tool_entries}
    )
  end

  defp cursor_row(session_id) do
    from c in "worker_event_cursors",
      where: c.session_id == type(^session_id, Ecto.UUID) and c.consumer == @consumer
  end

  # The driver writes `name: summary`; anything else is all summary.
  defp tool(text) do
    {name, summary} =
      case String.split(text, ": ", parts: 2) do
        [name, summary] -> {name, summary}
        [name] -> {name, ""}
      end

    if name =~ ~r/\A[a-z][a-z0-9_]{0,63}\z/,
      do: [name: name, summary: summary],
      else: [name: "tool", summary: text]
  end

  defp stopped(reason) when reason in ["restore_failed", "not_restored"], do: @restore_failed
  defp stopped(_reason), do: @stopped

  defp project(session_id) do
    with %Session{project_id: project_id, tenant_id: tenant_id} <- Repo.get(Session, session_id),
         %Record{tenant_id: ^tenant_id} = record <- Repo.get(Record, project_id) do
      %Project{id: record.id, tenant_id: record.tenant_id, slug: record.slug, dir: record.dir}
    else
      _ -> nil
    end
  end
end
