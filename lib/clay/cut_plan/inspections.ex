defmodule Clay.CutPlan.Inspections do
  @moduledoc """
  What the owner inspected in an open Curve split panel, held by one Clay Local process.

  Each inspection belongs to the ProjectLive process that opened it, that browser's
  session, the server-resolved project root and the part's pose. Its generation advances
  on every request, revocation and covered mutation, so a late preview, check or browser
  answer can't attach to newer state. Nothing persists: a restart discards every
  inspection and handle.

  Registering a candidate, acknowledging its loaded assets and accepting its exterior
  changes are separate checked steps. Each revalidates the retained candidate through
  `Clay.CutPlan.lookup/4` in a task, so a revocation never waits behind one. Allow
  exterior changes starts OFF and turns on only with acceptance, which approves the
  inspected geometry and qualifies nothing else.

  Each check also runs `Clay.CutConnections.freshness/2`: the scene and every file the
  plan hashed must be as they were, or it refuses as stale. What the plan couldn't hash
  comes back as the state's `notices`, for the owner to judge (docs/COMPLIANCE.md "Cut
  inspection"). A test-only synthetic fixture skips that check and says so (`synthetic`).

  `with_mutation/2` wraps the scene, history and settings writers. While one runs, the
  inspections it affects are busy, and their generation advances at its start and end.
  """
  use GenServer

  import Ecto.Query

  alias Clay.{Accounts, Authz, CutConnections, CutPlan, Hosted, Project, Projects, Repo, Settings}
  alias Clay.Accounts.{Scope, UserToken}

  @type mutation_scope :: {:project, Project.t()} | {:tenant, Ecto.UUID.t()} | :local_settings

  @default_timeout to_timeout(minute: 30)
  @test_support Code.ensure_loaded?(Mix) and Mix.env() == :test

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "The browser session's row id, which ProjectLive keeps instead of its token."
  def browser_session(token) when is_binary(token) do
    Repo.one(
      from t in UserToken, where: t.token == ^token and t.context == "session", select: t.id
    )
  end

  def browser_session(_token), do: nil

  @doc "Opens an inspection for the calling ProjectLive, with Allow exterior changes OFF."
  def open(scope, project, source, session, opts \\ []) do
    with {:ok, root} <- browser_authority(scope, project, session),
         do: call(opts, {:open, scope, project, root, source, session, nil})
  end

  @doc """
  Starts a request generation for the Preview the caller is about to run, on the part's
  current `source` pose, which any later registration binds.
  """
  def begin_request(handle, source, opts \\ []),
    do: call(opts, {:begin_request, handle, source})

  @doc """
  `:ok` while `operation` is still the inspection's current request, after rechecking the
  browser's authority. Otherwise it revokes the inspection.
  """
  def complete_request(handle, operation, opts \\ []) do
    with {:ok, {scope, project, session, root}} <- call(opts, {:authority, handle}),
         :ok <- same_root(browser_authority(scope, project, session), root),
         :ok <- call(opts, {:complete_request, handle, operation}) do
      :ok
    else
      error ->
        revoke(handle, opts)
        error
    end
  end

  @doc """
  Starts a checked `:register`, `:loaded` or `:accept` on the caller's inspection and
  returns its reference. The answer arrives as `{:cut_plan_checked, check, result}`.
  """
  def check(handle, action, payload, opts \\ []) when action in [:register, :loaded, :accept] do
    with {:ok, timeout} <- timeout(opts),
         do: call(opts, {:check, handle, action, payload, timeout})
  end

  @doc """
  Reads accepted state for a currently authorized consumer. It neither creates nor clears
  any, and an unauthorized one learns nothing.
  """
  def checked_read(actor, project, descriptor, opts \\ [])

  def checked_read(actor, %Project{id: id, tenant_id: tenant} = project, %{} = descriptor, opts)
      when is_binary(id) and is_binary(tenant) do
    with {:ok, timeout} <- timeout(opts),
         {:ok, root} <- CutPlan.authorized_root(actor, project),
         do: call(opts, {:read, actor, project, root, descriptor, timeout}, :infinity)
  end

  def checked_read(_actor, _project, _descriptor, _opts),
    do: unavailable("owner", "candidate", "malformed", "a project and candidate descriptor")

  @doc "Cached presentation only. Consumers use `checked_read/4` for authority."
  def status(handle, opts \\ []), do: call(opts, {:status, handle})

  @doc "Clears the inspection's state and advances its generation."
  def revoke(handle, opts \\ []), do: call(opts, {:revoke, handle})

  def close(handle, opts \\ []), do: call(opts, {:close, handle})

  @doc """
  Runs `fun`, a covered scene, history or settings write. The inspections it affects stay
  busy until it returns, and their generation advances at both ends.
  """
  @spec with_mutation(mutation_scope(), (-> result)) :: result when result: term()
  def with_mutation(scope, fun) when is_function(fun, 0) do
    case GenServer.whereis(__MODULE__) do
      nil ->
        fun.()

      owner ->
        # The end follows the begin even when the begin timed out, so a late begin can't
        # leave the scope busy. An owner that restarted meanwhile still revokes the scope.
        scope = resolve(scope)
        ref = make_ref()
        call([server: owner], {:mutation_begin, ref, scope})

        try do
          fun.()
        after
          with {:error, _} <- call([server: owner], {:mutation_end, ref}),
               do: call([], {:revoke_scope, scope})
        end
    end
  end

  defp resolve({:project, %Project{} = project}) do
    case Projects.safe_path(project, ".") do
      {:ok, root} -> {:project, project.id, root}
      :error -> {:project, project.id, Path.expand(project.dir)}
    end
  end

  defp resolve({:tenant, _id} = scope), do: scope
  defp resolve(:local_settings), do: {:local_settings, Path.expand(Settings.file())}

  defp timeout(opts) do
    case Keyword.get(opts, :timeout, @default_timeout) do
      timeout when is_integer(timeout) and timeout >= 0 -> {:ok, timeout}
      _ -> unavailable("owner", "timeout", "invalid", "a non-negative integer of milliseconds")
    end
  end

  defp call(opts, message, timeout \\ 5_000) do
    GenServer.call(Keyword.get(opts, :server, __MODULE__), message, timeout)
  catch
    :exit, _ -> unavailable("owner", "state", "missing or restarted", "live Local owner")
  end

  defp browser_authority(%Scope{user: %{id: id}, tenant_id: tenant}, project, session) do
    with :ok <- Hosted.local_only(),
         %{id: ^id, tenant_id: ^tenant} = user <- session_user(session),
         scope = Scope.for_user(user),
         :ok <- Authz.authorize(scope, :write, project),
         {:ok, root} <- CutPlan.authorized_root(scope, project) do
      {:ok, root}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp browser_authority(_scope, _project, _session), do: {:error, :forbidden}

  # The token stays in the database: only this lookup, in the checking process, reads it.
  defp session_user(session) when is_binary(session) do
    query = from t in UserToken, where: t.id == ^session and t.context == "session"

    with {:ok, _} <- Ecto.UUID.cast(session),
         token when is_binary(token) <- Repo.one(select(query, [t], t.token)),
         {user, _inserted_at} <- Accounts.get_user_by_session_token(token),
         do: user
  end

  defp session_user(_session), do: nil

  defp same_root({:ok, root}, root), do: :ok
  defp same_root(_authority, _root), do: {:error, :forbidden}

  ## The owner

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       boot: make_ref(),
       entries: %{},
       tasks: %{},
       mutations: %{},
       test_controller: if(@test_support, do: opts[:test_controller])
     }}
  end

  @impl GenServer
  def handle_call({:open, scope, project, root, source, session, fixture}, {pid, _}, state) do
    if opener?(state, pid, fixture) and is_map(source) and is_binary(source["id"]) do
      state = Enum.reduce(state.entries, state, &drop_owned(&2, &1, pid))
      handle = make_ref()

      entry = %{
        handle: handle,
        owner: pid,
        monitor: Process.monitor(pid),
        scope: scope,
        project: project,
        root: root,
        source: source,
        session: session,
        settings: Path.expand(Settings.file()),
        generation: 0,
        operation: nil,
        pending: nil,
        descriptor: nil,
        binding: nil,
        required: [],
        notices: [],
        registered: false,
        loaded: false,
        accepted: false,
        fixture: fixture
      }

      {:reply, {:ok, handle, self()}, put_entry(state, entry)}
    else
      {:reply, {:error, :forbidden}, state}
    end
  end

  def handle_call({:authority, handle}, {pid, _}, state) do
    reply =
      with {:ok, entry} <- owned(state, handle, pid),
           do: {:ok, {entry.scope, entry.project, entry.session, entry.root}}

    {:reply, reply, state}
  end

  # The request binds the part's pose as it is now, which must still be the same part.
  def handle_call({:begin_request, handle, source}, {pid, _}, state) do
    with {:ok, entry} <- owned(state, handle, pid),
         true <- is_map(source) and source["id"] == entry.source["id"] do
      entry = %{advance(state, entry) | source: source}
      operation = %{reference: make_ref(), generation: entry.generation}
      {:reply, {:ok, operation}, put_entry(state, %{entry | operation: operation})}
    else
      _ -> {:reply, {:error, :forbidden}, state}
    end
  end

  def handle_call({:complete_request, handle, operation}, {pid, _}, state) do
    reply =
      case owned(state, handle, pid) do
        {:ok, %{operation: ^operation} = entry} when operation != nil ->
          if busy?(state, entry), do: stale(), else: :ok

        {:ok, _entry} ->
          stale()

        error ->
          error
      end

    {:reply, reply, state}
  end

  def handle_call({:status, handle}, {pid, _}, state) do
    reply = with {:ok, entry} <- owned(state, handle, pid), do: {:ok, public(state, entry)}
    {:reply, reply, state}
  end

  def handle_call({:revoke, handle}, {pid, _}, state) do
    case owned(state, handle, pid) do
      {:ok, entry} -> {:reply, :ok, put_entry(state, advance(state, entry))}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:close, handle}, {pid, _}, state) do
    case owned(state, handle, pid) do
      {:ok, _entry} -> {:reply, :ok, drop(state, handle)}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:check, handle, action, payload, timeout}, {pid, _}, state) do
    with {:ok, entry} <- owned(state, handle, pid),
         :ok <- idle(state, entry),
         :ok <- acknowledged(state, entry, action, payload) do
      entry =
        if action == :register,
          do: %{advance(state, entry) | descriptor: identity(payload)},
          else: entry

      {state, check} = start_check(state, entry, action, payload, timeout, {:notify, pid})
      {:reply, {:ok, check}, state}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:read, actor, %Project{} = project, root, %{} = descriptor, timeout},
        from,
        state
      ) do
    descriptor = identity(descriptor)

    matches =
      for {_, entry} <- state.entries,
          entry.project.id == project.id and entry.project.tenant_id == project.tenant_id and
            entry.root == root and entry.descriptor == descriptor,
          do: entry

    case matches do
      [%{accepted: true} = entry] ->
        if busy?(state, entry) do
          {:reply, busy(), state}
        else
          {state, _check} =
            start_check(state, entry, :read, {actor, project}, timeout, {:reply, from})

          {:noreply, state}
        end

      _ ->
        {:reply,
         unavailable("owner", "candidate", "missing or not accepted", "one accepted inspection"),
         state}
    end
  end

  def handle_call({:current?, check}, _from, state) do
    current? =
      Enum.any?(state.tasks, fn {_, task} -> task.check == check and current?(state, task) end)

    {:reply, current?, state}
  end

  def handle_call({:mutation_begin, ref, scope}, {pid, _}, state) do
    mutation = %{scope: scope, owner: pid, monitor: Process.monitor(pid)}
    state = put_in(state.mutations[ref], mutation)
    {:reply, :ok, revoke_scope(state, scope)}
  end

  def handle_call({:mutation_end, ref}, {pid, _}, state) do
    case state.mutations[ref] do
      %{owner: ^pid} = mutation -> {:reply, :ok, end_mutation(state, ref, mutation)}
      _ -> {:reply, :ok, state}
    end
  end

  def handle_call({:revoke_scope, scope}, _from, state),
    do: {:reply, :ok, revoke_scope(state, scope)}

  def handle_call(_malformed, _from, state), do: {:reply, {:error, :forbidden}, state}

  @impl GenServer
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {task, tasks} = Map.pop(state.tasks, ref)
    {:noreply, finish(%{state | tasks: tasks}, task, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.tasks, ref) do
    {task, tasks} = Map.pop(state.tasks, ref)
    failed = unavailable("validation", "task", exit_kind(reason), "completed check")
    {:noreply, finish(%{state | tasks: tasks}, task, failed)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    state =
      Enum.reduce(state.entries, state, fn {handle, entry}, acc ->
        if entry.monitor == ref, do: drop(acc, handle), else: acc
      end)

    state =
      case Enum.find(state.mutations, fn {_, mutation} -> mutation.monitor == ref end) do
        {key, mutation} -> end_mutation(state, key, mutation)
        nil -> state
      end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ProjectLive's channel process names its view in $initial_call; nothing else may open
  # an inspection. In tests the owner's controller may open a synthetic fixture.
  defp opener?(_state, pid, nil) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        dictionary[:"$initial_call"] == {ClayWeb.ProjectLive, :mount, 3}

      nil ->
        false
    end
  end

  if @test_support do
    defp opener?(state, pid, %{bundle: _}), do: pid == state.test_controller
  end

  defp opener?(_state, _pid, _fixture), do: false

  defp drop_owned(state, {handle, %{owner: pid}}, pid), do: drop(state, handle)
  defp drop_owned(state, _entry, _pid), do: state

  defp owned(state, handle, pid) do
    case state.entries[handle] do
      %{owner: ^pid} = entry -> {:ok, entry}
      _ -> {:error, :forbidden}
    end
  end

  defp put_entry(state, entry), do: put_in(state.entries[entry.handle], entry)

  # One browser check at a time, superseded ones included, and none during a mutation.
  defp idle(state, entry) do
    running? =
      Enum.any?(state.tasks, fn {_, task} ->
        task.browser == entry.owner and task.action != :read
      end)

    if entry.pending || running? || busy?(state, entry), do: busy(), else: :ok
  end

  # The browser acknowledges exactly what it was asked to load: the registered candidate,
  # pose and patches at the current generation, and every required asset once.
  defp acknowledged(_state, _entry, :register, _payload), do: :ok

  defp acknowledged(state, entry, action, payload) do
    ready? = entry.registered and (action == :loaded or entry.loaded)

    if ready? and acknowledges?(state, entry, payload),
      do: :ok,
      else:
        unavailable(
          "inspection",
          "assets_or_choice",
          "not current and complete",
          "exact loaded set before distinct acceptance"
        )
  end

  defp acknowledges?(state, entry, %{"assets" => assets} = payload) when is_list(assets) do
    Map.delete(payload, "assets") == %{
      "candidate" => entry.binding.candidate,
      "pose" => entry.binding.pose,
      "patch" => entry.binding.patch,
      "generation" => token(state, entry)
    } and Enum.sort(assets) == entry.required
  end

  defp acknowledges?(_state, _entry, _payload), do: false

  defp start_check(state, entry, action, payload, timeout, reply) do
    check = make_ref()
    owner = self()
    deadline = System.monotonic_time(:millisecond) + timeout
    budget = {deadline, fn -> call([server: owner], {:current?, check}) != true end}

    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        with :ok <- barrier(entry.fixture, :before, check, budget, owner),
             do: validate(entry, action, payload, budget, check, owner)
      end)

    pending = %{
      handle: entry.handle,
      check: check,
      action: action,
      browser: entry.owner,
      generation: entry.generation,
      reply: reply,
      pid: task.pid
    }

    entry = if action == :read, do: entry, else: %{entry | pending: check}
    {put_entry(put_in(state.tasks[task.ref], pending), entry), check}
  end

  defp current?(state, task) do
    case state.entries[task.handle] do
      nil ->
        false

      entry ->
        entry.generation == task.generation and not busy?(state, entry) and
          (task.action == :read or entry.pending == task.check)
    end
  end

  defp finish(state, task, result) do
    {state, reply} =
      if current?(state, task),
        do: settle(state, state.entries[task.handle], task, result),
        else: {release(state, task), stale()}

    respond(task.reply, task.check, reply)
    state
  end

  defp release(state, task) do
    case state.entries[task.handle] do
      %{pending: check} = entry when check == task.check ->
        put_entry(state, %{entry | pending: nil})

      _ ->
        state
    end
  end

  # A consumer that isn't authorized learns nothing and changes nothing.
  defp settle(state, _entry, _task, {:error, {:consumer, reason}}), do: {state, {:error, reason}}

  # A read changes nothing when it ran out of time, its task didn't finish or acceptance
  # went meanwhile; it clears acceptance only when the candidate no longer checks out.
  defp settle(state, entry, %{action: :read}, result) do
    case result do
      {:error, %{code: code}} when code in ~w(deadline cancelled) ->
        {state, result}

      {:error, %{stage: "validation", field: "task"}} ->
        {state, result}

      _ when not entry.accepted ->
        {state,
         unavailable("inspection", "choice", "not accepted", "accepted exterior inspection")}

      {:ok, validated} ->
        if same?(entry, validated),
          do: {state, {:ok, public(state, entry)}},
          else: {put_entry(state, clear(entry)), changed()}

      error ->
        {put_entry(state, clear(entry)), error}
    end
  end

  defp settle(state, entry, %{action: action}, {:ok, validated}) do
    entry = %{entry | pending: nil}

    case action do
      :register ->
        entry = %{
          entry
          | registered: true,
            required: validated.assets,
            binding: validated.binding,
            notices: validated.notices
        }

        {put_entry(state, entry), {:ok, public(state, entry)}}

      :loaded ->
        if same?(entry, validated) do
          entry = %{entry | loaded: true, accepted: false, notices: validated.notices}
          {put_entry(state, entry), {:ok, public(state, entry)}}
        else
          {put_entry(state, clear(entry)), changed()}
        end

      :accept ->
        if same?(entry, validated) and entry.loaded do
          entry = %{entry | accepted: true, notices: validated.notices}
          {put_entry(state, entry), {:ok, public(state, entry)}}
        else
          {put_entry(state, clear(entry)), changed()}
        end
    end
  end

  defp settle(state, entry, _task, error),
    do: {put_entry(state, %{clear(entry) | pending: nil}), error}

  defp same?(entry, validated),
    do: validated.binding == entry.binding and validated.assets == entry.required

  defp changed,
    do:
      unavailable(
        "inspection",
        "candidate",
        "changed since registration",
        "the registered candidate"
      )

  defp validate(entry, action, payload, budget, check, owner) do
    with :ok <- consumer(action, payload, entry),
         :ok <- live(budget),
         :ok <- browser(entry),
         {:ok, bundle} <- bundle(entry, budget),
         :ok <- barrier(entry.fixture, :validated, check, budget, owner),
         :ok <- browser(entry),
         :ok <- consumer(action, payload, entry),
         :ok <- live(budget),
         :ok <- unexpired(bundle),
         {:ok, notices} <- fresh(entry, bundle),
         {:ok, assets} <- CutPlan.inspection_assets(bundle) do
      {:ok,
       %{
         assets: assets,
         notices: notices,
         binding: %{
           candidate: identity(bundle),
           pose: entry.source,
           setup: get_in(bundle, ["record", "setup"]),
           patch: get_in(bundle, ["record", "geometry", "exterior_patches"])
         }
       }}
    end
  end

  defp browser(entry),
    do: same_root(browser_authority(entry.scope, entry.project, entry.session), entry.root)

  defp consumer(:read, {actor, project}, entry) do
    case CutPlan.authorized_root(actor, project) do
      {:ok, root} when root == entry.root -> :ok
      _ -> {:error, {:consumer, :forbidden}}
    end
  end

  defp consumer(_action, _payload, _entry), do: :ok

  defp bundle(%{fixture: %{bundle: bundle}, descriptor: descriptor}, _budget) do
    if descriptor == identity(bundle),
      do: {:ok, bundle},
      else:
        unavailable(
          "inspection",
          "candidate",
          "missing or mismatched",
          "original composite key and manifest digest"
        )
  end

  defp bundle(entry, {deadline, cancelled?}) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    CutPlan.lookup(entry.scope, entry.project, entry.descriptor,
      timeout: remaining,
      cancelled?: cancelled?
    )
  end

  defp live({deadline, cancelled?}) do
    cond do
      cancelled?.() ->
        refusal("cancelled", "candidate operation was cancelled")

      System.monotonic_time(:millisecond) >= deadline ->
        refusal("deadline", "candidate operation exhausted its original deadline")

      true ->
        :ok
    end
  end

  defp unexpired(%{"expires_at" => expires}) when is_number(expires) do
    if System.system_time(:millisecond) < expires * 1000,
      do: :ok,
      else: refusal("expired", "retained candidate expired during inspection")
  end

  defp unexpired(_bundle), do: refusal("expired", "retained candidate has no finite expiry")

  # The scene and every file the plan hashed must be as they were. A stale candidate keeps
  # a display-only projection, so the viewer can show what changed under it.
  defp fresh(%{fixture: %{bundle: _} = fixture}, _bundle) when not is_map_key(fixture, :real),
    do: {:ok, []}

  defp fresh(entry, bundle) do
    case CutConnections.freshness(entry.project, bundle) do
      {:ok, notices} ->
        {:ok, notices}

      {:error, reason} ->
        display =
          case CutPlan.inspection_assets(bundle) do
            {:ok, assets} ->
              Map.merge(bundle, %{
                "inspection_only" => true,
                "inspection_required_assets" => assets
              })

            {:error, why} ->
              Map.put(bundle, "inspection_assets_unavailable", why)
          end

        {:error, Map.put(reason, :display, display)}
    end
  end

  defp end_mutation(state, ref, mutation) do
    Process.demonitor(mutation.monitor, [:flush])
    revoke_scope(%{state | mutations: Map.delete(state.mutations, ref)}, mutation.scope)
  end

  defp revoke_scope(state, scope) do
    Enum.reduce(state.entries, state, fn {handle, entry}, acc ->
      if affected?(entry, scope) do
        send(entry.owner, {:cut_plan_revoked, handle})
        put_entry(acc, advance(acc, entry))
      else
        acc
      end
    end)
  end

  defp busy?(state, entry),
    do: Enum.any?(state.mutations, fn {_, mutation} -> affected?(entry, mutation.scope) end)

  defp affected?(entry, {:project, id, root}), do: entry.project.id == id or entry.root == root
  defp affected?(entry, {:tenant, id}), do: entry.project.tenant_id == id
  defp affected?(entry, {:local_settings, file}), do: entry.settings == file

  # Cancelling is cooperative: lookups poll `current?`, test barriers take the message.
  defp advance(state, entry) do
    for {_, task} <- state.tasks,
        task.handle == entry.handle,
        do: send(task.pid, {:cut_plan_cancelled, task.check})

    %{clear(entry) | generation: entry.generation + 1, operation: nil, pending: nil}
  end

  defp clear(entry),
    do: %{
      entry
      | registered: false,
        loaded: false,
        accepted: false,
        required: [],
        notices: [],
        binding: nil
    }

  defp drop(state, handle) do
    case state.entries[handle] do
      nil ->
        state

      entry ->
        advance(state, entry)
        Process.demonitor(entry.monitor, [:flush])
        %{state | entries: Map.delete(state.entries, handle)}
    end
  end

  defp public(state, entry),
    do: %{
      generation: token(state, entry),
      registered: entry.registered,
      loaded: entry.loaded,
      accepted: entry.accepted,
      exterior: entry.accepted,
      required_assets: entry.required,
      notices: entry.notices,
      binding: entry.binding,
      synthetic: synthetic?(entry),
      busy: busy?(state, entry)
    }

  defp synthetic?(%{fixture: %{bundle: _} = fixture}), do: not is_map_key(fixture, :real)
  defp synthetic?(_entry), do: false

  # Opaque, and unique to this owner's boot and this inspection.
  defp token(state, entry) do
    {state.boot, entry.handle, entry.generation}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp identity(value) when is_map(value), do: Map.take(value, ~w(id manifest_sha256))
  defp identity(_value), do: nil

  defp respond({:notify, pid}, check, result), do: send(pid, {:cut_plan_checked, check, result})
  defp respond({:reply, from}, _check, result), do: GenServer.reply(from, result)

  defp stale, do: unavailable("owner", "generation", "old or closed", "current operation")
  defp busy, do: unavailable("owner", "mutation", "busy", "settled current operation")

  defp exit_kind(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp exit_kind(_reason), do: "validation failed"

  defp unavailable(stage, field, value, bound),
    do: {:error, %{code: "unavailable", stage: stage, field: field, value: value, bound: bound}}

  defp refusal(code, reason), do: {:error, %{code: code, reason: reason}}

  if @test_support do
    @doc false
    # A complete bundle, which only this test seam can register: synthetic, so no
    # freshness check, unless `real: true`, which checks it as a real candidate is.
    # `barrier:` (`:before` or `:validated`) holds each check until the controller sends
    # `:continue`.
    def test_open(server, scope, project, source, session, bundle, opts \\ []) do
      fixture = %{bundle: bundle, controller: self(), barrier: Keyword.get(opts, :barrier)}
      fixture = if opts[:real], do: Map.put(fixture, :real, true), else: fixture

      with {:ok, root} <- browser_authority(scope, project, session),
           do: call([server: server], {:open, scope, project, root, source, session, fixture})
    end
  end

  defp barrier(%{barrier: stage, controller: controller}, stage, check, {deadline, _}, owner) do
    controller_ref = Process.monitor(controller)
    owner_ref = Process.monitor(owner)
    send(controller, {:cut_plan_barrier, self(), check})

    try do
      receive do
        {:continue, ^check} -> :ok
        {:cut_plan_cancelled, ^check} -> stale()
        {:DOWN, ^controller_ref, :process, _, _} -> stale()
        {:DOWN, ^owner_ref, :process, _, _} -> stale()
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          refusal("deadline", "original check deadline elapsed at barrier")
      end
    after
      Process.demonitor(controller_ref, [:flush])
      Process.demonitor(owner_ref, [:flush])
    end
  end

  defp barrier(_fixture, _stage, _check, _budget, _owner), do: :ok
end
