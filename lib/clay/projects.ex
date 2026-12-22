defmodule Clay.Projects do
  @moduledoc """
  Project UUIDs and tenant ownership live in Postgres. Designs remain in their
  existing directories. Local imports never write to those directories.
  """

  import Ecto.Query
  require Logger
  alias Clay.{Authz, Project, Repo, Usage}
  alias Clay.Agent.Backend
  alias Clay.Accounts.{Scope, User}
  alias Clay.Projects.{Card, Record}
  alias Clay.Usage.Account

  @template """
  // <%= title %>
  // All dimensions in mm. Parameters in the first section show up as sliders in Clay.

  /* [Size] */
  width = 60; // [5:0.5:300]
  depth = 40; // [5:0.5:300]
  height = 20; // [2:0.5:200]

  /* [Hidden] */
  $fn = 64;

  cube([width, depth, height]);
  """

  @title_words 6
  @title_chars 40

  def workspace, do: Application.fetch_env!(:clay, :workspace)

  def local_scope, do: Scope.for_user(Clay.Accounts.local_owner!())

  @doc "Trusted local CLI listing. Web callers must supply their scope."
  def list do
    scope = local_scope()
    import_workspace!(scope.user)
    list(scope)
  end

  @doc """
  The scope's top-level projects, newest first. Each is loaded from its
  project.json; the order comes from the stored card, or the files when a
  project has none yet.
  """
  def list(%Scope{} = scope) do
    offered = Backend.names()

    scope
    |> present_records()
    |> Enum.map(&{&1, load!(&1, offered)})
    |> Enum.sort_by(fn {record, project} -> touched(record, project) end, :desc)
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  The scope's top-level project rows for the projects page, newest first by
  their stored cards (`Clay.Projects.Card`). One workspace listing and a few
  queries, so a load reads no project files however many projects there are.
  New workspace folders are imported first (Clay Local), and a row whose folder
  is gone drops out. A row's card is nil until `refresh_card/1` reads it.
  """
  @spec cards(Scope.t()) :: [Record.t()]
  def cards(%Scope{} = scope) do
    scope
    |> present_records()
    |> Enum.sort_by(&(Card.current(&1.card)["touched"] || 0), :desc)
  end

  @doc """
  Reads what `project`'s card shows from its files and keeps it on its row.
  Only the row whose folder this is takes it, so a draft or scratch copy never
  writes its parent's card, and an older read that commits last changes
  nothing. A card is never worth failing a render or a turn over, so a failure
  is logged and returned.
  """
  @spec refresh_card(Project.t()) :: :ok | {:error, Exception.t()}
  def refresh_card(%Project{id: id} = project) when is_binary(id),
    do: guarded_refresh(id, fn -> project end)

  def refresh_card(%Project{}), do: :ok

  @doc "Reads the cards of the scope's projects `ids`, several at a time."
  @spec fill_cards(Scope.t(), [Ecto.UUID.t()]) :: :ok
  def fill_cards(%Scope{} = scope, ids) do
    offered = Backend.names()

    Repo.all(from r in Record, where: r.tenant_id == ^scope.tenant_id and r.id in ^ids)
    |> Task.async_stream(&guarded_refresh(&1.id, fn -> load!(&1, offered) end),
      max_concurrency: 8,
      ordered: false,
      timeout: :infinity
    )
    |> Stream.run()
  end

  # A hosted worker has no rows to write; control refreshes from the mirror.
  defp guarded_refresh(id, project) do
    if Clay.Hosted.role() == :worker, do: :ok, else: store_card(project.())
  rescue
    error ->
      Logger.warning(%{
        event: :project_card_failed,
        project_id: id,
        reason: Exception.message(error)
      })

      {:error, error}
  end

  defp store_card(%Project{id: id, dir: dir} = project) do
    if File.dir?(dir) do
      read_at = System.os_time(:microsecond)
      card = Card.read(project)

      Repo.update_all(
        from(r in Record,
          where:
            r.id == ^id and r.dir == ^dir and
              (is_nil(r.card_read_at) or r.card_read_at < ^read_at)
        ),
        set: [card: card, card_read_at: read_at]
      )
    end

    :ok
  end

  defp touched(%Record{card: card}, project) do
    case Card.current(card) do
      %{"touched" => touched} -> touched
      nil -> touched_at(project)
    end
  end

  # Top-level rows whose folders exist, after importing new workspace folders.
  # Project folders sit directly in the workspace, so one listing answers for
  # all of them; a folder elsewhere is checked on its own.
  defp present_records(%Scope{} = scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})
    names = workspace_names()
    import_new(scope, names)
    root = Path.expand(workspace())

    Repo.all(from p in Record, where: p.tenant_id == ^scope.tenant_id and is_nil(p.parent_id))
    |> Enum.filter(fn %Record{dir: dir} ->
      if Path.dirname(dir) == root,
        do: MapSet.member?(names, Path.basename(dir)),
        else: project_dir?(dir)
    end)
  end

  defp workspace_names do
    case File.ls(workspace()) do
      {:ok, names} -> MapSet.new(names)
      {:error, _} -> MapSet.new()
    end
  end

  @doc "Trusted worker lookup. External callers must supply their actor."
  def get(identifier) when is_binary(identifier) do
    record =
      case cast_uuid(identifier) do
        {:ok, id} -> Repo.get(Record, id)
        :error -> Repo.get_by(Record, dir: Path.expand(Path.join(workspace(), identifier)))
      end

    cond do
      record && project_dir?(record.dir) ->
        {:ok, load!(record)}

      valid_slug?(identifier) && project_dir?(Path.join(workspace(), identifier)) ->
        import_workspace!(Clay.Accounts.local_owner!())
        record = Repo.get_by!(Record, dir: Path.expand(Path.join(workspace(), identifier)))
        {:ok, load!(record)}

      true ->
        {:error, :not_found}
    end
  end

  def get(_identifier), do: {:error, :not_found}

  def get(%Scope{} = scope, identifier) do
    case scoped_get(scope, identifier, scope.tenant_id) do
      {:ok, project} ->
        {:ok, project}

      {:error, :not_found} ->
        maybe_import_local(scope)
        scoped_get(scope, identifier, scope.tenant_id)
    end
  end

  def get(%Clay.Sessions.Session{} = session, identifier),
    do: scoped_get(session, identifier, session.tenant_id)

  def get(%Clay.MCP.LocalActor{} = actor, identifier),
    do: scoped_get(actor, identifier, actor.tenant_id)

  def get(_actor, _identifier), do: {:error, :not_found}

  defp scoped_get(actor, identifier, tenant) do
    record =
      case cast_uuid(identifier) do
        {:ok, id} ->
          Repo.get_by(Record, id: id, tenant_id: tenant)

        :error ->
          if not Clay.Hosted.enabled?() and is_binary(identifier) and
               Path.basename(identifier) == identifier do
            Repo.get_by(Record,
              tenant_id: tenant,
              dir: Path.expand(Path.join(workspace(), identifier))
            )
          end
      end

    with %Record{} <- record,
         true <- project_dir?(record.dir),
         {:ok, _} <- safe_path(record.dir, ".clay/project.json"),
         project = load!(record),
         :ok <- Authz.authorize(actor, :open, project) do
      {:ok, project}
    else
      _ -> {:error, :not_found}
    end
  end

  def get!(identifier) do
    {:ok, project} = get(identifier)
    project
  end

  defp cast_uuid(identifier) when is_binary(identifier) and byte_size(identifier) == 36,
    do: Ecto.UUID.cast(identifier)

  defp cast_uuid(_identifier), do: :error

  def create(title), do: create(local_scope(), title)

  @doc """
  Makes a project titled `title`. `auto_title: true` marks the title as
  Clay's draft, for the namer to replace (`Clay.Agent.Namer`).
  `workspace:` overrides the configured root for isolated callers.
  """
  def create(%Scope{} = scope, title, opts \\ []) do
    :ok = Authz.authorize(scope, :create, {:tenant, scope.tenant_id})
    slug = slugify(title)
    id = Ecto.UUID.generate()
    owner? = not Clay.Hosted.enabled?() and scope.user.email == "owner@clay.local"

    dir =
      Path.expand(
        Path.join(Keyword.get(opts, :workspace, workspace()), if(owner?, do: slug, else: id))
      )

    cond do
      slug == "" ->
        {:error, "title needs at least one letter or number"}

      File.exists?(dir) or Repo.exists?(from r in Record, where: r.dir == ^dir) ->
        {:error, "#{slug} already exists"}

      true ->
        Repo.transact(fn ->
          with :ok <- claim_slot(scope.tenant_id, id) do
            Repo.insert!(%Record{
              id: id,
              tenant_id: scope.tenant_id,
              slug: slug,
              dir: dir,
              agent_backend: Backend.default(),
              agent_sessions: %{}
            })

            File.mkdir_p!(Path.join(dir, ".clay/media"))
            main = "#{slug}.scad"
            File.write!(Path.join(dir, main), starter_scad(title))

            project = %Project{
              id: id,
              tenant_id: scope.tenant_id,
              slug: slug,
              dir: dir,
              title: title,
              main: main,
              agent_backend: Backend.default(),
              created_at: DateTime.to_iso8601(DateTime.utc_now()),
              auto_title: Keyword.get(opts, :auto_title, false)
            }

            save(project)
            {:ok, project}
          end
        end)
    end
  end

  # Hosted, every project holds one of its account's `project_limit` slots
  # (`Usage.put_resource/4`, as a trial's design session does), claimed
  # before anything is written, so a refused one leaves no row and no
  # folder: each project's folder stays on control's disk. Clay Local has no
  # limit.
  defp claim_slot(tenant_id, id) do
    if Clay.Hosted.enabled?() do
      case Usage.put_resource(tenant_id, :project, id, 1) do
        {:ok, _amount} ->
          :ok

        {:error, :project_cap} ->
          {:error, project_cap(Repo.get!(Account, tenant_id))}

        {:error, reason} ->
          Logger.warning(%{
            event: :project_create_failed,
            tenant_id: tenant_id,
            reason: inspect(reason)
          })

          {:error, "Clay couldn't make a project just now"}
      end
    else
      :ok
    end
  end

  # A toast: one line at phone width, no full stop (DESIGN.md).
  defp project_cap(%Account{plan: :trial, project_limit: 1}),
    do: "Trial covers one project: buy credits"

  defp project_cap(%Account{project_limit: n}), do: "#{n}-project limit: open one of yours"

  @doc "Imports existing local directories atomically, without changing a file or owner."
  def import_workspace!(%User{email: "owner@clay.local"} = owner) do
    if Clay.Hosted.enabled?(), do: raise("Workspace import is local only")

    import_dirs!(owner, workspace_dirs())
  end

  # Only folders no row names yet go through the import checks.
  defp import_new(%Scope{user: %User{email: "owner@clay.local"} = owner}, names) do
    if Application.get_env(:clay, :local_owner, false) and not Clay.Hosted.enabled?() do
      dirs =
        for name <- names,
            not String.starts_with?(name, "."),
            do: Path.expand(Path.join(workspace(), name))

      existing = Repo.all(from p in Record, where: p.dir in ^dirs, select: p.dir) |> MapSet.new()

      case Enum.reject(dirs, &MapSet.member?(existing, &1)) do
        [] -> Clay.Settings.import_local!(owner.tenant_id)
        new -> import_dirs!(owner, new)
      end
    end

    :ok
  end

  defp import_new(_scope, _names), do: :ok

  defp import_dirs!(owner, candidates) do
    {records, count} = workspace_import(owner.tenant_id, candidates)

    Repo.transact(fn ->
      for record <- records,
          do: Repo.insert!(record, on_conflict: :nothing, conflict_target: [:dir])

      Clay.Settings.import_local!(owner.tenant_id)
      {:ok, count}
    end)
  end

  defp workspace_dirs do
    case File.ls(workspace()) do
      {:ok, names} ->
        names
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.map(&Path.expand(Path.join(workspace(), &1)))

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "list", path: workspace()
    end
  end

  defp workspace_import(tenant_id, candidates) do
    dirs = Enum.filter(candidates, &project_dir?/1)

    existing = Repo.all(from p in Record, where: p.dir in ^dirs, select: p.dir) |> MapSet.new()

    records =
      for dir <- dirs, not MapSet.member?(existing, dir) do
        {:ok, _} = safe_path(dir, ".clay/project.json")
        %Record{} = record = %Record{tenant_id: tenant_id, dir: dir, slug: Path.basename(dir)}
        _ = load!(record)
        record
      end

    {records, length(dirs)}
  end

  defp maybe_import_local(%Scope{user: %User{email: "owner@clay.local"} = user}) do
    if Application.get_env(:clay, :local_owner, false) and not Clay.Hosted.enabled?(),
      do: import_workspace!(user)
  end

  defp maybe_import_local(_scope), do: :ok

  @doc "The .scad a new project titled `title` starts with: a box to replace."
  @spec starter_scad(String.t()) :: String.t()
  def starter_scad(title), do: EEx.eval_string(@template, title: title)

  @doc """
  True when `file` in `project` is still the box a new project starts with: a
  placeholder to replace, not a design anyone made.
  """
  @spec placeholder?(Project.t(), String.t() | nil) :: boolean()
  def placeholder?(%Project{} = project, file) when is_binary(file) do
    with true <- file == project.main,
         {:ok, text} <- File.read(Path.join(project.dir, file)) do
      without_title(text) == without_title(starter_scad(project.title))
    else
      _ -> false
    end
  end

  def placeholder?(_project, _file), do: false

  defp without_title(text), do: text |> String.split("\n", parts: 2) |> Enum.drop(1)

  @doc """
  Saves `attrs` into `project`. The agent backend, settings and session ids go to
  Postgres, never to `.clay/project.json`, which the agent can rewrite.
  """
  def update(%Project{} = project, attrs) do
    agent = attrs |> Map.new() |> Map.take([:agent_backend, :agent_sessions, :agent_settings])

    project =
      struct(project, attrs)
      |> Map.update!(:agent_sessions, &valid_sessions/1)
      |> Map.update!(:agent_settings, &Clay.Agent.Catalog.normalize/1)

    save_agent(project, agent)
    save(project)

    Phoenix.PubSub.broadcast(
      Clay.PubSub,
      "project_metadata:#{project.id}",
      {:project, :agent_changed}
    )

    project
  end

  defp save_agent(_project, agent) when agent == %{}, do: :ok
  defp save_agent(%Project{id: nil}, _agent), do: :ok

  # Only the fields given, so a stale struct can't undo a switch made since.
  defp save_agent(%Project{} = p, agent) do
    unless Backend.configured?(p.agent_backend),
      do: raise(ArgumentError, "unknown agent backend #{inspect(p.agent_backend)}")

    set = for {field, _} <- agent, do: {field, Map.fetch!(p, field)}
    Repo.update_all(from(r in Record, where: r.id == ^p.id), set: set)
    :ok
  end

  @doc """
  Keeps a new project's first message until it is sent, so a reload, a closed tab or a
  failed upload can't lose it. `files` names the files still in the browser.
  """
  def hold_request(%Project{id: id}, text, files) when is_binary(text) and is_list(files) do
    held = %{"id" => Ecto.UUID.generate(), "text" => text, "files" => files}
    {1, _} = Repo.update_all(from(r in Record, where: r.id == ^id), set: [held_request: held])
    held
  end

  @doc "The first message `project` still holds, or nil."
  def held_request(%Project{id: nil}), do: nil

  def held_request(%Project{id: id}),
    do: Repo.one(from r in Record, where: r.id == ^id, select: r.held_request)

  @doc """
  Claims a held message for sending. One caller gets `:ok`; every later one, from another
  tab or an earlier page's upload, gets `:gone`, so the message goes out once.
  """
  def take_request(%Project{id: id}, held_id) do
    claim =
      from r in Record, where: r.id == ^id and fragment("?->>'id'", r.held_request) == ^held_id

    case Repo.update_all(claim, set: [held_request: nil]) do
      {1, _} -> :ok
      {0, _} -> :gone
    end
  end

  @doc "Puts back a claimed message that wasn't sent after all."
  def return_request(%Project{id: id}, held) do
    from(r in Record, where: r.id == ^id and is_nil(r.held_request))
    |> Repo.update_all(set: [held_request: held])

    :ok
  end

  @doc "Archives or unarchives a project, persisting in both project.json and the card cache."
  def set_archived(%Scope{} = scope, id, archived?) when is_boolean(archived?) do
    with {:ok, project} <- get(scope, id),
         :ok <- Authz.authorize(scope, :write, project) do
      updated = __MODULE__.update(project, archived: archived?)
      {:ok, updated}
    end
  end

  @doc "Permanently deletes a project record and its workspace folder."
  def delete(%Scope{} = scope, id) do
    with {:ok, project} <- get(scope, id),
         :ok <- Authz.authorize(scope, :write, project) do
      in_directory(project, fn current ->
        do_delete(scope, current)
      end)
    end
  end

  defp do_delete(scope, current) do
    if Code.ensure_loaded?(Clay.Agent) and function_exported?(Clay.Agent, :stop_turn, 1) do
      Clay.Agent.stop_turn(current.id)
    end

    Clay.Thumbnails.cancel(current.id)

    removal =
      Clay.Assembly.while_idle(current, fn ->
        Clay.Studio.ReelWriter.settle(5_000)

        Repo.delete_all(
          from(r in Record, where: r.id == ^current.id and r.tenant_id == ^scope.tenant_id)
        )

        # Drop any thumbnail job queued before the row vanished.
        Clay.Thumbnails.cancel(current.id)

        root = Path.expand(workspace())
        dir = Path.expand(current.dir)

        if String.starts_with?(dir, root <> "/") and dir != root do
          remove_project_dir(dir)
        else
          :ok
        end
      end)

    if Clay.Hosted.enabled?() do
      Usage.put_resource(scope.tenant_id, :project, current.id, 0)
    end

    removal
  end

  defp remove_project_dir(dir, attempts \\ 5) do
    case Clay.SafePath.rm_rf(dir) do
      :ok ->
        :ok

      {:error, :link} = error ->
        error

      {:error, _reason} when attempts > 1 ->
        Process.sleep(50)
        remove_project_dir(dir, attempts - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A struct from before its folder moved (move_to_title/1) must not bring the old folder back.
  defp save(%Project{} = p) do
    unless File.dir?(p.dir), do: raise(File.Error, reason: :enoent, action: "save", path: p.dir)
    File.mkdir_p!(Project.clay_dir(p))

    meta = %{
      title: p.title,
      main: p.main,
      allowance_pause: p.allowance_pause,
      agent_usage: p.agent_usage,
      auto_title: p.auto_title,
      move_folder: p.move_folder,
      moved_from: p.moved_from,
      agent_pick_note: p.agent_pick_note,
      archived: p.archived == true,
      created_at: p.created_at
    }

    path = Project.path(p, "project.json")
    tmp = path <> "." <> Ecto.UUID.generate() <> ".tmp"

    try do
      File.write!(tmp, Jason.encode_to_iodata!(meta, pretty: true))
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end

    refresh_card(p)
  end

  # `offered` is Backend.names/0, read once by a caller loading many projects.
  defp load!(%Record{id: id, tenant_id: tenant_id, slug: slug, dir: dir} = record, offered \\ nil) do
    meta =
      case File.read(Path.join(dir, ".clay/project.json")) do
        {:ok, json} -> Jason.decode!(json)
        _ -> %{}
      end

    {backend, sessions} = agent_state(record, meta, offered)

    %Project{
      id: id,
      tenant_id: tenant_id,
      parent_id: record.parent_id,
      slug: slug,
      dir: dir,
      title: meta["title"] || humanize(slug),
      main: meta["main"] || guess_main(dir, slug),
      agent_backend: backend,
      agent_sessions: sessions,
      agent_settings: Clay.Agent.Catalog.normalize(record.agent_settings),
      allowance_pause: meta["allowance_pause"],
      auto_title: meta["auto_title"],
      move_folder: meta["move_folder"] == true,
      moved_from: meta["moved_from"],
      agent_pick_note: meta["agent_pick_note"],
      agent_usage: meta["agent_usage"] || [],
      archived: meta["archived"] == true,
      created_at: meta["created_at"]
    }
  end

  defp agent_state(%Record{agent_backend: backend, agent_sessions: sessions}, _meta, offered)
       when is_binary(backend),
       do: {Backend.normalize(backend, offered), valid_sessions(sessions, offered)}

  # A project from before the columns adopts its project.json values once. The
  # agent can't have run in it since: every turn loads the project first.
  defp agent_state(%Record{} = record, meta, offered) do
    backend = Backend.normalize(meta["agent_backend"], offered)

    sessions = valid_sessions(meta["agent_sessions"], offered)

    if record.id do
      Repo.update_all(
        from(r in Record, where: r.id == ^record.id and is_nil(r.agent_backend)),
        set: [agent_backend: backend, agent_sessions: sessions]
      )
    end

    {backend, sessions}
  end

  # Session ids become CLI arguments (`codex exec resume <id>`), so one that
  # could read as a flag is dropped and that backend starts a new conversation.
  defp valid_sessions(sessions, offered \\ nil)

  defp valid_sessions(%{} = sessions, offered) do
    for {backend, id} <- sessions,
        Backend.configured?(backend, offered),
        is_binary(id) and id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z/,
        into: %{},
        do: {backend, id}
  end

  defp valid_sessions(_sessions, _offered), do: %{}

  @doc "Ensures `.clay/` exists for projects that predate Clay."
  def ensure_clay_dir!(%Project{} = p) do
    unless File.exists?(Project.path(p, "project.json")), do: save(p)
    File.mkdir_p!(Project.media_dir(p))
    p
  end

  def valid_slug?(slug), do: is_binary(slug) and Regex.match?(~r/^[a-z0-9][a-z0-9_\-]*$/i, slug)

  @doc """
  A scratch copy of `project` in `work`, for renders that must never touch the
  real files: variants, and the thumbnail of a revision the files have moved
  on from. What a render only reads is linked; the root `.scad` files and
  `.clay/scene.json` are copies, or `files` (`[{project-relative name,
  content}]`) when given; cached negatives are copied so they aren't swept
  again. Renders of the copy write only inside `work`, which the caller
  deletes. .scad files in subfolders stay links, so never write through them.
  It writes every root file new, so a link already planted at one of those
  names makes it raise. A cached negative is copied only from a real folder and
  only when it is a regular file; a link in its place is left out.
  """
  def scratch(%Project{} = project, work, files \\ nil) do
    clay = Project.clay_dir(project)
    scad? = &(Path.extname(&1) == ".scad" and File.regular?(Path.join(project.dir, &1)))
    File.mkdir_p!(Path.join(work, ".clay/out/negative"))

    files =
      files ||
        for name <- File.ls!(project.dir) ++ [".clay/scene.json"],
            name == ".clay/scene.json" or scad?.(name),
            {:ok, content} <- [File.read(Path.join(project.dir, name))],
            do: {name, content}

    overlays = MapSet.new(files, &elem(&1, 0))

    for name <- File.ls!(project.dir),
        name != ".clay",
        not scad?.(name),
        do: scratch_link(project.dir, work, name, overlays)

    for name <- File.ls!(clay),
        name not in ~w(out scene.json clay.scad drafts workpad proposals),
        do: scratch_link(project.dir, work, Path.join(".clay", name), overlays)

    for {name, content} <- files do
      {:ok, destination} = Clay.SafePath.resolve(work, name)
      File.mkdir_p!(Path.dirname(destination))
      File.write!(destination, content, [:raw, :exclusive])
    end

    for {:ok, negatives} <- [Clay.SafePath.resolve(project.dir, ".clay/out/negative")],
        from <- Path.wildcard(Path.join(negatives, "*.{stl,json}")),
        not MapSet.member?(overlays, ".clay/out/negative/" <> Path.basename(from)) do
      to = Path.join([work, ".clay/out/negative", Path.basename(from)])
      scratch_negative(from, to)
    end

    %{project | id: nil, dir: work, slug: project.slug <> "__scratch"}
  end

  # Copies a cached negative so the scratch render need not sweep it again. The
  # agent can write .clay/out/negative and the work folder, so a hard link would
  # let it write through to whatever the name pointed at. Only a regular file is
  # copied, no more bytes than it had when checked, into a new file. Anything
  # else is left out, and the render sweeps it again.
  defp scratch_negative(from, to) do
    with {:ok, %{type: :regular, size: size}} when size > 0 <- File.lstat(from, [:raw]),
         {:ok, {:ok, bytes}} when byte_size(bytes) == size <-
           File.open(from, [:raw, :read, :binary], &:file.read(&1, size + 1)) do
      File.write(to, bytes, [:raw, :exclusive])
    end
  end

  defp scratch_link(from, to, name, overlays) do
    cond do
      MapSet.member?(overlays, name) ->
        :ok

      Enum.any?(overlays, &String.starts_with?(&1, name <> "/")) ->
        File.mkdir_p!(Path.join(to, name))

        case File.ls(Path.join(from, name)) do
          {:ok, children} ->
            for child <- children, do: scratch_link(from, to, Path.join(name, child), overlays)

          {:error, _} ->
            :ok
        end

      true ->
        File.ln_s!(Path.join(from, name), Path.join(to, name))
    end
  end

  @doc "Runs with the current project path while automatic folder moves wait."
  def in_directory(%Project{id: id}, fun) when is_binary(id) do
    :global.trans({{__MODULE__, id}, self()}, fn ->
      case get(id) do
        {:ok, current} -> fun.(current)
        _ -> {:error, "This project is no longer available"}
      end
    end)
  end

  def in_directory(project, fun), do: fun.(project)

  @doc """
  Moves a Clay Local project's folder in the workspace to its title's name
  (`Clay.Project.stem/1`), with `_2` and on when that name is taken, and
  clears `move_folder`. The row and the folder change in one transaction,
  so a workspace import running meanwhile can't add the folder twice. Only
  call it when nothing works in the folder: `Clay.Agent` does, once its
  turns are over. Returns the moved project, the project unchanged when its
  folder has the name already or isn't the owner's named folder (hosted,
  or a UUID folder), or `{:error, reason}`.
  """
  @spec move_to_title(Project.t()) :: {:ok, Project.t()} | {:error, term()}
  def move_to_title(%Project{} = project) do
    in_directory(project, fn current ->
      move_current_to_title(%{current | title: project.title})
    end)
  end

  defp move_current_to_title(project) do
    root = Path.dirname(project.dir)
    name = Project.stem(project)

    cond do
      Clay.Hosted.enabled?() or root != Path.expand(workspace()) or
        Path.basename(project.dir) != project.slug or
          Repo.exists?(from p in Record, where: p.parent_id == ^project.id) ->
        {:ok, project}

      name == project.slug ->
        {:ok, __MODULE__.update(project, move_folder: false)}

      to = free_dir(root, name) ->
        move(project, to)

      true ->
        {:error, :no_free_name}
    end
  end

  defp move(project, to) do
    Repo.transact(fn ->
      Repo.update_all(from(r in Record, where: r.id == ^project.id),
        set: [dir: to, slug: Path.basename(to)]
      )

      with :ok <- File.rename(project.dir, to), do: {:ok, to}
    end)
    |> case do
      {:ok, to} ->
        moved = %{
          project
          | dir: to,
            slug: Path.basename(to),
            move_folder: false,
            moved_from: project.dir
        }

        save(moved)
        {:ok, moved}

      error ->
        error
    end
  end

  defp free_dir(root, name) do
    [name | for(n <- 2..99, do: "#{name}_#{n}")]
    |> Enum.map(&Path.join(root, &1))
    |> Enum.find(
      &(not File.exists?(&1) and not Repo.exists?(from r in Record, where: r.dir == ^&1))
    )
  end

  @doc """
  Resolves a path inside a project or trusted directory to its real location.
  Rejects a linked root and every symlink below it, including dangling links.
  Missing files and directories are allowed for callers that create files.
  """
  @spec safe_path(Project.t() | Path.t(), Path.t()) :: {:ok, Path.t()} | :error
  def safe_path(%Project{dir: dir}, rel), do: safe_path(dir, rel)
  def safe_path(dir, rel), do: Clay.SafePath.resolve(dir, rel)

  @doc "A checked project-relative path, using the project's real root."
  @spec relative_path(Project.t(), Path.t()) :: {:ok, Path.t()} | :error
  def relative_path(%Project{} = project, path) do
    with {:ok, root} <- safe_path(project, "."),
         {:ok, path} <- safe_path(project, path) do
      {:ok, Path.relative_to(path, root)}
    end
  end

  defp project_dir?(dir) do
    File.dir?(dir) and
      (File.exists?(Path.join(dir, ".clay")) or Path.wildcard(Path.join(dir, "*.scad")) != [])
  end

  defp guess_main(dir, slug) do
    preferred = Path.join(dir, "#{slug}.scad")

    cond do
      File.exists?(preferred) ->
        "#{slug}.scad"

      true ->
        dir
        |> Path.join("*.scad")
        |> Path.wildcard()
        |> Enum.max_by(&File.stat!(&1).size, fn -> nil end)
        |> then(&(&1 && Path.basename(&1)))
    end
  end

  @doc "When the project last changed, in posix seconds: its .clay folder or its main file."
  @spec touched_at(Project.t()) :: non_neg_integer()
  def touched_at(%Project{dir: dir, main: main}) do
    [Path.join(dir, ".clay"), main && Path.join(dir, main)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %{mtime: m}} -> m
        _ -> 0
      end
    end)
    |> Enum.max(fn -> 0 end)
  end

  @doc """
  The first words of a request, as a project's title until it has a name
  (`Clay.Agent.Namer`): "A hook for a 19 mm board that holds..." becomes "A
  hook for a 19 mm".
  """
  @spec draft_title(String.t()) :: String.t()
  def draft_title(text) do
    text
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(@title_words)
    |> Enum.reduce_while("", fn word, acc ->
      next = String.trim("#{acc} #{word}")
      if acc != "" and String.length(next) > @title_chars, do: {:halt, acc}, else: {:cont, next}
    end)
    |> String.trim_trailing(".")
    |> String.trim_trailing(",")
    |> String.trim_trailing(":")
    |> upcase_first()
    |> case do
      "" -> "New project"
      title -> title
    end
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(other), do: other

  @doc ~S'A title as a file or folder name: "Pequeña caja, 40 mm" is "pequena_caja_40_mm".'
  @spec slugify(String.t()) :: String.t()
  def slugify(title) do
    title
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end

  @doc "A title from a folder name: \"desk_tray\" becomes \"Desk tray\"."
  def humanize(slug), do: slug |> String.replace(~r/[_\-]+/, " ") |> String.capitalize()
end
