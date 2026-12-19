defmodule Clay.Chat do
  @moduledoc """
  Project history lives in Postgres. `.clay/chat.jsonl` is a published export.
  Screened user messages stay in Postgres until approved for the worker.
  `conversation/2` merges private user entries for the control-plane UI.

  Entries are maps with an `"id"`, a `"kind"` and kind-specific fields:

    * `round`     – `"round_id"`: a comparison whose contenders have independent projects
    * `user`      – `"text"`, optional `"images"` (project-relative paths)
    * `assistant` – `"text"`
    * `tool`      – `"name"`, `"summary"`
    * `narration` – `"text"`: a line of the running turn's narration
      (`Clay.Agent.Narrator`), drawn in its activity line
    * `pad_item`  – working pictures, a check badge and optional note;
      `"area_id"` and `"area_name"` name a design draft, and `"options"` labels
      a set of parameterized pictures. These fields are separate from
      `chat_events.draft` and `draft/1`, which mean a streaming reply
    * `pad_comment` – a comment on working material
    * `pad_comment_state` – the comment’s delivery state
    * `question`  – `"text"`, `"options"`
    * `image`     – `"path"`, `"caption"`
    * `status`    – `"text"`, `"level"` (info | error)
    * `note`      – `"text"`, `"items"`, `"note"`: Clay's own message to the
      agent (the turn guard's, `Clay.Agent.Guard`), shown as Clay's, with
      `"note"` the exact text the agent got
    * `files`     – `"title"`, `"text"`, `"image"`, `"files"` (`[%{"label", "path"}]`,
      project-relative), `"open"` (`"export"` or `"assemble"`): what an agent's
      `export_print` or `export_guide` wrote, as downloads in the chat
    * `template`  – `"template"`, `"title"`, `"description"`, `"image"`, `"prompt"`,
      `"score"`: a template offered instead of the first agent turn
      (`Clay.TemplateRouter`); `"prompt"` is the request it answers
    * `plugin`    – `"run"`, `"plugin"`, `"title"`, `"status"`, `"mode"`, `"objects"`,
      `"summary"`, `"message"`, `"warnings"`, `"params"` (`[[label, value]]`), `"image"`,
      `"before"`, `"revision"`: a finished plugin run (docs/PLUGINS.md 6.1)
    * `screening` – `"decision"`, `"action"`, `"flagged"`: a request screening stopped,
      drawn as a card the person can ask about.
      Gateway stops are drawn the same way with `"source" => "gateway"`, read
      from the decisions (`Clay.Screening.gateway_stops/1`), never stored here
    * `screening_released` – `"decision"`: the operator released that request

  Subscribers on `topic(project_id)` receive `{:chat, entry}`, `{:chat_delta, text}`,
  `{:viewer, :scene, manifest}` (nil from a hosted mirror without a render; and
  the legacy `{:viewer, kind, url}`),
  `{:chat_draft, text}`, `{:render_error, text}`, `{:job, job}`, `{:job_dismissed, id}`,
  `{:agent, status}`, `{:agent_activity, view}` (`Clay.Agent.Activity.view/1`, nil
  when the turn's process ends), `{:project, :changed}`, `{:project, :renamed}`
  (`Clay.Agent.Namer`), `{:history, :changed}` and
  `{:trace, result}`.
  """

  import Ecto.Query
  alias Clay.{Project, Projects, Repo}
  alias Clay.Chat.{Event, Log, PrivateEntry}

  @query_opts [log: false, telemetry_event: nil]

  def topic(id), do: "project:#{id}"

  def subscribe(slug), do: Phoenix.PubSub.subscribe(Clay.PubSub, topic(slug))

  def broadcast(slug, msg), do: Phoenix.PubSub.broadcast(Clay.PubSub, topic(slug), msg)

  @doc "The text of the project's first request that has words, or nil."
  def first_request(%Project{} = project),
    do: project |> earliest_texts("user", 1) |> List.first()

  @doc "The texts of the project's first `limit` entries of `kind` that have words, oldest first."
  def earliest_texts(%Project{} = project, kind, limit) do
    with_log(project, fn ->
      Repo.all(
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and not e.draft and
              fragment("?->>'kind' = ?", e.entry, ^kind) and
              fragment("btrim(coalesce(?->>'text', '')) <> ''", e.entry),
          order_by: [asc: e.id],
          limit: ^limit,
          select: fragment("?->>'text'", e.entry)
        ),
        @query_opts
      )
    end)
  end

  @doc """
  Saves an entry and broadcasts it. The hosted worker has no Postgres: there
  the entry goes to its driver instead (`Clay.Runner.Driver.chat/1`), which
  sends a question to control's chat as text and drops the rest.
  """
  def append(%Project{} = project, kind, fields) do
    entry = entry(kind, fields)

    if Clay.Hosted.role() == :worker do
      Clay.Runner.Driver.chat(entry)
    else
      with_log(project, fn -> save(Project.key(project), entry) end)
      broadcast(Project.key(project), {:chat, entry})
      Clay.Proposals.observed(project, entry)
    end

    entry
  end

  @doc """
  Saves new entries, each `{kind, fields}`, in a transaction that joins the
  caller's, and broadcasts nothing: the caller hands the returned entries to
  `announce/2` once its own transaction commits.
  """
  @spec insert(Project.t(), [{atom(), keyword() | map()}]) :: [map()]
  def insert(%Project{} = project, specs) do
    entries = for {kind, fields} <- specs, do: entry(kind, fields)
    with_log(project, fn -> Enum.each(entries, &save(Project.key(project), &1)) end)
    entries
  end

  @doc "Broadcasts entries `insert/2` saved."
  @spec announce(Project.t(), [map()]) :: :ok
  def announce(%Project{} = project, entries),
    do: Enum.each(entries, &broadcast(Project.key(project), {:chat, &1}))

  def append_private(%Project{} = project, fields) do
    entry = entry(:user, fields)
    repo = Application.get_env(:clay, :private_chat_repo, Repo)

    case repo.insert(
           %PrivateEntry{id: entry["id"], project_slug: Project.key(project), entry: entry},
           log: false,
           telemetry_event: nil
         ) do
      {:ok, _} ->
        broadcast(Project.key(project), {:chat, entry})
        {:ok, entry}

      {:error, _} ->
        {:error, :history_not_saved}
    end
  rescue
    _ -> {:error, :history_not_saved}
  catch
    :exit, _ -> {:error, :history_not_saved}
  end

  def notify(%Project{} = project, fields), do: append(project, :status, fields)

  def notify_transient(%Project{} = project, fields),
    do: notify_transient(Project.key(project), fields)

  def notify_transient(project_id, fields) when is_binary(project_id) do
    entry = entry(:status, fields)
    broadcast(project_id, {:chat, entry})
    entry
  end

  @doc "A screened user entry not yet in the published history, or nil."
  def private_entry(%Project{} = project, id) do
    case Repo.get_by(PrivateEntry, [id: id, project_slug: Project.key(project)], @query_opts) do
      nil -> nil
      private -> private.entry
    end
  end

  @doc """
  Moves a screened private user entry into the published history, once:
  `{:error, :published}` when it is there already.
  """
  def publish(%Project{} = project, id) do
    case private_entry(project, id) do
      nil ->
        {:error, :not_found}

      entry ->
        case with_log(project, fn -> save(Project.key(project), entry) end) do
          %Event{id: nil} -> {:error, :published}
          %Event{} -> {:ok, entry}
        end
    end
  end

  @doc "Whether the published history has the user message `entry` again, sent after it."
  def sent_again?(%Project{} = project, %{"id" => id, "text" => text, "at" => at}) do
    {:ok, at, _} = DateTime.from_iso8601(at)

    from(e in Event,
      where:
        e.project_id == ^Project.key(project) and not e.draft and e.event_id != ^id and
          fragment("?->>'kind'", e.entry) == "user" and fragment("?->>'text'", e.entry) == ^text,
      select: fragment("?->>'at'", e.entry)
    )
    |> Repo.all(@query_opts)
    |> Enum.any?(&sent_after?(&1, at))
  end

  defp sent_after?(sent, at) do
    case DateTime.from_iso8601(sent || "") do
      {:ok, sent, _} -> DateTime.after?(sent, at)
      _ -> false
    end
  end

  @doc "Whether the published history of `project_id` has the entry `id`."
  def published?(project_id, id) when is_binary(project_id) and is_binary(id) do
    Repo.exists?(
      from(e in Event,
        where: e.project_id == ^project_id and e.event_id == ^id and not e.draft
      ),
      @query_opts
    )
  end

  defp entry(kind, fields) do
    fields
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.merge(%{
      "id" => Ecto.UUID.generate(),
      "kind" => to_string(kind),
      "at" => DateTime.utc_now() |> DateTime.to_iso8601()
    })
  end

  @doc "Imports existing JSONL once, then reads only durable published records."
  def history(%Project{} = project, limit \\ 200) do
    with_log(project, fn ->
      Repo.all(
        from(e in Event,
          where: e.project_id == ^Project.key(project) and not e.draft,
          order_by: [desc: e.id],
          limit: ^limit,
          select: e.entry
        ),
        @query_opts
      )
      |> Enum.reverse()
    end)
  end

  @doc "Counts published pad notes of these kinds since the project's latest user entry."
  def note_count(%Project{} = project, kinds) do
    with_log(project, fn ->
      last_user =
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and not e.draft and
              fragment("?->>'kind' = 'user'", e.entry),
          select: coalesce(max(e.id), 0)
        )

      Repo.one(
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and not e.draft and
              e.id > subquery(last_user) and
              fragment("?->>'kind' = 'pad_item'", e.entry) and
              fragment("?->>'note'", e.entry) in ^kinds,
          select: count(e.id)
        ),
        @query_opts
      )
    end)
  end

  @doc "Working items between two events in this project, oldest first, capped at 500."
  def pad_items(%Project{} = project, first, last) do
    with_log(project, fn ->
      bounds =
        from(e in Event,
          where: e.project_id == ^Project.key(project) and e.event_id in ^[first, last],
          select: e.id
        )

      Repo.all(
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and not e.draft and
              fragment("?->>'kind' = 'pad_item'", e.entry) and
              e.id >= subquery(from(b in subquery(bounds), select: min(b.id))) and
              e.id <= subquery(from(b in subquery(bounds), select: max(b.id))),
          order_by: [desc: e.id],
          limit: 500,
          select: e.entry
        ),
        @query_opts
      )
      |> Enum.reverse()
    end)
  end

  @doc "A draft's working items across turns, oldest first, capped at 200."
  def area_items(%Project{} = project, area, limit \\ 200) do
    with_log(project, fn ->
      Repo.all(
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and not e.draft and
              fragment("?->>'kind' = 'pad_item'", e.entry) and
              fragment("?->>'area_id' = ?", e.entry, ^area),
          order_by: [desc: e.id],
          limit: ^min(max(limit, 1), 200),
          select: e.entry
        ),
        @query_opts
      )
      |> Enum.reverse()
    end)
  end

  @doc "All durable working-comment and state rows, restricted to this project."
  def pad_comment_history(%Project{} = project) do
    with_log(project, fn ->
      Repo.all(
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and not e.draft and
              fragment("?->>'kind'", e.entry) in ["pad_comment", "pad_comment_state"],
          order_by: [asc: e.id],
          select: e.entry
        ),
        @query_opts
      )
    end)
  end

  @doc "One working item, restricted to this project."
  def pad_item(%Project{} = project, id) do
    with_log(project, fn ->
      Repo.one(
        from(e in Event,
          where:
            e.project_id == ^Project.key(project) and e.event_id == ^id and not e.draft and
              fragment("?->>'kind' = 'pad_item'", e.entry),
          select: e.entry
        ),
        @query_opts
      )
    end)
  end

  @doc """
  Writes a worker-readable snapshot containing published events only, without
  the screening cards or the narration: the worker has no use for what
  screening decided or for Clay's retelling of its own work.
  """
  def export(%Project{} = project) do
    entries =
      project
      |> history(2_147_483_647)
      |> Enum.reject(
        &(&1["kind"] in ~w(screening screening_released narration pad_item pad_comment pad_comment_state message_state))
      )

    path = log_path(project)
    tmp = path <> "." <> Ecto.UUID.generate() <> ".tmp"
    File.mkdir_p!(Project.clay_dir(project))

    try do
      File.write!(tmp, Enum.map(entries, &[Jason.encode_to_iodata!(&1), "\n"]))
      File.rename!(tmp, path)
      :ok
    after
      File.rm(tmp)
    end
  end

  def begin_turn(project) do
    with_log(project, fn ->
      Repo.update_all(
        from(l in Log, where: l.project_id == ^Project.key(project)),
        [set: [active: true, turn_started_at: DateTime.utc_now()]],
        @query_opts
      )
    end)

    :ok
  end

  def delta(project, text) do
    event =
      with_log(project, fn ->
        draft =
          Repo.one(
            from(e in Event,
              where: e.project_id == ^Project.key(project) and e.draft
            ),
            @query_opts
          )

        if draft do
          entry = Map.update!(draft.entry, "text", &(&1 <> text))
          Repo.update!(Ecto.Changeset.change(draft, entry: entry), @query_opts)
        else
          save(Project.key(project), entry(:assistant, text: text), true)
        end
      end)

    broadcast(Project.key(project), {:chat_draft, event.entry["text"]})
  end

  @doc "Persist the latest complete streamed text at a timer or turn boundary."
  def persist_draft(project, text) do
    with_log(project, fn ->
      draft =
        Repo.one(
          from(e in Event, where: e.project_id == ^Project.key(project) and e.draft),
          @query_opts
        )

      if draft do
        entry = Map.put(draft.entry, "text", text)
        Repo.update!(Ecto.Changeset.change(draft, entry: entry), @query_opts)
      else
        save(Project.key(project), entry(:assistant, text: text), true)
      end
    end)
  end

  def draft(project) do
    with_log(project, fn ->
      Repo.one(
        from(e in Event,
          where: e.project_id == ^Project.key(project) and e.draft,
          select: e.entry
        ),
        @query_opts
      )
    end)
    |> case do
      nil -> ""
      entry -> entry["text"]
    end
  end

  def reply(project, text) do
    entry = entry(:assistant, text: text)

    with_log(project, fn ->
      Repo.delete_all(
        from(e in Event,
          where: e.project_id == ^Project.key(project) and e.draft
        ),
        @query_opts
      )

      save(Project.key(project), entry)
    end)

    broadcast(Project.key(project), {:chat_delta, :reset})
    broadcast(Project.key(project), {:chat, entry})
    entry
  end

  def end_turn(project) do
    entry =
      with_log(project, fn ->
        entry = finish_draft(Project.key(project))

        Repo.update_all(
          from(l in Log, where: l.project_id == ^Project.key(project)),
          [set: [active: false]],
          @query_opts
        )

        entry
      end)

    if entry, do: broadcast(Project.key(project), {:chat, entry})
    :ok
  end

  def recover_turn(project) do
    with_log(project, fn ->
      log = Repo.get!(Log, Project.key(project), @query_opts)
      if log.active, do: recover_log(log)
    end)

    :ok
  end

  @doc false
  def recover_turns(booted_at \\ nil) do
    {:ok, _} =
      Repo.transaction(
        fn ->
          logs = Repo.all(from(l in Log, where: l.active, lock: "FOR UPDATE"), @query_opts)

          logs
          |> Enum.filter(&Log.interrupted?(&1, booted_at))
          |> Enum.each(&recover_log/1)
        end,
        @query_opts
      )

    :ok
  end

  defp recover_log(log) do
    finish_draft(log.project_id)

    save(
      log.project_id,
      entry(:status,
        text: "The turn was interrupted. Your messages are saved. Send a message to continue.",
        level: "error"
      )
    )

    Repo.update!(Ecto.Changeset.change(log, active: false), @query_opts)
  end

  defp finish_draft(project_id) do
    case Repo.one(from(e in Event, where: e.project_id == ^project_id and e.draft), @query_opts) do
      nil ->
        nil

      draft ->
        entry = Map.put(draft.entry, "interrupted", true)
        Repo.update!(Ecto.Changeset.change(draft, draft: false, entry: entry), @query_opts)
        entry
    end
  end

  defp save(project_id, entry, draft \\ false) do
    Repo.insert!(
      %Event{project_id: project_id, event_id: entry["id"], entry: entry, draft: draft},
      Keyword.merge(@query_opts, on_conflict: :nothing, conflict_target: [:project_id, :event_id])
    )
  end

  defp with_log(project, fun) do
    {:ok, result} =
      Repo.transaction(
        fn ->
          project_id = Project.key(project)

          {inserted, _} =
            Repo.insert_all(
              Log,
              [%{project_id: project_id}],
              Keyword.merge(@query_opts, on_conflict: :nothing)
            )

          Repo.one!(
            from(l in Log, where: l.project_id == ^project_id, lock: "FOR UPDATE"),
            @query_opts
          )

          if inserted == 1, do: import_legacy(project)
          fun.()
        end,
        @query_opts
      )

    result
  end

  defp import_legacy(project) do
    with {:ok, path} <- Projects.safe_path(project, ".clay/chat.jsonl"),
         {:ok, body} <- File.read(path) do
      for line <- String.split(body, "\n", trim: true) do
        case Jason.decode(line) do
          {:ok, %{"id" => id, "kind" => kind} = entry} when is_binary(id) and is_binary(kind) ->
            save(Project.key(project), entry)

          _ ->
            :ok
        end
      end
    else
      _ -> :ok
    end
  end

  @doc "A UI page of about forty entries, expanded back to the initiating user message."
  def conversation_page(%Project{} = project, before \\ nil, limit \\ 40) do
    with_log(project, fn ->
      case conversation_rows(project, before, nil, limit) do
        [] ->
          %{entries: [], before: nil, older?: false}

        [oldest | _] ->
          boundary = conversation_boundary(project, oldest)
          rows = conversation_rows(project, before, boundary, nil)
          older? = boundary != nil and conversation_rows(project, boundary, nil, 1) != []
          %{entries: Enum.map(rows, & &1.entry), before: boundary, older?: older?}
      end
    end)
  end

  defp conversation_boundary(project, oldest) do
    project
    |> conversation_rows({oldest.at, oldest.key}, nil, 1, true)
    |> List.first()
    |> case do
      nil -> nil
      row -> {row.at, row.key}
    end
  end

  defp conversation_rows(project, before, first, limit, users? \\ false) do
    # Equal legacy timestamps retain durable publication order, not random UUID
    # order. Private requests share the timeline but remain private to this project.
    published =
      from(e in Event,
        where: e.project_id == ^Project.key(project) and not e.draft,
        select: %{
          entry: e.entry,
          at: fragment("coalesce(?->>'at', '')", e.entry),
          key: fragment("'p' || lpad(?::text, 20, '0')", e.id)
        }
      )

    private =
      from(e in PrivateEntry,
        where: e.project_slug == ^Project.key(project),
        select: %{
          entry: e.entry,
          at: fragment("coalesce(?->>'at', '')", e.entry),
          key: fragment("'s' || ?::text", e.id)
        }
      )

    [published, private]
    |> Enum.flat_map(fn query ->
      query = from(e in subquery(query), order_by: [desc: e.at, desc: e.key])

      query =
        if before do
          {at, key} = before

          if users? do
            from(e in query, where: fragment("(?, ?) <= (?, ?)", e.at, e.key, ^at, ^key))
          else
            from(e in query, where: fragment("(?, ?) < (?, ?)", e.at, e.key, ^at, ^key))
          end
        else
          query
        end

      query =
        if first do
          {at, key} = first
          from(e in query, where: fragment("(?, ?) >= (?, ?)", e.at, e.key, ^at, ^key))
        else
          query
        end

      query =
        if users?,
          do:
            from(e in query,
              where: fragment("?->>'kind' = 'user'", e.entry),
              where: fragment("coalesce(?->>'queued', 'false') <> 'true'", e.entry)
            ),
          else: query

      query = if limit, do: from(e in query, limit: ^limit), else: query
      Repo.all(query, @query_opts)
    end)
    |> Enum.uniq_by(& &1.entry["id"])
    |> Enum.sort_by(&{&1.at, &1.key})
    |> then(fn rows -> if limit, do: Enum.take(rows, -limit), else: rows end)
  end

  def conversation(%Project{} = project, limit \\ 200) do
    private =
      Repo.all(
        from(e in PrivateEntry,
          where: e.project_slug == ^Project.key(project),
          order_by: [desc: fragment("?->>'at'", e.entry), desc: e.id],
          limit: ^limit,
          select: e.entry
        ),
        log: false,
        telemetry_event: nil
      )

    published = history(project, limit)

    if private == [] do
      published
    else
      (private ++ published)
      |> Enum.uniq_by(& &1["id"])
      |> Enum.sort_by(&{&1["at"], &1["id"]})
      |> Enum.take(-limit)
    end
  end

  def clear(%Project{} = project) do
    Repo.delete_all(
      from(e in PrivateEntry,
        where: e.project_slug == ^Project.key(project) and not e.legal_hold
      ),
      log: false,
      telemetry_event: nil
    )

    with_log(project, fn ->
      Repo.delete_all(
        from(e in Event, where: e.project_id == ^Project.key(project) and not e.legal_hold),
        @query_opts
      )

      Repo.update_all(
        from(l in Log, where: l.project_id == ^Project.key(project)),
        [set: [active: false]],
        @query_opts
      )
    end)

    File.rm(log_path(project))
  end

  defp log_path(project), do: Project.path(project, "chat.jsonl")
end
